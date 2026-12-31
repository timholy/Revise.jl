Base.Experimental.@optlevel 1

using FileWatching, REPL, UUIDs
using LibGit2: LibGit2
using CRC32c: crc32c
using Serialization: serialize
using Base: IdSet, PkgId
using Base.Meta: isexpr
using Core: CodeInfo, MethodTable

if !isdefined(Core, :isdefinedglobal)
    isdefinedglobal(m::Module, s::Symbol) = isdefined(m, s)
end

export @includet, MethodSummary, entr, includet, revise

## BEGIN abstract Distributed API

# Abstract type to represent a single worker
abstract type AbstractWorker end

# Wrapper struct to indicate a worker belonging to the Distributed stdlib. Other
# libraries should make their own type that subtypes AbstractWorker for Revise
# to dispatch on.
struct DistributedWorker <: AbstractWorker
    id::Int
end

# This is a list of functions that will retrieve a list of workers
const workers_functions = Base.Callable[]

# A distributed worker library wanting to use Revise should register their
# workers() function with this.
function register_workers_function(f::Base.Callable)
    push!(workers_functions, f)
    nothing
end

# The library should implement this method such that it behaves like
# Distributed.remotecall().
function remotecall_impl end

# The library should implement two methods for this function:
# - is_master_worker(::typeof(my_workers_function)): check if the current
#   process is the master.
# - is_master_worker(w::MyWorkerType): check if `w` is the master.
function is_master_worker end

# Ordered record of the revision actions applied on the master this session, each
# stored as `(mod, expr)` meaning "evaluate `expr` in `mod`". Revisions are
# normally pushed to the workers that exist at revision time, but a worker added
# *later* loads the package fresh from disk and would otherwise miss them; in
# particular it would lack the freshly-gensym'd closures that `@distributed`
# bodies serialize, giving an `UndefVarError` on deserialization (issue #637).
# `init_worker` replays this log to bring such a worker up to date. Reads and
# writes both go through `revise_lock` (see `record_worker_replay!` and
# `init_worker`). Only populated while a Distributed-like library is loaded and
# this process is the master, so non-distributed sessions pay nothing.
const worker_replay_log = Tuple{Module,Any}[]

# Record `(mod, expr)` for later replay onto workers added after this revision,
# but only when this process is the master for some registered worker library.
# Takes `revise_lock` directly: on the normal `revise` path the caller already
# holds it (a reentrant re-acquire is cheap), and this also covers the side paths
# (`revise_file_now`, `eval_revised`) that reach here without holding it.
function record_worker_replay!(mod::Module, expr)
    @lock revise_lock for get_workers in workers_functions
        if @invokelatest is_master_worker(get_workers)
            push!(worker_replay_log, (mod, expr))
            break
        end
    end
    return nothing
end

# Evaluate `expr` in `mod` on worker `p`, ignoring failures (e.g. `mod` not yet
# loaded there, or a type the expression references being absent).
function apply_worker_action(p, mod::Module, expr)
    try
        @invokelatest remotecall_impl(Core.eval, p, mod, expr)
    catch
    end
    return nothing
end

# The workers that this process is the master of.
function master_workers()
    return Any[p for get_workers in workers_functions if @invokelatest(is_master_worker(get_workers))
                 for p in @invokelatest(get_workers()) if !@invokelatest(is_master_worker(p))]
end

# Record `expr` for replay and evaluate it in `mod` on every current worker, from the master.
function replay_on_workers(mod::Module, expr::Expr)
    record_worker_replay!(mod, expr)
    for p in master_workers()
        apply_worker_action(p, mod, expr)  # don't error if `mod` isn't defined on the worker
    end
    return nothing
end

# Have each worker store its world age, before this revision changes anything there, in
# its `pre_revision_world` (see `init_worker`). The master does not wait for a reply, so a
# busy worker does not stall the revision. Returns the workers that were asked.
function record_worker_worlds()
    isempty(revision_queue) && return []
    ps = master_workers()
    for p in ps
        apply_worker_action(p, Main, :(pre_revision_world = Base.get_world_counter()))
    end
    return ps
end

# Delete `m` on each of `ps`. A worker has already redefined the types in `m.sig`, so it
# deserializes the signature in its `pre_revision_world` (see `record_worker_worlds`),
# where those names still resolve to the old types. This relies on each worker running
# the master's messages in the order they were sent.
function delete_method_on_workers(m::Method, ps::AbstractVector)
    mt = if isdefined(m, :external_mt)
        m.external_mt::MethodTable
    else
        nothing
    end
    record_worker_replay!(Main, :(delete_method_by_sig($mt, $(m.sig))))
    io = IOBuffer()
    serialize(io, m.sig)
    sigbytes = take!(io)
    for p in ps
        apply_worker_action(p, Main, :(delete_method_by_sig($mt, $sigbytes)))
    end
    return nothing
end

## END abstract Distributed API

"""
    Revise.active[]

If `false`, Revise will stop updating code.
"""
const active = Ref(true)

"""
    Revise.watching_files[]

Returns `true` if we watch files rather than their containing directory.
FreeBSD and NFS-mounted systems should watch files, otherwise we prefer to watch
directories.
"""
const watching_files = Ref(Sys.KERNEL === :FreeBSD)

"""
    Revise.polling_files[]

Returns `true` if we should poll the filesystem for changes to the files that define
loaded code. It is preferable to avoid polling, instead relying on operating system
notifications via `FileWatching.watch_file`. However, NFS-mounted
filesystems (and perhaps others) do not support file-watching, so for code stored
on such filesystems you should turn polling on.

See the documentation for the `JULIA_REVISE_POLL` environment variable.
"""
const polling_files = Ref(false)

# Some filesystems accept `watch_file`/`watch_dir` calls but never deliver a
# notification, so the watch silently blocks forever. The motivating case is the
# Windows filesystem mounted into WSL under `/mnt/...` (a `drvfs`/`9p` mount):
# inotify is broken there but `stat`-based polling works (issue #514). On such
# paths Revise must poll regardless of the global `polling_files[]` setting.

const _is_wsl = Ref{Union{Nothing,Bool}}(nothing)
# Are we running under the Windows Subsystem for Linux? Cached after the first call.
function is_wsl()
    cached = _is_wsl[]
    cached === nothing || return cached
    wsl = false
    if Sys.islinux()
        try
            wsl = occursin(r"microsoft|WSL"i, read("/proc/sys/kernel/osrelease", String))
        catch
            wsl = false
        end
    end
    return _is_wsl[] = wsl
end

# `/proc/mounts` encodes spaces, tabs, etc. in mount points as octal escapes.
function unescape_mount(s::AbstractString)
    occursin('\\', s) || return s
    return replace(s, r"\\([0-7]{3})" => m -> string(Char(parse(UInt8, m[2:end]; base=8))))
end

# Is `prefix` a path-component prefix of `path`? (`/mnt` is a prefix of `/mnt/c`
# but not of `/mnts`.)
function is_path_prefix(prefix::AbstractString, path::AbstractString)
    prefix == path && return true
    prefix == "/" && return startswith(path, "/")
    return startswith(path, prefix * "/")
end

# Filesystem type for the most specific mount point containing `path`, given the
# lines of a `/proc/mounts`-format table. Returns "" if none matches.
function fstype_for_path(path::AbstractString, mount_lines)
    apath = abspath(path)
    best_mount = best_fstype = ""
    for line in mount_lines
        fields = split(line)
        length(fields) >= 3 || continue
        mountpoint = unescape_mount(fields[2])
        if is_path_prefix(mountpoint, apath) && length(mountpoint) >= length(best_mount)
            best_mount, best_fstype = mountpoint, fields[3]
        end
    end
    return best_fstype
end

mount_fstype(path::AbstractString) =
    fstype_for_path(path, try eachline("/proc/mounts") catch; () end)

# Does `path` live on a filesystem that accepts file-watching calls but never
# delivers change notifications, so that Revise must poll instead? The motivating
# case is the Windows filesystem mounted into WSL (a `drvfs`/`9p` mount); see issue
# #514. Only Linux's `/proc/mounts` is consulted, so the result is `false` on every
# other platform.
function nonnotifying_path(path::AbstractString)
    is_wsl() || return false
    fstype = mount_fstype(path)
    return fstype == "9p" || fstype == "drvfs"
end

# Matches the default polling interval of `Base.poll_file`.
const saved_state_poll_interval = 5.007

"""
    poll_from_saved_state(file, prev_ctime)

Block until `file`'s ctime differs from `prev_ctime`, the value recorded by
`init_watching`.

This exists because `poll_file` samples its own baseline when the poll starts: a change
that landed between `init_watching` and the first poll becomes the baseline, and the poll
then waits for the *next* change. Seeding the comparison with the recorded ctime leaves no
window in which a change can be adopted as the starting state.
"""
function poll_from_saved_state(file, prev_ctime)
    while ctime(file) == prev_ctime
        sleep(saved_state_poll_interval)
    end
    return nothing
end

function wait_changed(file)
    poll = polling_files[] || nonnotifying_path(file)
    try
        poll ? poll_file(file) : watch_file(file)
    catch err
        if Sys.islinux() && err isa Base.IOError && err.code == -28  # ENOSPC; issue #1010
            @warn """Revise was unable to watch files for changes via inotify (ENOSPC).
            This can happen because:
            - the filesystem does not support inotify (e.g., a WSL `/mnt/...` drive or
              some network mounts);
            - a per-user-namespace limit is in effect (common inside containers,
              snaps, or Flatpaks), in which case `cat /proc/sys/fs/inotify/max_user_watches`
              may report a large value that is not the limit actually enforced;
            - the per-user `max_user_watches` limit is genuinely exhausted.
            As a workaround, set the environment variable `JULIA_REVISE_POLL=1` before
            `using Revise` to poll the filesystem instead of using inotify.
            If `max_user_watches` is genuinely the cause, raise it with, e.g.,
            `echo 65536 | sudo tee /proc/sys/fs/inotify/max_user_watches` (administrative
            privileges required).
            See https://github.com/timholy/Revise.jl/issues/26 for more information.""" maxlog=1
        end
        rethrow(err)
    end
    return nothing
end

"""
    Revise.tracking_Main_includes[]

Returns `true` if files directly included from the REPL should be tracked.
The default is `false`. See the documentation regarding the `JULIA_REVISE_INCLUDE`
environment variable to customize it.
"""
const tracking_Main_includes = Ref(false)

include("relocatable_exprs.jl")
include("types.jl")
include("utils.jl")
include("parsing.jl")
include("lowered.jl")
include("loading.jl")
include("visit.jl")
include("pkgs.jl")
include("stale_load.jl")
include("git.jl")
include("recipes.jl")
include("logging.jl")
include("callbacks.jl")

### Globals to keep track of state

# All of Revise's mutable global state (the dictionaries, sets, and vectors
# defined below) is protected by a single coarse lock. A coarse lock is used
# because these structures are interdependent and are touched from several
# threads: the REPL/interactive thread (via `revise`), the package-load callback
# (`watch_package`, which since Julia 1.12 can run on a background thread when
# `require` finishes there), and the file/manifest-watcher tasks. Earlier
# per-structure locks did not compose, so a reader on one thread could observe a
# dictionary mid-rehash while a writer on another thread mutated it, which
# segfaults.
#
# The lock is a `ReentrantLock`, so nested acquisitions on the same task are
# fine. It is held only around state access, with one deliberate exception:
# `revise` holds it across evaluation of revised code to serialize concurrent
# revisions, as it always has (see issues #837 and #845). It must NOT be held
# across a blocking `wait`/`sleep`; the watcher tasks therefore acquire it only
# to enqueue work, never while waiting for filesystem events.
#
# Guards: `watched_files`, `watched_manifests`, `revision_queue`, `queue_errors`,
# `pkgdatas`, `included_files`, `cache_file_key`, `src_file_key`,
# `dont_watch_pkgs`, `silence_pkgs`, `worker_replay_log`, the `user_callbacks_*`
# collections, and the `@require` bookkeeping. (`types_cache` in visit.jl has its
# own independent lock, on a separate code path.)
const revise_lock = ReentrantLock()

"""
    Revise.watched_files

Global variable, `watched_files[dirname]` returns the collection of files in `dirname`
that we're monitoring for changes. The returned value has type [`Revise.WatchList`](@ref).

This variable allows us to watch directories rather than files, reducing the burden on
the OS.
"""
const watched_files = Dict{String,WatchList}()

"""
    Revise.watched_manifests

Global variable, a set of `Manifest.toml` files from the active projects used during this session.
"""
const watched_manifests = Set{String}()

"""
    Revise.extensions_stale

Global variable, set when the active manifest changes so that the next [`revise`](@ref)
loads newly declared package extensions (see `load_new_extensions`).
"""
const extensions_stale = Threads.Atomic{Bool}(false)

"""
    Revise.revision_queue

Global variable, `revision_queue` holds `(pkgdata,filename)` pairs that we need to revise, meaning
that these files have changed since we last processed a revision.
This list gets populated by callbacks that watch directories for updates.
"""
const revision_queue = Set{Tuple{PkgData,String}}()

"""
    Revise.queue_errors

Global variable, maps `(pkgdata, filename)` pairs that errored upon last revision to
`(exception, backtrace)`.
"""
const queue_errors = Dict{Tuple{PkgData,String},Tuple{Exception, Any}}() # locking is covered by revise_lock

"""
    Revise.duplicated_signatures

Global variable, maps each method signature currently defined in more than one place
within a precompilable package to the list of `LineNumberNode`s where it is defined.
Such duplicates evaluate successfully in the running session but cause the next
precompilation to fail with "Method overwriting is not permitted during Module
precompilation". See [`Revise.duplicate_methods`](@ref). Locking is covered by `revise_lock`.
"""
const duplicated_signatures = Dict{MethodInfoKey,Vector{LineNumberNode}}()

"""
    Revise.missing_file_grace

A tracked file can be missing transiently: code generators often delete a whole
directory of sources and rewrite it over several seconds, and an editor's
atomic-rename save passes through a deleted state. Deleting the file's methods
at the first `revise()` that lands in such a window would be destructive, so a
missing file is instead kept on [`Revise.revision_queue`](@ref) and revisited:
only if it is still missing `missing_file_grace[]` seconds (default: 5.0) after
first being noticed does `revise` delete its methods. Set this to `Inf` if
sources are regenerated by a slow external process, or to `0.0` to delete
methods immediately.

Locking is covered by `revise_lock`.
"""
const missing_file_grace = Ref(5.0)

"""
    Revise.rethrow_errors

A `Ref{Bool}` (default `false`) controlling how Revise handles errors it catches.

By default, Revise catches errors that arise while parsing, deleting, or
evaluating revised code, records them in [`Revise.queue_errors`](@ref), reports
them, and keeps the session running. Setting `Revise.rethrow_errors[] = true`
(which takes effect immediately in a running session) makes those catch sites
rethrow instead, so that the first failure propagates to the caller of
[`revise`](@ref) (or `includet`, `Revise.track`, ...) with its original
backtrace. This is intended for debugging Revise itself.

Two kinds of failure are thrown only once the stage of revision that produced them
is complete: evaluation of revised expressions, where a failed expression is retried
as long as other expressions in the same revision succeed (it may use a definition
from a file evaluated later), and re-evaluation of methods and types after a binding
changes. These are thrown wrapped in a `CapturedException` that carries the original
backtrace, so turning this on does not change which expressions these stages
successfully revise.

Independent of this setting, Revise records each error caught at these sites in the
"Error" group of [`Revise.debug_logger`](@ref), along with its backtrace.
"""
const rethrow_errors = Ref(false)

# Record an error caught by Revise in the "Error" group of the debug log. `kwargs`
# are added to the log record.
function log_caught(err, bt, msg::AbstractString; kwargs...)
    with_logger(_debug_logger) do
        @debug msg _group="Error" time=time() exception=(err, bt) kwargs...
    end
    return nothing
end

# Log a caught error and rethrow it if `throw` or `rethrow_errors[]` is true.
# Must be called from within a `catch` block.
function handle_caught(err, bt, msg::AbstractString; throw::Bool=false, kwargs...)
    log_caught(err, bt, msg; kwargs...)
    (throw || rethrow_errors[]) && rethrow()
    return nothing
end

# Throw an error recorded in an earlier `catch` block, if `rethrow_errors[]` is true.
throw_deferred(err, bt) = rethrow_errors[] && Base.throw(CapturedException(err, bt))

# When a queued file is missing at revision time, records when `revise` first
# noticed the absence; the entry is removed when the file reappears. Locking is
# covered by `revise_lock`.
const missing_file_times = Dict{Tuple{PkgData,String},Float64}()

# Can we revise types? This is assigned in __init__() based on the Julia version
# and preference.
const __bpart__ = Ref(false)

"""
    Revise.NOPACKAGE

Global variable; default `PkgId` used for files which do not belong to any
package, but still have to be watched because user callbacks have been
registered for them.
"""
const NOPACKAGE = PkgId(nothing, "")

"""
    Revise.pkgdatas

`pkgdatas` is the core information that tracks the relationship between source code
and julia objects, and allows re-evaluation of code in the proper module scope.
It is a dictionary indexed by PkgId:
`pkgdatas[id]` returns a value of type [`Revise.PkgData`](@ref).
"""
const pkgdatas = Dict{PkgId,PkgData}(NOPACKAGE => PkgData(NOPACKAGE))

# Accessors that take `revise_lock` for the duration of a single `pkgdatas`
# operation. Use these (rather than touching `pkgdatas` directly) anywhere that
# might run concurrently with package loading, so a read never observes the
# dictionary mid-rehash. They release the lock before returning, so the result
# may be stale by the time it is used; any authoritative read-modify-write must
# happen inside its own `@lock revise_lock` block.
getpkgdata(id::PkgId) = @lock revise_lock get(pkgdatas, id, nothing)
haspkgdata(id::PkgId) = @lock revise_lock haskey(pkgdatas, id)
allpkgdatas() = @lock revise_lock collect(values(pkgdatas))

"""
    Revise.rewritten_caches

Set of packages that have lost the source snapshot of at least one file because another
process rebuilt or removed their precompile cache. The path of a cache file is determined
by the active project and the compile flags rather than by the source, so a `using` or
`Pkg.precompile` in a separate process overwrites the very file this session recorded.

Revise compares an edit against the source the session loaded, so for a file whose
snapshot is gone there is nothing to compare against and no revision is attempted: the
file's definitions stay as they were, and each attempt raises a
[`Revise.StaleCacheError`](@ref). Only a restart recovers them, so a non-empty
`rewritten_caches` keeps the prompt yellow for the rest of the session. Files whose source
was identical in both builds, and every other package, are unaffected; where
[`Revise.hold_cache!`](@ref) applies, the snapshot survives the rebuild and nothing is
lost at all.
"""
const rewritten_caches = Set{PkgId}()

"""
    Revise.included_files

Global variable, `included_files` gets populated by callbacks we register with `include`.
It's used to track non-precompiled packages and, optionally, user scripts (see docs on
`JULIA_REVISE_INCLUDE`).
"""
const included_files = Tuple{Module,String}[]  # (module, filename); see issue #947

"""
    expected_juliadir()

This is the path where we ordinarily expect to find a copy of the julia source files,
as well as the source cache. For `juliadir` we additionally search some fallback
locations to handle various corrupt and incomplete installations.
"""
expected_juliadir() = joinpath(Sys.BINDIR, Base.DATAROOTDIR, "julia")

"""
    Revise.basesrccache

Full path to the running Julia's cache of source code defining `Base`.
"""
global basesrccache::String

"""
    Revise.basebuilddir

Julia's top-level directory when Julia was built, as recorded by the entries in
`Base._included_files`.
"""
global basebuilddir::String

# issue #835: compute at run time so this reflects the running Julia, not the Julia
# that precompiled Revise (the two can differ for relocated/cache-compatible installs)
function find_basebuilddir()
    # issue #1045: non-incremental PackageCompiler sysimages have no sysimg.jl entry
    idx = findfirst(x -> endswith(x[2], "sysimg.jl"), Base._included_files)
    idx === nothing ? expected_juliadir() : dirname(dirname(Base._included_files[idx][2]))
end

function fallback_juliadir(candidate = expected_juliadir())
    if !isdir(joinpath(candidate, "base"))
        while true
            trydir = joinpath(candidate, "base")
            isdir(trydir) && break
            trydir = joinpath(candidate, "share", "julia", "base")
            if isdir(trydir)
                candidate = joinpath(candidate, "share", "julia")
                break
            end
            next_candidate = dirname(candidate)
            next_candidate == candidate && break
            candidate = next_candidate
        end
    end
    normpath(candidate)
end

# issue #717: point users at their actual depot. Stale caches are written to
# the first depot entry, which honors a custom DEPOT_PATH rather than ~/.julia.
function revise_cache_dir()
    major, minor = Base.VERSION.major, Base.VERSION.minor
    depot = isempty(DEPOT_PATH) ? joinpath(homedir(), ".julia") : first(DEPOT_PATH)
    return joinpath(depot, "compiled", "v$major.$minor", "Revise")
end

function find_juliadir()
    candidate = expected_juliadir()
    isdir(candidate) && return normpath(candidate)
    # Couldn't find julia dir in the expected place.
    # Let's look in the source build also - it's possible that the Makefile didn't
    # set up the symlinks.
    # N.B.: We need to make sure here that the julia we're running is actually
    # the one being built. It's very common on buildbots that the original build
    # dir exists, but is a different julia that is currently being built.
    if Sys.BINDIR == joinpath(basebuilddir, "usr", "bin")
        return normpath(basebuilddir)
    end

    @warn "Unable to find julia source directory in the expected places.\n
           Looking in fallback locations. If this happens on a non-development build, please file an issue."
    return fallback_juliadir(candidate)
end

"""
    Revise.juliadir

Constant specifying full path to julia top-level source directory.
This should be reliable even for local builds, cross-builds, and binary installs.
"""
global juliadir::String

const cache_file_key = Dict{String,String}() # corrected=>uncorrected filenames
const src_file_key   = Dict{String,String}() # uncorrected=>corrected filenames

"""
    Revise.dont_watch_pkgs

Global variable containing the set of packages that Revise will not track.

!!! warning "Deprecated as of Revise 3.13"
    Direct modification of `dont_watch_pkgs` (e.g., `push!(Revise.dont_watch_pkgs, :PkgName)`)
    is deprecated and may be removed in a future release.
    Use [`Revise.dont_watch`](@ref) and [`Revise.allow_watch`](@ref) instead,
    which also persist your settings across Julia sessions via Preferences.jl.

See also [`Revise.silence`](@ref).
"""
const dont_watch_pkgs = Set{Symbol}()
const silence_pkgs = Set{String}()

# Revise pins its OWN method dispatch to the world age captured at `__init__` (`worldage[]`),
# so that revising a method Revise itself calls (e.g. via `track(Base)`) cannot invalidate
# Revise's machinery mid-operation (issue #552). User code is still evaluated at the latest
# world: JuliaInterpreter threads the latest world through each `Frame`. `worldage[]` is
# `nothing` until `__init__` runs, in which case `frozen` degrades to `invokelatest`.
#
# Every entry point that user code or Julia itself calls in the latest world (`revise`,
# `track`, `includet`, `entr`, `errors`, `retry`, `add_callback`, `remove_callback`,
# `add_require`, `watch_package_callback`) is a thin shim `f(args...) = frozen(_f, args...)`
# whose `_f` body does the work. Inside a pinned body, anything supplied by user code
# (callbacks, `mapexpr`, exception display) must be reached via `invokelatest`. The
# "Frozen world" testset checks that no entry point has static edges into the engine.
const worldage = Ref{Union{Nothing,UInt}}(nothing)

# Both branches must reach `f` through a runtime dispatch. A direct call `f(args...)` would
# give the *caller's* compiled code inference edges into everything `f` calls; a package
# loaded later that invalidates any of that would then invalidate the caller too, and
# recompiling the caller re-infers `f`'s whole call graph in the latest world -- the very
# cost the world pin exists to avoid (issue #1134).
@inline function frozen(f, args...; kwargs...)
    w = worldage[]
    return w === nothing ? Base.invokelatest(f, args...; kwargs...) : Base.invoke_in_world(w, f, args...; kwargs...)
end

"""
    Revise.advance_world!()

Re-pin Revise's own method dispatch to the current world age. Revise calls this once during
`__init__`; thereafter it stays fixed, so in ordinary use Revise runs at the world it froze at
initialization and is unaffected by later (re)definitions. Call this manually only after
deliberately revising Revise itself or one of its dependencies (CodeTracking, JuliaInterpreter,
LoweredCodeUtils, OrderedCollections), to make those changes take effect in Revise's machinery.
"""
advance_world!() = (worldage[] = Base.get_world_counter(); nothing)

function collect_mis(sigs)
    mis = Core.MethodInstance[]
    world = Base.get_world_counter()
    for tt in sigs
        matches = Base._methods_by_ftype(tt, 10, world)::Vector
        for mm in matches
            m = mm.method
            for mi in Base.specializations(m)
                if mi.specTypes <: tt
                    push!(mis, mi)
                end
            end
        end
    end
    return mis
end

##
## The inputs are sets of expressions found in each file.
## Some of those expressions will generate methods which are identified via their signatures.
## From "old" expressions we know their corresponding signatures, but from "new"
## expressions we have not yet computed them. This makes old and new asymmetric.
##
## Strategy:
## - For every old expr not found in the new ones,
##     + delete the corresponding methods (using the signatures we've previously computed)
##     + remove the sig entries from CodeTracking.method_info
##   Best to do all the deletion first (across all files and modules) in case a method is
##   simply being moved from one file to another.
## - For every new expr found among the old ones,
##     + update the location info in CodeTracking.method_info
## - For every new expr not found in the old ones,
##     + eval the expr
##     + extract signatures
##     + add to the ModuleExprsInfos
##     + add to CodeTracking.method_info
##
## Interestingly, the ex=>mt_sigs link may not be the same as the mt_sigs=>ex link.
## Consider a conditional block,
##     if Sys.islinux()
##         f() = 1
##         g() = 2
##     else
##         g() = 3
##     end
## From the standpoint of Revise's diff-and-patch functionality, we should look for
## diffs in this entire block. (Really good backedge support---or a variant of `lower` that
## links back to the specific expression---might change this, but for
## now this is the right strategy.) From the standpoint of CodeTracking, we should
## link the signature to the actual method-defining expression (either :(f() = 1) or :(g() = 2)).

# TODO
# - Correct evaluation order (type & method rewrite at the same time)
# - Simplify type matching algorithm

function delete_missing!(
        exs_infos_old::ExprsInfos, exs_infos_new::ExprsInfos,
        reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt,
        predictions::TypePredictions = TypePredictions(),
    )
    with_logger(_debug_logger) do
        for (rex, exinfos) in exs_infos_old
            haskey(exs_infos_new, rex) && continue
            # ex was deleted
            exinfos === nothing && continue
            for exinfo in exinfos
                if exinfo isa SigInfo
                    # Method deletions are never skipped on the strength of a
                    # prediction: a textually identical signature may dispatch on a
                    # type that is itself being redefined, in which case the new
                    # method is distinct from the old one and the old one must go.
                    handle_method_deletion!(exinfo, rex, reeval_list, world)
                elseif __bpart__[]
                    typeinfo = exinfo::TypeInfo
                    oldtype = prediction_preserves_type(predictions, typeinfo, world)
                    if oldtype !== nothing
                        # The new source redefines this type equivalently, so
                        # evaluation will keep the existing binding and the
                        # subtype-tree walk is unnecessary (issue #1022). The
                        # prediction is re-checked after evaluation; see `revise`.
                        push!(predictions.skipped, (typeinfo, oldtype))
                        continue
                    end
                    handle_type_deletion!(typeinfo, reeval_list, handled_types, world)
                end
            end
        end
    end
    return exs_infos_old
end

# Return the existing type when `predictions` says the new code redefines
# `typeinfo`'s type equivalently (so its deletion walk can be skipped), else `nothing`.
function prediction_preserves_type(predictions::TypePredictions, typeinfo::TypeInfo, world::UInt)
    tn = typeinfo.typname
    get(predictions.preserved, (tn.module, tn.name), false) || return nothing
    Base.invoke_in_world(world, isdefinedglobal, tn.module, tn.name) || return nothing
    existing = Base.invoke_in_world(world, getglobal, tn.module, tn.name)
    existing isa Type || return nothing
    return existing
end

const empty_exs_infos = ExprsInfos()
function delete_missing!(
        mod_exs_infos_old::ModuleExprsInfos, mod_exs_infos_new::ModuleExprsInfos,
        reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt,
        predictions::TypePredictions = TypePredictions(),
    )
    for (mod, exs_infos_old) in mod_exs_infos_old
        exs_infos_new = get(mod_exs_infos_new, mod, empty_exs_infos)
        delete_missing!(exs_infos_old, exs_infos_new, reeval_list, handled_types, world, predictions)
        retract_dropped_exports!(mod, exs_infos_old, exs_infos_new)
    end
    return mod_exs_infos_old
end

# issue #633: a name dropped from a module's `export` list must be un-exported,
# otherwise modules that already did `using ThatModule` keep resolving it. Likewise, a
# name dropped from a `public` list must not stay declared public. This needs
# `Base.set_binding_visibility!`, the accessor that can lower a binding's
# declared visibility to `:none`; it does not exist before Julia 1.14, where
# retracting a declaration is impossible and this is a no-op.
@static if isdefined(Base, :set_binding_visibility!)
    function retract_dropped_exports!(mod::Module, exs_infos_old::ExprsInfos, exs_infos_new::ExprsInfos)
        old = declared_visibility(exs_infos_old)
        isempty(old) && return nothing
        new = declared_visibility(exs_infos_new)
        for (name, vis) in old
            get(new, name, :none) === vis && continue
            # If `name` has a new declaration, evaluating the new source applies it. Clear
            # the old one first: Julia refuses to export a name already declared public.
            Base.set_binding_visibility!(mod, name, :none)
        end
        return nothing
    end

    # Map each name in an `export` or `public` statement to `:export` or `:public`.
    function declared_visibility(exs_infos::ExprsInfos)
        visibility = Dict{Symbol,Symbol}()
        for rex in keys(exs_infos)
            add_declared_visibility!(visibility, rex.ex)
        end
        return visibility
    end

    # `parse_source!` stores each top-level statement wrapped in a `:block` (and
    # conditional/`for`-`include` groups can nest further), so recurse to reach
    # the `:export` or `:public` expression.
    function add_declared_visibility!(visibility::Dict{Symbol,Symbol}, @nospecialize(ex))
        isa(ex, Expr) || return visibility
        head = ex.head
        if head === :export || head === :public
            for a in ex.args
                a isa Symbol && (visibility[a] = head)
            end
        elseif head === :block || head === :toplevel
            for a in ex.args
                add_declared_visibility!(visibility, a)
            end
        end
        return visibility
    end
else
    retract_dropped_exports!(::Module, ::ExprsInfos, ::ExprsInfos) = nothing
end

# Bindings to retract after revising the inclusion `idx` of `file`.
struct Retraction
    pkgdata::PkgData
    file::String
    idx::Int
    mod_exs_infos_old::ModuleExprsInfos
    mod_exs_infos_new::ModuleExprsInfos
end

# A type whose definition was removed from the inclusion `idx` of a file in `pkgdata`. `type`
# is the value of `mod.name` before the revision.
struct RemovedType
    pkgdata::PkgData
    idx::Int
    mod::Module
    name::Symbol
    type::Type
    RemovedType(pkgdata::PkgData, idx::Int, mod::Module, name::Symbol, @nospecialize(type::Type)) =
        new(pkgdata, idx, mod, name, type)
end

# Append the types that `r` removes from its file. The definition may have moved to a file
# that is not known yet, or be generated by a macro, so whether to retract the binding is
# decided after evaluation; see `retract_removed_types!`.
function add_removed_types!(removed_types::Vector{RemovedType}, r::Retraction, world::UInt)
    __bpart__[] || return removed_types
    (; pkgdata, idx, mod_exs_infos_old, mod_exs_infos_new) = r
    defaultmode = default_revise_mode(pkgdata)
    for (mod, exs_infos_old) in mod_exs_infos_old
        exs_infos_new = get(mod_exs_infos_new, mod, empty_exs_infos)
        removed = Set{Tuple{Module,Symbol}}()
        for (rex, exinfos) in exs_infos_old
            haskey(exs_infos_new, rex) || add_defined_types!(removed, mod, rex, exinfos)
        end
        isempty(removed) && continue
        revise_mode(mod, defaultmode) === :sigs && continue   # does not evaluate type definitions
        defined = Set{Tuple{Module,Symbol}}()
        for (rex, exinfos) in exs_infos_new
            add_defined_types!(defined, mod, rex, exinfos)
        end
        for (tmod, name) in setdiff!(removed, defined)
            Base.isgensym(name) && continue
            Base.invoke_in_world(world, isdefinedglobal, tmod, name) || continue
            T = Base.invoke_in_world(world, getglobal, tmod, name)
            T isa Type && is_canonical_binding(T, tmod, name) && push!(removed_types, RemovedType(pkgdata, idx, tmod, name, T))
        end
    end
    return removed_types
end

# Whether `T`, the value of `mod.name`, was defined under that name rather than being an
# alias or an import.
function is_canonical_binding(@nospecialize(T::Type), mod::Module, name::Symbol)
    dt = Base.unwrap_unionall(T)
    return dt isa DataType && dt.name.module === mod && dt.name.name === name && dt.name.wrapper === T
end

# Collect `(module, name)` for the types that `rex`, an expression of `mod`, defines: those
# recorded in `exinfos`, and those apparent from the source.
function add_defined_types!(types::Set{Tuple{Module,Symbol}}, mod::Module, rex::RelocatableExpr,
                            exinfos::Union{Nothing,Vector{Union{SigInfo,TypeInfo}}})
    if exinfos !== nothing
        for exinfo in exinfos
            exinfo isa TypeInfo && push!(types, (exinfo.typname.module, exinfo.typname.name))
        end
    end
    return add_defined_types!(types, mod, rex.ex)
end

# This descends into conditionals and macro calls (e.g. `@kwdef`), but not into code that
# cannot define a type in `mod` when it is evaluated.
function add_defined_types!(types::Set{Tuple{Module,Symbol}}, mod::Module, @nospecialize(ex))
    isa(ex, Expr) || return types
    head = ex.head
    if head === :struct || head === :abstract || head === :primitive
        name = ex.args[head === :struct ? 2 : 1]
        isexpr(name, :(<:)) && (name = (name::Expr).args[1])
        isexpr(name, :curly) && (name = (name::Expr).args[1])
        name isa Symbol && push!(types, (mod, name))
    elseif !(head === :function || head === :-> || head === :macro || head === :quote || head === :module)
        for a in ex.args
            add_defined_types!(types, mod, a)
        end
    end
    return types
end

# Retract globals removed from a file (issues #1106 and #1107). Requires
# `Base.delete_binding` (Julia 1.12+); the fallback is a no-op.
@static if isdefined(Base, :delete_binding)
    function retract_removed_bindings!(r::Retraction, world::UInt, batch::Vector{Retraction} = Retraction[])
        (; pkgdata, idx, mod_exs_infos_old, mod_exs_infos_new) = r
        defaultmode = default_revise_mode(pkgdata)
        for (mod, exs_infos_old) in mod_exs_infos_old
            exs_infos_new = get(mod_exs_infos_new, mod, empty_exs_infos)
            mode = revise_mode(mod, defaultmode)
            # Retract assignments only when the mode can re-evaluate them.
            retract_assigns = mode === :eval || mode === :evalassign
            removed = Set{Symbol}()
            for rex in keys(exs_infos_old)
                haskey(exs_infos_new, rex) && continue
                add_imported_names!(removed, rex.ex)
                retract_assigns && add_assigned_names!(removed, rex.ex)
            end
            isempty(removed) && continue
            # Preserve bindings from unchanged statements.
            kept, reestablished = Set{Symbol}(), Set{Symbol}()
            for rex in keys(exs_infos_new)
                names = haskey(exs_infos_old, rex) ? kept : reestablished
                add_imported_names!(names, rex.ex)
                retract_assigns && add_assigned_names!(names, rex.ex)
            end
            # Other files may bind the same names, e.g. each with its own `using Pkg: foo`.
            # Skip the scan when this file rebinds them all, e.g. `const N = 1` -> `const N = 2`.
            all(n -> n in kept || n in reestablished, removed) ||
                add_names_bound_elsewhere!(kept, reestablished, removed, pkgdata, idx, mod, batch, retract_assigns)
            with_logger(_debug_logger) do
                for name in removed
                    name in kept && continue
                    Base.invoke_in_world(world, isdefinedglobal, mod, name) || continue
                    @debug "DeleteBinding" _group="Action" time=time() deltainfo=(mod, name)
                    Base.delete_binding(mod, name)
                    # Restore an implicit import shadowed by the removed binding.
                    name in reestablished || restore_implicit_import!(mod, name)
                end
            end
        end
        return nothing
    end

    # Add the names that `pkgdata`'s other inclusions bind in `mod`, stopping once all of
    # `removed` is kept. Files with a pending retraction in `batch` still store their old
    # expressions; diff those against the new.
    function add_names_bound_elsewhere!(
            kept::Set{Symbol}, reestablished::Set{Symbol}, removed::Set{Symbol}, pkgdata::PkgData,
            idx::Int, mod::Module, batch::Vector{Retraction}, retract_assigns::Bool,
        )
        current = Dict{Tuple{String,Int},ModuleExprsInfos}()
        for r in batch
            r.pkgdata === pkgdata && (current[(r.file, r.idx)] = r.mod_exs_infos_new)
        end
        for (j, file) in enumerate(srcfiles(pkgdata))
            j == idx && continue
            mod_exs_infos_new = try
                source_view(pkgdata, file, j, current)
            catch err
                err isa StaleCacheError || rethrow()
                continue
            end
            exs_infos_old = get(fileinfo(pkgdata, j).mod_exs_infos, mod, empty_exs_infos)
            exs_infos_new = get(mod_exs_infos_new, mod, empty_exs_infos)
            unchanged = exs_infos_new === exs_infos_old
            for rex in keys(exs_infos_new)
                names = (unchanged || haskey(exs_infos_old, rex)) ? kept : reestablished
                add_imported_names!(names, rex.ex)
                retract_assigns && add_assigned_names!(names, rex.ex)
            end
            all(in(kept), removed) && break
        end
        return nothing
    end

    # Collect names explicitly bound by `import` and `using` statements.
    function add_imported_names!(names::Set{Symbol}, @nospecialize(ex))
        isa(ex, Expr) || return names
        if ex.head === :import || ex.head === :using
            for a in ex.args
                if isexpr(a, :(:))
                    aargs = (a::Expr).args
                    for i in 2:length(aargs)
                        add_import_binding!(names, aargs[i])
                    end
                elseif ex.head === :import
                    add_import_binding!(names, a)
                end
            end
        elseif ex.head === :block || ex.head === :toplevel
            for a in ex.args
                add_imported_names!(names, a)
            end
        end
        return names
    end

    function add_import_binding!(names::Set{Symbol}, @nospecialize(a))
        if isexpr(a, :as)
            b = (a::Expr).args[2]
            b isa Symbol && push!(names, b)
        elseif isexpr(a, :.)
            b = last((a::Expr).args)
            b isa Symbol && push!(names, b)
        end
        return names
    end

    # Collect top-level assignment targets without descending into local scopes.
    function add_assigned_names!(names::Set{Symbol}, @nospecialize(ex))
        isa(ex, Expr) || return names
        if is_doc_expr(ex)
            return add_assigned_names!(names, ex.args[4])
        end
        head = ex.head
        if head === :block || head === :toplevel || head === :const || head === :global
            for a in ex.args
                if a isa Symbol
                    (head === :const || head === :global) && push!(names, a)
                else
                    add_assigned_names!(names, a)
                end
            end
        elseif head === :(=)
            lhs = ex.args[1]
            # `:call` and `:where` targets define methods.
            if !(isexpr(lhs, :call) || isexpr(lhs, :where))
                add_assignment_target!(names, lhs)
                rhs = ex.args[2]
                isexpr(rhs, :(=)) && add_assigned_names!(names, rhs)   # chained `a = b = …`
            end
        end
        return names
    end

    function add_assignment_target!(names::Set{Symbol}, @nospecialize(lhs))
        if lhs isa Symbol
            push!(names, lhs)
        elseif isexpr(lhs, :(::), 2)
            add_assignment_target!(names, (lhs::Expr).args[1])
        elseif isexpr(lhs, :tuple) || isexpr(lhs, :parameters)
            for a in (lhs::Expr).args
                add_assignment_target!(names, a)
            end
        elseif isexpr(lhs, :curly)
            a = (lhs::Expr).args[1]
            a isa Symbol && push!(names, a)
        end
        return names
    end

    # Return the module supplying an implicit binding, if any.
    function implicit_export_source(mod::Module, n::Symbol)
        for used in ccall(:jl_module_usings, Any, (Any,), mod)::Vector{Any}
            used isa Module || continue
            @invokelatest(Base.isexported(used, n)) || continue
            @invokelatest(isdefined(used, n)) || continue
            return used
        end
        return nothing
    end
    # Delete the binding `mod.name`, for which the revised source has no definition, and
    # restore an implicit import that it shadowed.
    function delete_undefined_binding!(mod::Module, name::Symbol)
        with_logger(_debug_logger) do
            @debug "DeleteBinding" _group="Action" time=time() deltainfo=(mod, name)
            Base.delete_binding(mod, name)
            restore_implicit_import!(mod, name)
        end
        return nothing
    end

    function restore_implicit_import!(mod::Module, name::Symbol)
        src = implicit_export_source(mod, name)
        src === nothing || import_binding!(mod, name, src)
        return nothing
    end

    # Find the functions and types conflicting with a new import or assignment in `r`.
    # Julia refuses to replace such a definition by an import (it only prints a warning) or
    # by a non-`const` assignment, so its binding must be deleted before evaluation. Add the
    # methods and types that use the old definition to `reeval_list`; this can extract
    # signatures, so call this before deleting any binding (see `retract_or_defer!`).
    function find_replaced_definitions!(
            replaced::Set{Tuple{Module,Symbol}}, r::Retraction, removed_types::Vector{RemovedType},
            reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt,
        )
        (; pkgdata, mod_exs_infos_old, mod_exs_infos_new) = r
        defaultmode = default_revise_mode(pkgdata)
        for (mod, exs_infos_new) in mod_exs_infos_new
            exs_infos_old = get(mod_exs_infos_old, mod, empty_exs_infos)
            mode = revise_mode(mod, defaultmode)
            names = Set{Symbol}()
            for rex in keys(exs_infos_new)
                haskey(exs_infos_old, rex) && continue
                add_imported_names!(names, rex.ex)
                (mode === :eval || mode === :evalassign) && add_assigned_names!(names, rex.ex)
            end
            for name in names
                (mod, name) in replaced && continue
                Base.invoke_in_world(world, isdefinedglobal, mod, name) || continue
                val = Base.invoke_in_world(world, getglobal, mod, name)
                if val isa Function
                    parentmodule(val) === mod && nameof(val) === name || continue
                    users = old_methods_with(typeof(val).name)
                    if users !== nothing
                        maybe_extract_sigs_for_meths(users)
                        # Methods defined elsewhere, e.g., at the REPL, would be lost
                        all(m -> haskey(CodeTracking.method_info, MethodInfoKey(m)), methods(val)) || continue
                        union!(reeval_list, users)
                    end
                elseif val isa Type
                    any(removed -> removed.mod === mod && removed.name === name, removed_types) || continue
                    val in handled_types ||
                        record_invalidations_for_type_deletion!(val, reeval_list, handled_types, all_named_types(world))
                else
                    continue
                end
                push!(replaced, (mod, name))
            end
        end
        return replaced
    end

    function delete_bindings!(bindings)
        with_logger(_debug_logger) do
            for (mod, name) in bindings
                @debug "DeleteBinding" _group="Action" time=time() deltainfo=(mod, name)
                Base.delete_binding(mod, name)
            end
        end
        return nothing
    end

    # Drop the imports made by `import_binding!` of names that `r` newly defines. Julia lets
    # a definition shadow an implicit import, but not the explicit one that stands in for it.
    function retract_restored_imports!(r::Retraction)
        isempty(restored_imports) && return nothing
        for (mod, exs_infos_new) in r.mod_exs_infos_new
            exs_infos_old = get(r.mod_exs_infos_old, mod, empty_exs_infos)
            names, types = Set{Symbol}(), Set{Tuple{Module,Symbol}}()
            for (rex, exinfos) in exs_infos_new
                haskey(exs_infos_old, rex) && continue
                add_assigned_names!(names, rex.ex)
                add_function_names!(names, rex.ex)
                add_defined_types!(types, mod, rex, exinfos)
            end
            for (tmod, name) in types
                tmod === mod && push!(names, name)
            end
            for name in names
                (mod, name) in restored_imports || continue
                delete!(restored_imports, (mod, name))
                Base.delete_binding(mod, name)
            end
        end
        return nothing
    end
else
    retract_removed_bindings!(::Retraction, ::UInt, ::Vector{Retraction} = Retraction[]) = nothing
    delete_undefined_binding!(::Module, ::Symbol) = nothing
    retract_restored_imports!(::Retraction) = nothing
    find_replaced_definitions!(replaced::Set{Tuple{Module,Symbol}}, ::Retraction, ::Vector{RemovedType},
                               ::IdSet{Union{Method,Type}}, ::IdSet{Type}, ::UInt) = replaced
    delete_bindings!(_) = nothing
end

# The names `(mod, name)` that Revise imported with `import_binding!`. Guarded by `revise_lock`.
const restored_imports = Set{Tuple{Module,Symbol}}()

# Import `name` from `src`, a module that `mod` is `using` and that exports `name`, after
# deleting a binding of `mod` that shadowed it. An explicit import is needed because
# deletion does not bring back the implicit one on every Julia version.
function import_binding!(mod::Module, name::Symbol, src::Module)
    Core.eval(mod, Expr(:using, Expr(:(:), Expr(:., fullname(src)...), Expr(:., name))))
    @lock revise_lock push!(restored_imports, (mod, name))
    return nothing
end

# Collect the unqualified names of the functions that `ex` declares or adds methods to,
# including definitions inside a macro call, such as `@inline f(x) = 1`.
function add_function_names!(names::Set{Symbol}, @nospecialize(ex))
    isa(ex, Expr) || return names
    head = ex.head
    if head === :function || head === :(=)
        sig = ex.args[1]
        while isexpr(sig, :where) || (isexpr(sig, :(::), 2) && isexpr(sig.args[1], (:call, :where)))
            sig = (sig::Expr).args[1]
        end
        if isexpr(sig, :call)
            sig = (sig::Expr).args[1]
        elseif head === :(=)
            return names
        end
        sig isa Symbol && push!(names, sig)
    elseif head === :block || head === :toplevel || head === :macrocall
        for a in ex.args
            add_function_names!(names, a)
        end
    end
    return names
end

# Retract now, or append to `retractions` when the caller runs retractions only after
# every file's deletions. Deleting methods or types can extract signatures from files not
# yet parsed (see `record_invalidations_for_type_deletion!`); that evaluates their
# signatures in the latest world, where an import retracted earlier in the batch is
# unbound even if the revised source re-imports it.
function retract_or_defer!(retractions::Union{Nothing,Vector{Retraction}}, pkgdata::PkgData,
                           file::AbstractString, idx::Int, mod_exs_infos_old::ModuleExprsInfos,
                           mod_exs_infos_new::ModuleExprsInfos, world::UInt)
    r = Retraction(pkgdata, String(file)::String, idx, mod_exs_infos_old, mod_exs_infos_new)
    if retractions === nothing
        retract_removed_bindings!(r, world)
    else
        push!(retractions, r)
    end
    return nothing
end

# `true` if diffing old against new will delete at least one expression that defined
# a type. This gates the prediction pass: when no type deletion is pending, there is
# nothing for a prediction to save.
function has_pending_type_deletion(mod_exs_infos_new::ModuleExprsInfos, mod_exs_infos_old::ModuleExprsInfos)
    for (mod, exs_infos_old) in mod_exs_infos_old
        exs_infos_new = get(mod_exs_infos_new, mod, empty_exs_infos)
        for (rex, exinfos) in exs_infos_old
            haskey(exs_infos_new, rex) && continue
            isempty(add_defined_types!(Set{Tuple{Module,Symbol}}(), mod, rex, exinfos)) || return true
        end
    end
    return false
end
has_pending_type_deletion(@nospecialize(_), ::ModuleExprsInfos) = false

# Run the type-preservation prediction over every expression the evaluation phase
# will (re)evaluate, i.e., the new rexes. Best-effort: any error leaves the affected
# types unpredicted, keeping the pessimistic deletion path in force.
function predict_changes!(
        predictions::TypePredictions,
        mod_exs_infos_new::ModuleExprsInfos, mod_exs_infos_old::ModuleExprsInfos,
    )
    for (mod, exs_infos_new) in mod_exs_infos_new
        exs_infos_old = get(mod_exs_infos_old, mod, empty_exs_infos)
        for rex in keys(exs_infos_new)
            haskey(exs_infos_old, rex) && continue
            ex = rex.ex
            try
                predict_typebodies!(predictions, mod, ex)
            catch err
                isa(err, InterruptException) && rethrow(err)
                @debug "PredictFailed" _group="Action" time=time() deltainfo=(mod, ex, err)
            end
        end
    end
    return predictions
end

# Delete `m` and any outdated copies of it. On Julia 1.12+, a method that is overwritten
# is kept, and deleting its replacement makes it callable again. The copies arise when a
# definition is evaluated more than once, e.g., by `include` followed by `includet`, or by
# Requires.jl followed by `add_require`. A restored method that is not such a copy, like
# another package's method that `m` had overwritten, is left in place.
function delete_method_and_copies(m::Method)
    mt = isdefined(m, :external_mt) ? m.external_mt::MethodTable : nothing
    Base.delete_method(m)
    while true
        restored = resolve_signature_method(MethodInfoKey(mt, m.sig), Base.get_world_counter())
        restored === nothing && return nothing
        (m.sig <: restored.sig && restored.sig <: m.sig) || return nothing
        is_outdated_copy(restored, m) || return nothing
        @debug "DeleteRestoredMethod" _group="Action" time=time() deltainfo=(restored.sig, MethodSummary(restored))
        Base.delete_method(restored)
    end
end

# Whether `restored`, which became callable when `m` was deleted, is a copy that the source
# no longer accounts for. This holds for any method from a file with extracted signatures:
# if the file still defines it, that definition is in `CodeTracking.method_info` and is
# evaluated again (see `handle_method_deletion!`).
function is_outdated_copy(restored::Method, m::Method)
    Base.moduleroot(restored.module) === Base.moduleroot(m.module) || return false
    restored.file === m.file && return true
    file = fixpath(String(restored.file))
    isabspath(file) || return false    # e.g., defined at the REPL
    return any(allpkgdatas()) do pkgdata
        any(idx -> pkgdata.fileinfos[idx].extracted[], fileindices(pkgdata, relpath(file, pkgdata)))
    end
end

function handle_method_deletion!(siginfo::SigInfo, rex::RelocatableExpr,
                                 reeval_list::IdSet{Union{Method,Type}}, world::UInt)
    mt, sig = siginfo
    ret = Base._methods_by_ftype(sig, mt, -1, world)
    isempty(ret) && return nothing
    m = ret[end].method  # the last method returned is the least-specific that matches, and thus most likely to be type-equal
    methsig = m.sig
    if sig <: methsig && methsig <: sig
        locdefs = get(CodeTracking.method_info, MethodInfoKey(siginfo), nothing)
        # Several expressions can have defined `m`, e.g. those of a file `include`d into two
        # modules. A previous deletion may have already handled it; check whether it's still present before going further.
        if locdefs === nothing &&
                resolve_signature_method(MethodInfoKey(siginfo), Base.get_world_counter()) !== m
            return nothing
        end
        if isa(locdefs, Vector{Tuple{LineNumberNode,Expr}})
            if length(locdefs) > 1
                # Re-evaluate the surviving definition if the removed duplicate was live.
                line = firstline(rex)
                ld = map(pr->linediff(line, pr[1]), locdefs)
                idx = argmin(ld)
                if ld[idx] === typemax(eltype(ld))
                    # No `locdefs` entry shares a file with `rex`. This happens when the
                    # method's recorded location comes from a macro rather than the source
                    # file (e.g. `@views @timing function ... end`), so line matching can't
                    # identify the reference to drop. Drop the last one, matching `eval_rex`. (#668)
                    # Skip re-evaluation when the surviving entry cannot be identified.
                    idx = length(locdefs)
                else
                    push!(reeval_list, m)
                end
                deleteat!(locdefs, idx)
                return nothing
            else
                @assert length(locdefs) == 1
            end
        end
        @debug "DeleteMethod" _group="Action" time=time() deltainfo=(sig, MethodSummary(m))
        # Delete the corresponding methods
        let delexpr = :(delete_method_by_sig($mt, $sig))
            record_worker_replay!(Main, delexpr)
            for get_workers in workers_functions
                for p in @invokelatest get_workers()
                    apply_worker_action(p, Main, delexpr)  # guard against serialization errors if the type isn't defined on the worker
                end
            end
        end
        delete_method_and_copies(m)
        # Remove the entries from CodeTracking data
        delete!(CodeTracking.method_info, MethodInfoKey(siginfo))
        # Remove frame from JuliaInterpreter, if applicable. Otherwise debuggers
        # may erroneously work with outdated code (265-like problems)
        if haskey(JuliaInterpreter.framedict, m)
            delete!(JuliaInterpreter.framedict, m)
        end
        if isdefined(m, :generator)
            # defensively delete all generated functions
            empty!(JuliaInterpreter.genframedict)
        end
    else
        @debug "FailedSigDeletion" _group="Action" time=time() deltainfo=(siginfo,world)
    end
    nothing
end

function handle_type_deletion!(
        typeinfo::TypeInfo, reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt
    )
    mod, name = typeinfo.typname.module, typeinfo.typname.name
    # An earlier revision may have deleted or replaced the binding and then failed to
    # evaluate the file, which leaves the type in the file's record
    Base.invoke_in_world(world, isdefinedglobal, mod, name) || return reeval_list
    oldtype = Base.invoke_in_world(world, getglobal, mod, name)
    oldtype isa Type && is_canonical_binding(oldtype, mod, name) || return reeval_list
    with_logger(_debug_logger) do
        old_list = copy(reeval_list)
        alltypes = all_named_types(world) # snapshot the old type universe at the revision world
        record_invalidations_for_type_deletion!(oldtype, reeval_list, handled_types, alltypes)
        diff = setdiff(reeval_list, old_list)
        @debug "DeleteType" _group="Action" time=time() deltainfo=(oldtype,diff)
    end
    return reeval_list
end

function record_invalidations_for_type_deletion!(
        @nospecialize(oldtype::Type), reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type},
        alltypes::Base.IdSet{Type}
    )
    push!(handled_types, oldtype)

    olddatatype = Base.unwrap_unionall(oldtype)::DataType
    oldtypename = olddatatype.name
    # `oldtype` must be the canonical binding for its TypeName: a non-parametric
    # DataType or the full `T where ...` UnionAll, never a concrete or partial
    # instantiation. The subtype filter below relies on this — `t <: oldtype`
    # then selects exactly what `subtypes(oldtype)` would. (For `P{Int}`,
    # `subtypes` keeps `PC{Int}` via `typeintersect` while `PC <: P{Int}` is
    # `false`, so the two would otherwise diverge.)
    @assert oldtypename.wrapper === oldtype "expected the canonical binding of $(oldtypename), got $(oldtype)"

    # Find all methods restricted to `oldtype`
    meths = old_methods_with(oldtypename)
    meths !== nothing && union!(reeval_list, meths)

    # Find all types using `oldtype`
    related_types = old_types_with(oldtypename, alltypes)
    related_types !== nothing && union!(reeval_list, related_types)

    # For any modules that have not yet been parsed and had their signatures extracted,
    # we need to do this now, before the binding changes to the new type
    meths !== nothing && maybe_extract_sigs_for_meths(meths)
    related_types !== nothing && maybe_extract_sigs_for_types(related_types)

    # If `oldtype` is an abstract type, traverse its subtypes and invalidate them.
    # By the canonical invariant asserted above, filtering the `alltypes` sweep by
    # `t <: oldtype` matches `subtypes(oldtype)` without re-scanning module names
    # at each recursion level.
    oldsubtypes = Base.IdSet{Type}(t for t in alltypes if t !== oldtype && t <: oldtype)
    maybe_extract_sigs_for_types(oldsubtypes)
    for oldsubtype in oldsubtypes
        oldsubtype in handled_types && continue
        push!(reeval_list, oldsubtype)
        record_invalidations_for_type_deletion!(oldsubtype, reeval_list, handled_types, alltypes)
    end

    # `related_types` will also be recursively redefined, so we need to invalidate methods/types related to them as well
    related_types !== nothing && for related_type in related_types
        related_type in handled_types && continue
        record_invalidations_for_type_deletion!(related_type, reeval_list, handled_types, alltypes)
    end
end

function eval_rex(rex_new::RelocatableExpr, exs_infos_old::ExprsInfos, mod::Module; mode::Symbol=:eval)
    return with_logger(_debug_logger) do
        _, includes = nothing, nothing
        rex_old = getkey(exs_infos_old, rex_new, nothing)
        # extract the signatures and update the line info
        if rex_old === nothing
            ex = rex_new.ex
            # ex is not present in old
            @debug titlecase(String(mode)) _group="Action" time=time() deltainfo=(mod, ex, mode)
            # Revised signatures may depend on new namespace statements.
            exinfos, includes, thunk = eval_with_signatures(mod, ex; mode, eval_namespace=true)  # All signatures defined by `ex`
            if !isexpr(thunk, :thunk)
                thunk = ex
            end
            replay_on_workers(mod, thunk)
        else
            exinfos = exs_infos_old[rex_old]
            # Update location info
            ln, lno = firstline(unwrap(rex_new)), firstline(unwrap(rex_old))
            if exinfos !== nothing && !isempty(exinfos) && ln != lno
                ln, lno = ln::LineNumberNode, lno::LineNumberNode
                @debug "LineOffset" _group="Action" time=time() deltainfo=(exinfos, lno=>ln)
                for exinfo in exinfos
                    if exinfo isa SigInfo
                        locdefs = CodeTracking.method_info[MethodInfoKey(exinfo)]::AbstractVector
                        ld = let lno=lno
                            map(pr->linediff(lno, pr[1]), locdefs)
                        end
                        idx = argmin(ld)
                        if ld[idx] === typemax(eltype(ld))
                            # println("Missing linediff for $lno and $(first.(locdefs)) with ", rex.ex)
                            idx = length(locdefs)
                        end
                        _, methdef = locdefs[idx]
                        locdefs[idx] = (fixpath(ln), methdef)
                    end
                end
            end
        end
        return exinfos, includes
    end
end

# These are typically bypassed in favor of expression-by-expression evaluation to
# allow handling of new `include` statements.
function eval_new!(exs_infos_new::ExprsInfos, exs_infos_old::ExprsInfos, mod::Module; mode::Symbol=:eval)
    includes = Vector{Tuple{Module,Function,String}}()
    for rex in keys(exs_infos_new)
        exinfos, includes′ = eval_rex(rex, exs_infos_old, mod; mode)
        if exinfos !== nothing
            exs_infos_new[rex] = exinfos
        end
        if includes′ !== nothing
            append!(includes, includes′)
        end
    end
    return exs_infos_new, includes
end

# A module's `__revise_mode__` binding postdates Revise's frozen world, so with
# world-partitioned bindings (Julia 1.12+) it must be read in the latest world even
# though revision itself runs under `frozen` (issue #1116).
function revise_mode(mod::Module, default::Symbol)
    @invokelatest(isdefinedglobal(mod, :__revise_mode__)) || return default
    return (@invokelatest getglobal(mod, :__revise_mode__))::Symbol
end

# Avoid re-evaluating assignments accumulated in `Main`.
default_revise_mode(pkgdata::PkgData) = PkgId(pkgdata).name == "Main" ? :evalmeth : :eval

function eval_new!(mod_exs_infos_new::ModuleExprsInfos, mod_exs_infos_old::ModuleExprsInfos; mode::Symbol=:eval)
    includes = Vector{Tuple{Module,Function,String}}()
    for (mod, exs_infos_new) in mod_exs_infos_new
        # Allow packages to override the supplied mode
        mode = revise_mode(mod, mode)
        exs_infos_old = get(mod_exs_infos_old, mod, empty_exs_infos)
        _, _includes = eval_new!(exs_infos_new, exs_infos_old, mod; mode)
        append!(includes, _includes)
    end
    return mod_exs_infos_new, includes
end

# Eval and insert into CodeTracking data
function eval_with_signatures(mod::Module, ex::Expr; mode::Symbol=:eval, kwargs...)
    exinfo = ExInfo(ex)
    _, thk = methods_by_execution!(exinfo, mod, ex; mode, kwargs...)
    exinfos = Union{SigInfo,TypeInfo}[]
    append!(exinfos, exinfo.allsigs, exinfo.typeinfos)
    return exinfos, exinfo.includes, thk
end

# `includes`, when supplied, collects the `include` statements encountered, which the
# caller must register (they are not evaluated here).
function instantiate_sigs!(mod_exs_infos::ModuleExprsInfos; mode::Symbol=:sigs,
                           includes::Union{Nothing,Vector{Tuple{Module,Function,String}}}=nothing,
                           kwargs...)
    for (mod, exs_infos) in mod_exs_infos
        for rex in keys(exs_infos)
            is_doc_expr(rex.ex) && continue
            try
                exinfos, incs, _ = eval_with_signatures(mod, rex.ex; mode, kwargs...)
                exs_infos[rex] = exinfos
                includes === nothing || append!(includes, incs)
            catch err
                if (mode !== :sigs || get(kwargs, :always_rethrow, false) || rethrow_errors[] ||
                    err isa InterruptException || err isa SignatureExtractionError)
                    rethrow()
                end
                loc = if err isa ReviseEvalException && err.loc != "unknown location"
                    err.loc
                else
                    lnn = firstline(rex)
                    lnn === nothing || lnn.file === nothing || lnn.file === :none ?
                        "unknown location" : location_string((lnn.file, lnn.line))
                end
                throw(SignatureExtractionError(mod, loc, err))
            end
        end
    end
    return mod_exs_infos
end

# This is intended for testing purposes, but not general use. The key problem is
# that it doesn't properly handle methods that move from one file to another; there is the
# risk you could end up deleting the method altogether depending on the order in which you
# process these.
# See `revise` for the proper approach.
function eval_revised(mod_exs_infos_new::ModuleExprsInfos, mod_exs_infos_old::ModuleExprsInfos)
    reeval_list = IdSet{Union{Method,Type}}()
    handled_types = IdSet{Type}()
    world = Base.get_world_counter()
    delete_missing!(mod_exs_infos_old, mod_exs_infos_new, reeval_list, handled_types, world)
    eval_new!(mod_exs_infos_new, mod_exs_infos_old)  # note: drops `includes`
    instantiate_sigs!(mod_exs_infos_new)
end

"""
    Revise.init_watching(files)
    Revise.init_watching(pkgdata::PkgData, files)

For every filename in `files`, monitor the filesystem for updates. When the file is
updated, either [`Revise.revise_dir_queued`](@ref) or [`Revise.revise_file_queued`](@ref) will
be called.

Use the `pkgdata` version if the files are supplied using relative paths.
"""
function init_watching(pkgdata::PkgData, files=srcfiles(pkgdata))
    udirs = Set{String}()
    for file in files
        file = String(file)::String
        dir, basename = splitdir(file)
        dirfull = joinpath(basedir(pkgdata), dir)
        # Hold the lock across the whole body: we both query/insert `watched_files`
        # and mutate the `WatchList` it stores, which the watcher tasks read.
        @lock revise_lock begin
            already_watching_dir = haskey(watched_files, dirfull)
            already_watching_dir || (watched_files[dirfull] = WatchList())
            watchlist = watched_files[dirfull]
            id = PkgId(pkgdata)
            tracked, trackedbyid = basename in watchlist, istracked(watchlist, basename, id)
            if id != NOPACKAGE || !tracked
                push!(watchlist, basename=>pkgdata)
                # Record the current ctime as baseline so only future changes are detected.
                # If the file is being watched for another id, that id's watch may still have
                # to detect an earlier change.
                if !tracked || trackedbyid
                    watchlist.file_ctimes[basename] = ctime(joinpath(dirfull, basename))
                end
                # On filesystems that never deliver notifications (e.g. WSL drvfs,
                # issue #514) we must watch each file individually and poll it;
                # directory-polling cannot detect content changes within a file.
                if watching_files[] || nonnotifying_path(dirfull)
                    if !watching_files[]
                        @info """Revise: code under $dirfull is on a filesystem that does not deliver \
                                 file-change notifications (e.g. a WSL `/mnt/...` drive, issue #514). \
                                 Falling back to polling these files; revisions may take a few seconds \
                                 to register.""" maxlog=1
                    end
                    fwatcher = TaskThunk(revise_file_queued, (pkgdata, file))
                    # Report watcher failures.
                    errormonitor(schedule(Task(fwatcher)))
                else
                    already_watching_dir || push!(udirs, dirfull)
                end
            end
        end
    end
    for dirfull in udirs
        if !watching_files[]
            # Register the buffered directory monitor now, before the watcher task
            # runs, so events are queued from the moment we start tracking and the
            # startup gap is closed. Skipped on polling/non-notifying filesystems,
            # which never deliver notifications.
            polling_files[] || nonnotifying_path(dirfull) || watch_folder(dirfull, 0)
            dwatcher = TaskThunk(revise_dir_queued, (dirfull,))
            # Report watcher failures.
            errormonitor(schedule(Task(dwatcher)))
        end
    end
    return nothing
end
init_watching(files) = init_watching((@lock revise_lock pkgdatas[NOPACKAGE]), files)

# Maximum time (in seconds) a watched path may be absent before Revise concludes
# it was genuinely removed. A shorter absence is treated as transient: a
# `Pkg.build`, a git checkout, an environment switch, or an editor's
# atomic-rename save can briefly remove and recreate a directory or file, and in
# those cases the watch should resume silently rather than stop and warn (#523).
const watch_reappear_grace = Ref(5.0)

# Block while a watched path is missing. `exists(path)` reports whether it is
# currently present; `stillwatched()` whether it is still registered in
# `watched_files`. Returns:
#   :reappeared — came back within the grace period (resume watching)
#   :removed    — no longer registered, e.g. the package moved or the file was
#                 untracked by a `revise` (stop quietly)
#   :gone       — stayed missing past the grace period (stop and warn)
function await_watched_path(exists, stillwatched, path::AbstractString)
    waited = 0.0
    while !exists(path)
        stillwatched() || return :removed
        waited ≥ watch_reappear_grace[] && return :gone
        sleep(0.1)
        waited += 0.1
    end
    return :reappeared
end

# Watches that were relinquished, mapping each absent path to its tracked files.
# Entries are protected by `revise_lock`.
const lost_watches = Dict{String,Vector{Pair{String,PkgId}}}()

# Relinquish the watch of a directory and record its tracked files for `rearm_watching`.
function relinquish_watch(dirname::AbstractString)
    @lock revise_lock begin
        wl = get(watched_files, dirname, nothing)
        wl === nothing && return nothing
        entries = get!(Vector{Pair{String,PkgId}}, lost_watches, dirname)
        for (basename, ids) in wl.trackedfiles, id in ids
            push!(entries, joinpath(dirname, basename) => id)
        end
        delete!(watched_files, dirname)
    end
    return nothing
end

# Relinquish the watch of a single file. Each id that tracks the file has its own watch.
function relinquish_watch(file::AbstractString, id::PkgId)
    dirname, basename = splitdir(file)
    @lock revise_lock begin
        wl = get(watched_files, dirname, nothing)
        (wl === nothing || !istracked(wl, basename, id)) && return nothing
        push!(get!(Vector{Pair{String,PkgId}}, lost_watches, file), file => id)
        untrack!(wl, basename, id)
    end
    return nothing
end

# Resume watches whose paths have reappeared and queue their files for revision.
function rearm_watching()
    lost = @lock revise_lock begin
        isempty(lost_watches) && return nothing
        collect(lost_watches)
    end
    for (path, entries) in lost
        ispath(path) || continue
        @lock revise_lock delete!(lost_watches, path)
        requeue = Tuple{PkgData,String}[]
        for (fullfile, id) in entries
            pkgdata = getpkgdata(id)
            pkgdata === nothing && continue
            file = relpath(fullfile, pkgdata)
            iswatched(pkgdata, file) && continue
            if id != NOPACKAGE && !hasfile(pkgdata, file)
                # Do not resume watching a file that was untracked meanwhile.
                continue
            end
            init_watching(pkgdata, (file,))
            id == NOPACKAGE || push!(requeue, (pkgdata, file))
        end
        if !isempty(requeue)
            @lock revise_lock union!(revision_queue, requeue)
            notify(revision_event)
        end
    end
    return nothing
end

"""
    revise_dir_queued(dirname::AbstractString)

Wait for one or more of the files registered in `Revise.watched_files[dirname]` to be
modified, and then queue the corresponding files on [`Revise.revision_queue`](@ref).
This is generally called via a [`Revise.TaskThunk`](@ref).
"""
@noinline function revise_dir_queued(dirname::AbstractString)
    @assert isabspath(dirname)
    dirwatched() = @lock revise_lock haskey(watched_files, dirname)
    try
        stillwatching = true
        while stillwatching
            if !isdir(dirname)
                status = await_watched_path(isdir, dirwatched, dirname)
                if status !== :reappeared
                    if status === :gone
                        with_logger(SimpleLogger(stderr)) do
                            @warn "$dirname is not an existing directory, Revise is not watching (watching resumes if it reappears)"
                        end
                        relinquish_watch(dirname)
                    end
                    break
                end
                # Reappeared: the directory was removed and recreated, so the existing
                # monitor may be watching a stale inode. Drop it; the next
                # `wait_changed_dir` re-registers a fresh one.
                unwatch_folder(dirname)
            end

            latestfiles, stillwatching = watch_files_via_dir(dirname)  # will block here until file(s) change
            for (file, ids) in latestfiles
                key = joinpath(dirname, file)
                @lock revise_lock begin
                    if key in keys(user_callbacks_by_file)
                        union!(user_callbacks_queue, user_callbacks_by_file[key])
                        notify(revision_event)
                    end
                    for id in ids
                        id == NOPACKAGE && continue
                        pkgdata = pkgdatas[id]
                        if hasfile(pkgdata, key)  # issue #228
                            push!(revision_queue, (pkgdata, relpath(key, pkgdata)))
                            notify(revision_event)
                        end
                    end
                end
            end
        end
    catch
        # Release the stale registration so the watch can be rearmed.
        relinquish_watch(dirname)
        rethrow()
    finally
        unwatch_folder(dirname)  # stop the OS watch now that we no longer watch this dir
    end
    return
end

# See #66.
"""
    revise_file_queued(pkgdata::PkgData, filename)

Wait for modifications to `filename`, and then queue the corresponding files on [`Revise.revision_queue`](@ref).
This is generally called via a [`Revise.TaskThunk`](@ref).

This is used only on platforms (like BSD) which cannot use [`Revise.revise_dir_queued`](@ref).
"""
function revise_file_queued(pkgdata::PkgData, filename)
    # `file` is captured by closures below, so it must be assigned exactly once
    # (a second assignment would force it into a `Core.Box`).
    file = isabspath(filename) ? filename : joinpath(basedir(pkgdata), filename)

    dirfull, filebase = splitdir(file)
    fileexists(f) = file_exists(f) || isdir(f)
    # `init_watching` saved the file's ctime before scheduling this task.
    # The file may have changed before this task starts. `poll_file` would
    # then use the changed file as its starting point and wait for another
    # change, so on the polling path start from the saved value instead.
    # (The notification path has no such gap: `init_watching` registers a
    # buffered `watch_folder` that queues changes from that moment on.)
    stored_ctime() = @lock revise_lock begin
        wl = get(watched_files, dirfull, nothing)
        wl === nothing ? nothing : get(wl.file_ctimes, filebase, nothing)
    end
    record_ctime!() = @lock revise_lock begin
        wl = get(watched_files, dirfull, nothing)
        if wl !== nothing && filebase in wl
            wl.file_ctimes[filebase] = ctime(file)
        end
    end
    # A `revise` that finds the file's `include` removed untracks it; the watch
    # then ends without the "not an existing file" warning.
    filewatched() = @lock revise_lock begin
        wl = get(watched_files, dirfull, nothing)
        wl !== nothing && istracked(wl, filebase, PkgId(pkgdata))
    end
    try
        stillwatching = true
        while stillwatching
            if !fileexists(file)
                status = await_watched_path(fileexists, filewatched, file)
                if status !== :reappeared
                    if status === :gone
                        with_logger(SimpleLogger(stderr)) do
                            @warn "$file is not an existing file, Revise is not watching (watching resumes if it reappears)"
                        end
                        relinquish_watch(file, PkgId(pkgdata))
                    end
                    notify(revision_event)
                    break
                end
            end
            prev = stored_ctime()
            try
                if (polling_files[] || nonnotifying_path(file)) &&
                        prev !== nothing && prev != 0.0
                    poll_from_saved_state(file, prev)
                else
                    wait_changed(file)  # will block here until the file changes
                end
            catch e
                absorb_interrupt(e) || throw(e)
                continue   # the file did not change
            end
            # Save the ctime observed after this change so it is not queued again.
            record_ctime!()

            @lock revise_lock begin
                if file in keys(user_callbacks_by_file)
                    union!(user_callbacks_queue, user_callbacks_by_file[file])
                    notify(revision_event)
                end
                # Check to see if we're still watching this file
                stillwatching = haskey(watched_files, dirfull)
                if PkgId(pkgdata) != NOPACKAGE
                    relfile = relpath(file, pkgdata)
                    if hasfile(pkgdata, relfile)
                        push!(revision_queue, (pkgdata, relfile))
                    else
                        # The file was dropped from `pkgdata` (its `include` was removed),
                        # so there is nothing left to revise: stop watching it.
                        stillwatching = false
                    end
                end
            end
        end
    catch
        # Release the stale registration so the watch can be rearmed.
        relinquish_watch(file, PkgId(pkgdata))
        rethrow()
    end
    return
end

# Parse the file's current contents and look up the exprs Revise has on record for
# it. Returns `(mod_exs_infos_new, mod_exs_infos_old, fileok)`. Safe to call from a
# pre-deletion pass: any mutation of `pkgdata` is limited to lazily filling caches.
function parse_for_revision(pkgdata::PkgData, file::AbstractString, idx::Int)
    fi = fileinfo(pkgdata, idx)
    maybe_parse_from_cache!(pkgdata, file, fi)
    maybe_extract_sigs!(fi)
    mod_exs_infos_old = fi.mod_exs_infos
    filep = pkgdata.info.files[idx]
    if isa(filep, AbstractString)
        if file ≠ "."
            filep = normpath(basedir(pkgdata), file)
        else
            filep = normpath(basedir(pkgdata))
        end
    end
    topmod = first(keys(mod_exs_infos_old))
    fileok = file_exists(String(filep)::String)
    pr = fileok ? parse_and_maybe_eval_source(filep, topmod; mapexpr=fi.mapexpr) : ParseResult(ModuleExprsInfos(topmod), true)
    return pr, mod_exs_infos_old, fileok
end

# Apply deletions for `(pkgdata, file)` from the results of `parse_for_revision`.
# Mutates `reeval_list`, `handled_types`, and `predictions.skipped`. A file that no
# longer exists has all its methods deleted but stays registered in `pkgdata` and
# the watch lists: if it is recreated later, the watcher queues it again and the
# next `revise` re-evaluates the new content. (The caller replaces the stored
# `FileInfo` with the parse result, which for a missing file is empty.)
function delete_for_revision(
        pkgdata::PkgData, file::AbstractString, idx::Int,
        @nospecialize(mod_exs_infos_new), mod_exs_infos_old::ModuleExprsInfos, fileok::Bool,
        reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt,
        predictions::TypePredictions; retractions::Union{Nothing,Vector{Retraction}}=nothing,
    )
    if mod_exs_infos_new !== nothing
        delete_missing!(mod_exs_infos_old, mod_exs_infos_new::ModuleExprsInfos, reeval_list, handled_types, world, predictions)
        retract_or_defer!(retractions, pkgdata, file, idx, mod_exs_infos_old, mod_exs_infos_new::ModuleExprsInfos, world)
    end
    if !fileok && any(!isempty, values(mod_exs_infos_old))
        filep = pkgdata.info.files[idx]
        if isa(filep, AbstractString)
            if file ≠ "."
                filep = normpath(basedir(pkgdata), file)
            else
                filep = normpath(basedir(pkgdata))
            end
        end
        @warn("$filep no longer exists, deleted all methods")
    end
    return nothing
end

# The current source of `pkgdata`'s file at index `idx`: the pending parse when the
# file is part of the revision under way, otherwise the stored expressions (reading
# the precompile-cache snapshot if that has not been parsed yet).
function source_view(pkgdata::PkgData, file::AbstractString, idx::Int,
                     current::Dict{Tuple{String,Int},ModuleExprsInfos})
    mod_exs_infos = get(current, (String(file)::String, idx), nothing)
    mod_exs_infos === nothing || return mod_exs_infos
    fi = fileinfo(pkgdata, idx)
    if file != "." && !is_requires_file(file)
        maybe_parse_from_cache!(pkgdata, file, fi)
    end
    return fi.mod_exs_infos
end

# Inclusions removed by the revision, as `(pkgdata, file, idx, unwatch)` tuples.
# For files in `parsed`, use the pending parse rather than the stored `FileInfo`.
#
# Inclusions are identified by `(path, module)` (see `include_targets`), so a file
# included into several modules loses only the inclusions the source dropped.
# Removal is transitive: files included only by a removed inclusion are also
# removed.
function orphaned_includes(pkgdata::PkgData, parsed)
    orphans = Tuple{PkgData,String,Int,Bool}[]
    current = Dict{Tuple{String,Int},ModuleExprsInfos}()
    candidates = Set{Tuple{String,Module}}()
    for (pd, file, idx, mod_exs_infos_new, mod_exs_infos_old, fileok) in parsed
        pd === pkgdata || continue
        # A file that is missing from disk keeps its registration pending its return
        # (see `delete_for_revision`), and its empty parse names no inclusions: the
        # files it includes stay tracked.
        fileok || continue
        isa(mod_exs_infos_new, ModuleExprsInfos) || continue
        current[(file, idx)] = mod_exs_infos_new
        union!(candidates, setdiff(include_targets(pkgdata, file, mod_exs_infos_old),
                                   include_targets(pkgdata, file, mod_exs_infos_new)))
    end
    isempty(candidates) && return orphans
    gone = Set{Tuple{String,Module}}()
    while !isempty(candidates)
        live = Set{Tuple{String,Module}}()
        for (i, file) in enumerate(srcfiles(pkgdata))
            (file, includemodule(pkgdata, i)) ∈ gone && continue
            union!(live, include_targets(pkgdata, file, source_view(pkgdata, file, i, current)))
        end
        newly = Tuple{String,Module,Int}[]
        for target in candidates
            (target ∈ gone || target ∈ live) && continue
            path, mod = target
            for idx in fileindices(pkgdata, path)
                includemodule(pkgdata, idx) === mod && push!(newly, (path, mod, idx))
            end
        end
        isempty(newly) && break
        candidates = Set{Tuple{String,Module}}()
        for (path, mod, idx) in newly
            push!(gone, (path, mod))
            union!(candidates, include_targets(pkgdata, path, source_view(pkgdata, path, idx, current)))
            push!(orphans, (pkgdata, path, idx, false))
        end
    end
    # Stop watching a path only after every inclusion of it has been removed.
    norphaned = Dict{String,Int}()
    for (_, path, _, _) in orphans
        norphaned[path] = get(norphaned, path, 0) + 1
    end
    for (i, (pd, path, idx, _)) in enumerate(orphans)
        orphans[i] = (pd, path, idx, norphaned[path] == length(fileindices(pkgdata, path)))
    end
    return orphans
end

# Return the removed inclusions for every package represented in `parsed`. Detection
# is static and therefore conservative (see `include_targets`); if scanning a
# package fails, keep all its files and log the error (or rethrow it under `throw`).
function orphaned_includes(parsed; throw::Bool=false)
    orphans = Tuple{PkgData,String,Int,Bool}[]
    seen = PkgData[]
    for (pkgdata, _, _, _, _, _) in parsed
        any(pd -> pd === pkgdata, seen) && continue
        push!(seen, pkgdata)
        try
            append!(orphans, orphaned_includes(pkgdata, parsed))
        catch err
            handle_caught(err, catch_backtrace(), "OrphanScanFailed"; throw = throw || isa(err, InterruptException))
            @error "scan for removed `include`s failed for $(PkgId(pkgdata)); keeping its files tracked" exception=(err, catch_backtrace())
        end
    end
    return orphans
end

# Delete definitions contributed by one inclusion and clear its stored expressions.
# Stop watching the path only when `unwatch` indicates this was its last inclusion.
function delete_orphaned_include!(
        pkgdata::PkgData, file::AbstractString, idx::Int, unwatch::Bool,
        reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt,
        predictions::TypePredictions; retractions::Union{Nothing,Vector{Retraction}}=nothing,
    )
    fi = fileinfo(pkgdata, idx)
    maybe_parse_from_cache!(pkgdata, file, fi)
    maybe_extract_sigs!(fi)
    mod_exs_infos_old = fi.mod_exs_infos
    mod_exs_infos_new = ModuleExprsInfos(first(keys(mod_exs_infos_old)))
    delete_missing!(mod_exs_infos_old, mod_exs_infos_new, reeval_list, handled_types, world, predictions)
    retract_or_defer!(retractions, pkgdata, file, idx, mod_exs_infos_old, mod_exs_infos_new, world)
    pkgdata.fileinfos[idx] = FileInfo(mod_exs_infos_new, fi)
    unwatch && unwatch_file!(pkgdata, file)
    @warn "$(joinpath(basedir(pkgdata), file)) is no longer `include`d into $(first(keys(mod_exs_infos_old))), deleted its methods"
    return nothing
end

# Remove inclusions from their `PkgData`. Descending indices keep remaining ones valid.
function deregister_orphaned_includes!(orphans)
    seen = PkgData[]
    for (pkgdata, _, _, _) in orphans
        any(pd -> pd === pkgdata, seen) && continue
        push!(seen, pkgdata)
        indices = sort!(Int[idx for (pd, _, idx, _) in orphans if pd === pkgdata]; rev=true)
        for idx in indices
            deleteat!(srcfiles(pkgdata), idx)
            deleteat!(pkgdata.fileinfos, idx)
        end
    end
    return nothing
end

# Because we delete first, we have to make sure we've parsed the file
function handle_deletions(
        pkgdata::PkgData, file::AbstractString, idx::Int,
        reeval_list::IdSet{Union{Method,Type}}, handled_types::IdSet{Type}, world::UInt,
        predictions::TypePredictions = TypePredictions(),
    )
    pr, mod_exs_infos_old, fileok = parse_for_revision(pkgdata, file, idx)
    mod_exs_infos_new = (pr.success && !pr.donotparse) ? pr.modexinfos : nothing
    delete_for_revision(pkgdata, file, idx, mod_exs_infos_new, mod_exs_infos_old, fileok,
                        reeval_list, handled_types, world, predictions)
    return mod_exs_infos_new, mod_exs_infos_old
end

struct ReevalInfo
    reeval::Union{Method,Type}
    mod::Module
    exs_infos::ExprsInfos
    rex::RelocatableExpr
    pkgdata::PkgData
    file::String
    ReevalInfo(
        @nospecialize(reeval::Union{Method,Type}), mod::Module, exs_infos::ExprsInfos, rex::RelocatableExpr,
        pkgdata::PkgData, file::String
    ) = new(reeval, mod, exs_infos, rex, pkgdata, file)
end

# Names of the types in `reeval_list`, all of which are bound at the revision's `world`.
function reeval_typenames(reeval_list::IdSet{Union{Method,Type}})
    typenames = Set{Tuple{Module,Symbol}}()
    for reeval in reeval_list
        reeval isa Type || continue
        dt = Base.unwrap_unionall(reeval)
        dt isa DataType && push!(typenames, (dt.name.module, dt.name.name))
    end
    return typenames
end

# The type in `reeval_list` that `typeinfo` defines, or `nothing`. `typenames` is
# `reeval_typenames(reeval_list)`: a `TypeInfo` outside this set cannot match, and skipping
# it avoids reading, at `world`, a binding created later in this revision (a
# backdated-const access).
function reeval_type(typeinfo::TypeInfo, typenames::Set{Tuple{Module,Symbol}},
                     reeval_list::IdSet{Union{Method,Type}}, world::UInt)
    tn = typeinfo.typname
    (tn.module, tn.name) in typenames || return nothing
    Base.invoke_in_world(world, isdefinedglobal, tn.module, tn.name) || return nothing
    typ = Base.invoke_in_world(world, getglobal, tn.module, tn.name)
    return typ isa Type && typ in reeval_list ? typ : nothing
end

# The methods defined after `world` whose signatures name a type in `handled_types`. Such a
# method was evaluated in this revision before the type it uses was replaced.
function outdated_new_methods(handled_types::IdSet{Type}, world::UInt)
    outdated = IdSet{Method}()
    isempty(handled_types) && return outdated
    typenames = [(Base.unwrap_unionall(T)::DataType).name for T in handled_types]
    methodtable = @static isdefinedglobal(Core, :methodtable) ? Core.methodtable : Core.GlobalMethods
    Base.visit(methodtable) do method
        method.primary_world > world || return
        any(tn -> is_with_oldtypename(method.sig, tn), typenames) && push!(outdated, method)
    end
    return outdated
end

# Record that the type definition `rex` failed to evaluate and that the session still has
# the type from its last successful evaluation. Store the information about that type under
# a key that no source expression matches. The next revision of the file then evaluates
# `rex` as a new expression, and deletes the old type, which finds the methods and types
# that depend on it.
function mark_unevaluated!(exs_infos::ExprsInfos, rex::RelocatableExpr)
    haskey(exs_infos, rex) || return exs_infos
    exinfos = pop!(exs_infos, rex)
    exs_infos[RelocatableExpr(Expr(:block, rex.ex))] = exinfos
    return exs_infos
end

function redefine_bindings!(revision_errors::Vector{Tuple{PkgData,String}}, reeval_list::IdSet{Union{Method,Type}},
                            handled_types::IdSet{Type}, world::UInt, worker_ps::AbstractVector)
    reeval_infos = ReevalInfo[]
    typenames = reeval_typenames(reeval_list)
    # Which methods to look for, and the world in which each group exists
    lookups = Tuple{UInt,IdSet}[(world, reeval_list)]
    outdated = outdated_new_methods(handled_types, world)
    isempty(outdated) || push!(lookups, (Base.get_world_counter(), outdated))

    # N.B. This traverse could become expensive when Revise tracked code becomes large
    # We could optimize this part by preparing a `CodeTracking.ex_info` cache that incorporates
    # type information as well as index information to `pkgdatas` into the `CodeTracking.method_info` cache,
    # and updating `CodeTracking.ex_info` in sync with `pkgdatas` updates,
    # then performing lookups to `CodeTracking.ex_info` instead
    for (_, pkgdata) in pkgdatas
        for (file, fileinfo) in zip(srcfiles(pkgdata), pkgdata.fileinfos)
            for (mod, exs_infos) in fileinfo.mod_exs_infos
                for (rex, exinfos) in exs_infos
                    exinfos === nothing && continue
                    for exinfo in exinfos
                        if exinfo isa SigInfo
                            mt, sig = exinfo
                            for (lookup_world, candidates) in lookups
                                ret = Base._methods_by_ftype(sig, mt, -1, lookup_world)
                                for match in ret
                                    # `ret` also holds the more specific methods that intersect `sig`; only the
                                    # method `rex` defines has a signature type-equal to `sig`.
                                    method = match.method
                                    if method in candidates && sig <: method.sig && method.sig <: sig
                                        push!(reeval_infos, ReevalInfo(method, mod, exs_infos, rex, pkgdata, file))
                                        break
                                    end
                                end
                            end
                        else
                            typ = reeval_type(exinfo::TypeInfo, typenames, reeval_list, world)
                            typ === nothing || push!(reeval_infos, ReevalInfo(typ, mod, exs_infos, rex, pkgdata, file))
                        end
                    end
                end
            end
        end
    end
    failures = Tuple{Any,Any}[]   # `(err, bt)`; the first is thrown at the end under `rethrow_errors[]`
    for (; reeval, mod, exs_infos, rex, pkgdata, file) in reeval_infos
        reeval isa Type || continue
        with_logger(_debug_logger) do
            @debug "ReevalType" _group="Action" time=time() deltainfo=(reeval,mod,rex)
            try
                newexinfos, _, thunk = eval_with_signatures(mod, rex.ex; mode=:eval)
                exs_infos[rex] = newexinfos
                replay_on_workers(mod, isexpr(thunk, :thunk) ? thunk : rex.ex)
            catch err
                # Re-evaluation failed, likely due to type incompatibility
                mark_unevaluated!(exs_infos, rex)
                bt = catch_backtrace()
                log_caught(err, bt, "ReevalTypeFailed"; deltainfo=(reeval,mod,rex))
                push!(revision_errors, (pkgdata, file))
                queue_errors[(pkgdata, file)] = (err, bt)
                push!(failures, (err, bt))
            end
        end
    end
    # Delete every method before evaluating anything: one expression can own several
    # methods (keyword methods, optional-argument methods, constructors), and
    # evaluating it once per method would leave shadowed duplicate definitions behind.
    # Those duplicates keep the pre-revision types in their signatures and become
    # dispatchable again as soon as a later revision deletes the copy shadowing them.
    for (; reeval) in reeval_infos
        reeval isa Method || continue
        with_logger(_debug_logger) do
            @debug "ReevalDeleteMethod" _group="Action" time=time() deltainfo=(reeval.sig, MethodSummary(reeval))
            # ensure that "old data" doesn't get run with "old methods"
            try
                delete_method_on_workers(reeval, worker_ps)
                delete_method_and_copies(reeval)
            catch err
                handle_caught(err, catch_backtrace(), "ReevalDeleteMethodFailed"; deltainfo=(reeval.sig, MethodSummary(reeval)))
            end
        end
    end
    evaluated_rexes = Set{Tuple{Module,RelocatableExpr}}()
    for (; reeval, mod, exs_infos, rex, pkgdata, file) in reeval_infos
        reeval isa Method || continue
        (mod, rex) in evaluated_rexes && continue
        push!(evaluated_rexes, (mod, rex))
        with_logger(_debug_logger) do
            @debug "ReevalMethod" _group="Action" time=time() deltainfo=(reeval, reeval.module, rex)
            try
                newexinfos, _, thunk = eval_with_signatures(mod, rex.ex; mode=:eval)
                exs_infos[rex] = newexinfos
                replay_on_workers(mod, isexpr(thunk, :thunk) ? thunk : rex.ex)
            catch err
                # Re-evaluation failed, likely due to type incompatibility
                # Clear exs_infos cache for this `rex` so that we will retry evaluation when methods become compatible
                delete!(exs_infos, rex)
                bt = catch_backtrace()
                log_caught(err, bt, "ReevalMethodFailed"; deltainfo=(reeval,mod,rex))
                push!(revision_errors, (pkgdata, file))
                queue_errors[(pkgdata, file)] = (err, bt)
                push!(failures, (err, bt))
            end
        end
    end
    isempty(failures) || throw_deferred(first(failures)...)
    return revision_errors
end

# Extract the singleton function instance from a method signature `Tuple{typeof(f), ...}`.
# Returns `nothing` for constructors (`Type{T}`) or callable objects with no singleton instance.
function sig_function(@nospecialize(sig))
    ft = Base.unwrap_unionall(sig)
    ft isa DataType && !isempty(ft.parameters) || return nothing
    F = Base.unwrap_unionall(ft.parameters[1])
    (F isa DataType && isdefined(F, :instance)) || return nothing
    return F.instance
end

# Collect the set of method signatures defined by the `SigInfo`s in `exs_infos`, ignoring their
# method tables. The elements are not bare signatures because Julia would compile
# `push!(::Set{Any}, sig)` anew for every signature.
function sigset(exs_infos::ExprsInfos)
    sigs = Set{MethodInfoKey}()
    for (_, exinfos) in exs_infos
        exinfos === nothing && continue
        for exinfo in exinfos
            exinfo isa SigInfo || continue
            push!(sigs, MethodInfoKey(nothing, exinfo.sig))
        end
    end
    return sigs
end

# Issue #239. An accidental definition such as
#     foo() = iterate(x)        # intends to call Base.iterate
#     iterate(x::Foo) = ...     # OOPS: defines a *new* `MyMod.iterate`, shadowing Base.iterate
# creates a module-local `iterate` that shadows the imported one, and `foo`
# binds to it. When the user corrects it to `Base.iterate(x::Foo) = ...`, Revise
# deletes the wrong method, but the now-methodless `MyMod.iterate` binding
# lingers; unqualified references keep resolving to it, so the package stays
# broken until the session is restarted.
#
# This shadowing can only happen for a name that was implicitly in scope; an
# explicit import errors when code like the above is encountered. Thus if an
# edit (a) *empties* a module-owned function binding and (b) adds a method to a
# *different* function of the same name that is implicitly in scope, we take a
# stab at guessing user-intent and make the change. Because this involves
# inference on Revise's part, we log this with an `@info`.
#
# The same repair applies if the edit (b') leaves no definition of the function in
# the package, e.g. when a helper is deleted in favor of one that another module
# exports.
#
# Requires binding partitions (Julia 1.12+): earlier, function bindings are
# `const` and cannot be reassigned, and `delete_binding` does not exist.
# This 1.12+ feature is not hidden behind a check on `__bpart__`, as that
# focuses on type-redefinition.
function realias_orphaned_bindings!(pkgdata::PkgData, mod_exs_infos_new::ModuleExprsInfos,
                                    mod_exs_infos_old::ModuleExprsInfos)
    Base.VERSION >= v"1.12.0-DEV.2047" || return nothing
    repaired = Tuple{Module,Symbol,Module}[]
    with_logger(_debug_logger) do
        for (mod, exs_infos_old) in mod_exs_infos_old
            oldsigs = sigset(exs_infos_old)
            newsigs = sigset(get(mod_exs_infos_new, mod, empty_exs_infos))
            # (b) functions that gained a method this revision, indexed by name
            added = Dict{Symbol,Any}()
            for key in newsigs
                key in oldsigs && continue
                f = sig_function(key.sig)
                f === nothing && continue
                added[nameof(f)] = f
            end
            # (a) functions that lost a method this revision and are now empty + module-owned
            for key in oldsigs
                key in newsigs && continue
                fdel = sig_function(key.sig)
                fdel === nothing && continue
                isempty(methods(fdel)) || continue       # still has methods => not orphaned
                parentmodule(fdel) === mod || continue    # only repair bindings this module owns
                n = nameof(fdel)
                fadd = get(added, n, nothing)
                fadd === fdel && continue
                if fadd === nothing
                    is_function_name(pkgdata, mod, n) && continue
                    src = implicit_export_source(mod, n)
                    src === nothing && continue
                    fadd = @invokelatest getglobal(src, n)
                    fadd isa Function || continue
                end
                # Only repair when `fadd` was implicitly in scope (an export of a module `mod`
                # bare-`using`s, including Base/Core): that is the sole situation that can
                # produce this shadow, so re-importing reproduces the original implicit scope.
                src = implicit_import_source(mod, n, fadd)
                src === nothing && continue
                # `delete_binding` clears the orphan; `using src: n` re-establishes the import.
                # A bare `delete_binding` is not enough: implicit-import fallthrough after
                # deletion is not yet implemented, so `n` would resolve to `UndefVarError`.
                # TODO: replicate to distributed workers (cf. `delete_method_by_sig`).
                # See https://github.com/timholy/Revise.jl/pull/1056#discussion_r3338811301
                try
                    Base.delete_binding(mod, n)
                    import_binding!(mod, n, src)
                    @debug "RealiasOrphan" _group="Action" time=time() deltainfo=(mod, n, src)
                    push!(repaired, (mod, n, src))
                catch err
                    handle_caught(err, catch_backtrace(), "RealiasOrphanFailed"; deltainfo=(mod, n))
                end
            end
        end
    end
    # Surface the repair to the user. Unlike method deletion/redefinition (logged only at
    # `@debug`), this is a binding mutation Revise infers — it does not correspond 1:1 to a
    # source edit the user made — so it is worth an `@info`.
    for (mod, n, src) in repaired
        @info "Revise re-imported `$n` into `$mod` from `$src`, repairing an orphaned binding (issue #239)"
    end
    return nothing
end

# Whether the source of `pkgdata` declares the function `name` of `mod`, possibly without
# methods (`function name end`), or adds methods to it.
function is_function_name(pkgdata::PkgData, mod::Module, name::Symbol)
    names = Set{Symbol}()
    for fi in pkgdata.fileinfos
        for rex in keys(get(fi.mod_exs_infos, mod, empty_exs_infos))
            add_function_names!(names, rex.ex)
        end
    end
    return name in names
end

# If `n` is implicitly in scope in `mod` — an export of a module `mod` brings in via a bare
# `using` (including the implicit `Base`/`Core`) — and that export is the function `f`, return
# the module supplying it; otherwise `nothing`. This is precisely the condition under which an
# unqualified `n(x::T) = ...` definition shadows `f` with a new module-local binding (#239).
function implicit_import_source(mod::Module, n::Symbol, @nospecialize(f))
    for used in ccall(:jl_module_usings, Any, (Any,), mod)::Vector{Any}
        used isa Module || continue
        @invokelatest(Base.isexported(used, n)) || continue
        @invokelatest(isdefined(used, n)) || continue
        @invokelatest(getglobal(used, n)) === f && return used
    end
    return nothing
end

"""
    Revise.revise_file_now(pkgdata::PkgData, file)

Process revisions to `file`. This parses `file` and computes an expression-level diff
between the current state of the file and its most recently evaluated state.
It then deletes any removed methods and re-evaluates any changed expressions.
Note that generally it is better to use [`revise`](@ref) as it properly handles methods
that move from one file to another.

`id` must be a key in [`Revise.pkgdatas`](@ref), and `file` a key in
`Revise.pkgdatas[id].fileinfos`. A file `include`d into several modules has one
`FileInfo` per inclusion (issue #730); all are revised unless the index `idx` of one
of them is given.
"""
function revise_file_now(pkgdata::PkgData, file)
    # @assert !isabspath(file)
    indices = fileindices(pkgdata, file)
    if isempty(indices)
        println("Revise is currently tracking the following files in $(PkgId(pkgdata)): ", srcfiles(pkgdata))
        error(file, " is not currently being tracked.")
    end
    for i in indices
        revise_file_now(pkgdata, file, i)
    end
    nothing
end

function revise_file_now(pkgdata::PkgData, file, idx::Int)
    reeval_list = IdSet{Union{Method,Type}}()
    handled_types = IdSet{Type}()
    world = Base.get_world_counter()
    mod_exs_infos_new, mod_exs_infos_old = handle_deletions(pkgdata, file, idx, reeval_list, handled_types, world)
    if mod_exs_infos_new != nothing
        _, includes = eval_new!(mod_exs_infos_new, mod_exs_infos_old)
        fi = fileinfo(pkgdata, idx)
        pkgdata.fileinfos[idx] = FileInfo(mod_exs_infos_new, fi)
        realias_orphaned_bindings!(pkgdata, mod_exs_infos_new, mod_exs_infos_old)   # issue #239
        maybe_add_includes_to_pkgdata!(pkgdata, file, includes; eval_now=true)
    end
    nothing
end

"""
    Revise.errors()

Report the errors represented in [`Revise.queue_errors`](@ref).
Errors are automatically reported the first time they are encountered, but this function
can be used to report errors again.
"""
errors(revision_errors=keys(queue_errors)) = frozen(_errors, revision_errors)

function _errors(revision_errors)
    printed = Set{eltype(revision_errors)}()
    for item in revision_errors
        item in printed && continue
        push!(printed, item)
        pkgdata, file = item
        (err, bt) = queue_errors[(pkgdata, file)]
        fullpath = joinpath(basedir(pkgdata), file)
        if (err isa ReviseEvalException || err isa StaleCacheError ||
            (err isa SignatureExtractionError && captured_stacktrace(err) !== nothing))
            @error "Failed to revise $fullpath" exception=(err, nothing)
        else
            @error "Failed to revise $fullpath" exception=(err, trim_toplevel!(bt))
        end
    end
end

"""
    Revise.retry()

Attempt to perform previously-failed revisions. This can be useful in cases of order-dependent errors.
"""
retry() = frozen(_retry)

function _retry()
    @lock revise_lock begin
        for k in keys(queue_errors)
            push!(revision_queue, k)
        end
    end
    revise()
end

# Resolve the least-specific type-equal method for a tracked signature, or `nothing`
# if no matching method currently exists.
function resolve_signature_method(key::MethodInfoKey, world::UInt)
    mt, sig = key
    ret = Base._methods_by_ftype(sig, mt, -1, world)
    isempty(ret) && return nothing
    return ret[end].method
end

# A duplicate signature only matters when its package is actually precompiled: the
# "Method overwriting is not permitted during Module precompilation" failure cannot
# occur for `Main`/`includet` code (never precompiled) or for `__precompile__(false)`
# packages (no cache is ever written). `Base.isprecompiled` is unusable here because a
# package under active Revise development always has a stale cache; the mere existence
# of a cache file distinguishes a precompilable package from one that opts out.
function in_precompilable_package(m::Method)
    root = Base.moduleroot(m.module)
    root === Main && return false
    pkgid = Base.PkgId(root)
    pkgid.name == "Main" && return false
    return !isempty(Base.find_all_in_cache_path(pkgid))
end

# Recompute `duplicated_signatures` from the current tracking data and return the keys
# that are newly duplicated relative to the previous state.
function update_duplicated_signatures!(world::UInt)
    current = Dict{MethodInfoKey,Vector{LineNumberNode}}()
    for (key, locdefs) in CodeTracking.method_info
        isa(locdefs, Vector{Tuple{LineNumberNode,Expr}}) || continue
        length(locdefs) > 1 || continue
        m = resolve_signature_method(key, world)
        m === nothing && continue
        in_precompilable_package(m) || continue
        current[key] = LineNumberNode[ld[1] for ld in locdefs]
    end
    newly = MethodInfoKey[key for key in keys(current) if !haskey(duplicated_signatures, key)]
    empty!(duplicated_signatures)
    merge!(duplicated_signatures, current)
    return newly
end

# Append a human-readable description of one duplicated signature to `io`.
function report_duplicate_signature(io::IO, key::MethodInfoKey, lnns, world::UInt)
    m = resolve_signature_method(key, world)
    if m !== nothing
        try
            Base.show_tuple_as_call(io, m.name, m.sig)
        catch
            print(io, key.sig)
        end
    else
        print(io, key.sig)
    end
    println(io)
    for ln in lnns
        println(io, "    ", location_string((ln.file, ln.line)))
    end
    return io
end

function warn_duplicated_signatures(newly::Vector{MethodInfoKey}, world::UInt)
    isempty(newly) && return nothing
    io = IOBuffer()
    for key in newly
        print(io, "  ")
        report_duplicate_signature(io, key, duplicated_signatures[key], world)
    end
    @warn """The following method(s) are defined in more than one location. They work now, but \
the next precompilation will fail with "Method overwriting is not permitted during Module \
precompilation". Delete the redundant definition(s):
$(String(take!(io)))Use `Revise.duplicate_methods()` to report these again.
Your prompt color may be yellow until the duplicates are resolved."""
    return nothing
end

"""
    Revise.duplicate_methods()

Report the method signatures currently defined in more than one place within a
precompilable package (see [`Revise.duplicated_signatures`](@ref)). Such duplicates
evaluate successfully in the running session but cause the next precompilation to fail
with "Method overwriting is not permitted during Module precompilation". Delete the
redundant definition(s) to resolve. Duplicates are reported automatically the first time
they are detected; this function reports them again.
"""
function duplicate_methods()
    isempty(duplicated_signatures) && return nothing
    world = Base.get_world_counter()
    io = IOBuffer()
    for (key, lnns) in duplicated_signatures
        print(io, "  ")
        report_duplicate_signature(io, key, lnns, world)
    end
    @warn "The following method(s) are defined in more than one location and will fail precompilation:\n$(String(take!(io)))"
    return nothing
end

# One file of a revision pass, with its pending parse. `included` marks a file whose
# stored record is being replaced wholesale because an expression evaluated in this
# pass `include`s it (a first-time file, or one whose record could not be trusted);
# every expression of such a file is evaluated (`:eval`), whatever the package's
# revision mode. `edited` is `false` for a file that is in the pass only to rebuild types
# that depend on a revised one (see `add_dependent_types!`).
#
# `pending` holds, per module, the expressions not yet evaluated successfully, in
# source order; a module is dropped once all of its expressions succeed. `round` is
# the last round of `evaluate_worklist!` that attempted the entry (0 if none), and
# `err` and `bt` describe the most recent failure.
mutable struct RevisionEntry
    const pkgdata::PkgData
    const file::String
    const idx::Int
    const mod_exs_infos::ModuleExprsInfos
    const included::Bool
    const edited::Bool
    const pending::Dict{Module,Vector{RelocatableExpr}}
    round::Int
    err::Any
    bt::Any
end
function RevisionEntry(pkgdata::PkgData, file::AbstractString, idx::Int, mod_exs_infos::ModuleExprsInfos, included::Bool)
    pending = Dict{Module,Vector{RelocatableExpr}}()
    for (mod, exs_infos) in mod_exs_infos
        pending[mod] = collect(keys(exs_infos))
    end
    return RevisionEntry(pkgdata, String(file), idx, mod_exs_infos, included, true, pending, 0, nothing, nothing)
end

# The evaluation stage of `_revise`: the files to evaluate, in order, and the
# state the deletion stage built. `dependents` holds the unchanged expressions that define
# types in `reeval_list`. `removed_types` holds the types whose definitions disappeared from
# some file; see `retract_removed_types!`.
mutable struct RevisionPass
    const worklist::Vector{RevisionEntry}
    const dependents::Set{Tuple{Module,RelocatableExpr}}
    const removed_types::Vector{RemovedType}
    const revision_errors::Vector{Tuple{PkgData,String}}
    const reeval_list::IdSet{Union{Method,Type}}
    const handled_types::IdSet{Type}
    const world::UInt
    const predictions::TypePredictions
    const throw::Bool
    round::Int
    interrupt::Bool
end
RevisionPass(removed_types, revision_errors, reeval_list, handled_types, world, predictions, throw) =
    RevisionPass(RevisionEntry[], Set{Tuple{Module,RelocatableExpr}}(), removed_types, revision_errors, reeval_list, handled_types, world, predictions, throw, 0, false)

# Schedule the re-evaluation of the types in `pass.reeval_list` whose own definitions are
# unchanged. Evaluating each at its place among the edited expressions ensures that new code
# later in the order (a method, a field type, a `const`) uses the rebuilt type. The
# expressions keep their recorded signatures and types, from which `redefine_bindings!`
# finds the outdated methods to delete; it also evaluates these expressions again, which
# keeps the type unless something it depends on has changed since.
# Files outside the pass get an entry holding just these expressions.
function add_dependent_types!(pass::RevisionPass)
    (; worklist, dependents, reeval_list, world) = pass
    typenames = reeval_typenames(reeval_list)
    isempty(typenames) && return pass
    for (_, pkgdata) in pkgdatas
        for (idx, (file, fi)) in enumerate(zip(srcfiles(pkgdata), pkgdata.fileinfos))
            pending = Dict{Module,Vector{RelocatableExpr}}()
            for (mod, exs_infos) in fi.mod_exs_infos, (rex, exinfos) in exs_infos
                exinfos === nothing && continue
                any(exinfos) do exinfo
                    exinfo isa TypeInfo && reeval_type(exinfo, typenames, reeval_list, world) !== nothing
                end || continue
                push!(get!(Vector{RelocatableExpr}, pending, mod), rex)
                push!(dependents, (mod, rex))
            end
            (isempty(pending) || any(e -> e.pkgdata === pkgdata && e.idx == idx, worklist)) && continue
            entry = RevisionEntry(pkgdata, file, idx, fi.mod_exs_infos, false, false, pending, 0, nothing, nothing)
            p = findfirst(e -> pkgfileless((pkgdata, file), (e.pkgdata, e.file)), worklist)
            insert!(worklist, something(p, length(worklist) + 1), entry)
        end
    end
    return pass
end

function reeval_dependent_type(mod::Module, rex::RelocatableExpr)
    with_logger(_debug_logger) do
        @debug "ReevalDependentType" _group="Action" time=time() deltainfo=(mod, rex)
        _, _, thunk = eval_with_signatures(mod, rex.ex; mode=:eval)
        replay_on_workers(mod, isexpr(thunk, :thunk) ? thunk : rex.ex)
    end
    return nothing
end

# The files of `pkgdata` in `include` order, as indices into `pkgdata.fileinfos`, found
# statically from the current sources (`current` holds the pending parses of files in
# the revision under way; see `source_view`). Files not reached from an earlier file
# (the package's root, or a file whose `include` names a non-literal path) start a new
# traversal in index order.
function include_order(pkgdata::PkgData, current::Dict{Tuple{String,Int},ModuleExprsInfos})
    order = Int[]
    visited = Set{Int}()
    for idx in eachindex(pkgdata.fileinfos)
        include_order!(order, visited, pkgdata, current, idx)
    end
    return order
end

function include_order!(order::Vector{Int}, visited::Set{Int}, pkgdata::PkgData,
                        current::Dict{Tuple{String,Int},ModuleExprsInfos}, idx::Int)
    idx in visited && return order
    push!(visited, idx)
    push!(order, idx)
    file = srcfiles(pkgdata)[idx]
    for (path, mod) in ordered_include_targets(pkgdata, file, source_view(pkgdata, file, idx, current))
        for j in fileindices(pkgdata, path)
            includemodule(pkgdata, j) === mod && include_order!(order, visited, pkgdata, current, j)
        end
    end
    return order
end

# Parse and apply the deletions for `file` at `idx`, then evaluate it at its position
# in the package's include order: after the entries of the worklist that precede it
# in that order, so it can use what they define in this pass, and before those that
# follow it. When nothing pending precedes it, it is evaluated at once, before the rest
# of the file that `include`s it (position `p`).
function schedule_include!(pass::RevisionPass, pkgdata::PkgData, file::AbstractString, idx::Int, p::Int)
    pr, mod_exs_infos_old, fileok = parse_for_revision(pkgdata, file, idx)
    pr.donotparse && return nothing
    mod_exs_infos_new = pr.success ? pr.modexinfos : nothing
    delete_for_revision(pkgdata, file, idx, mod_exs_infos_new, mod_exs_infos_old, fileok,
                        pass.reeval_list, pass.handled_types, pass.world, pass.predictions)
    mod_exs_infos_new === nothing && return nothing
    r = Retraction(pkgdata, file, idx, mod_exs_infos_old, mod_exs_infos_new)
    add_removed_types!(pass.removed_types, r, pass.world)
    retract_restored_imports!(r)
    delete_bindings!(find_replaced_definitions!(Set{Tuple{Module,Symbol}}(), r, pass.removed_types,
                                                pass.reeval_list, pass.handled_types, pass.world))
    entry = RevisionEntry(pkgdata, String(file), idx, mod_exs_infos_new, true)
    current = Dict{Tuple{String,Int},ModuleExprsInfos}()
    for e in pass.worklist
        e.pkgdata === pkgdata || continue
        current[(e.file, e.idx)] = e.mod_exs_infos
    end
    current[(entry.file, idx)] = mod_exs_infos_new
    q = p + 1
    # The scan reads the sources of files outside this pass; if that fails, evaluate
    # at once and log the error (or rethrow it under `throw`).
    try
        rank = Dict{Int,Int}()
        for (r, i) in enumerate(include_order(pkgdata, current))
            rank[i] = r
        end
        for j in p+1:length(pass.worklist)
            e = pass.worklist[j]
            e.pkgdata === pkgdata || continue
            rank[e.idx] > rank[idx] && break
            q = j + 1
        end
    catch err
        handle_caught(err, catch_backtrace(), "IncludeOrderScanFailed"; throw = pass.throw || isa(err, InterruptException))
        @error "scan for the include order of $(PkgId(pkgdata)) failed; evaluating $file now" exception=(err, catch_backtrace())
        q = p + 1
    end
    inline = all(j -> isempty(pass.worklist[j].pending), p+1:q-1)
    insert!(pass.worklist, q, entry)
    inline && evaluate_entry!(pass, entry, q)
    return nothing
end

# Evaluate the pending expressions of one file, in source order within each module,
# stopping at the first failure in a module (its later expressions may depend on the
# failed one) but going on to the file's other modules. Repeats while a module
# succeeds, since modules of one file can depend on one another in either order.
# Returns whether any expression succeeded. `p` is the entry's position in the
# worklist, after which the files it newly `include`s are scheduled.
function evaluate_entry!(pass::RevisionPass, entry::RevisionEntry, p::Int)
    (; pkgdata, file, idx, included, pending) = entry
    mod_exs_infos_new = entry.mod_exs_infos
    defaultmode = default_revise_mode(pkgdata)
    fi = fileinfo(pkgdata, idx)
    entry.round = pass.round
    progress = false
    changed = true
    while changed
        changed = false
        for (mod, exs_infos_new) in mod_exs_infos_new
            rexes = get(pending, mod, nothing)
            rexes === nothing && continue
            try
                # Allow packages to override the supplied mode
                mode = included ? :eval : revise_mode(mod, defaultmode)
                mode ∈ (:sigs, :eval, :evalmeth, :evalassign) || error("unsupported mode ", mode)
                exs_infos_old = get(fi.mod_exs_infos, mod, empty_exs_infos)
                while !isempty(rexes)
                    rex = first(rexes)
                    (mod, rex) in pass.dependents && reeval_dependent_type(mod, rex)
                    exinfos, includes = eval_rex(rex, exs_infos_old, mod; mode)
                    if exinfos !== nothing
                        exs_infos_new[rex] = exinfos
                    end
                    if includes !== nothing
                        maybe_add_includes_to_pkgdata!(pkgdata, file, includes; eval_now=true,
                            revise=(pd, incrp, i) -> schedule_include!(pass, pd, incrp, i, p))
                    end
                    popfirst!(rexes)
                    progress = true
                end
                delete!(pending, mod)
                changed = true
            catch e
                # Retried in later rounds; see `evaluate_worklist!`.
                entry.err, entry.bt = e, catch_backtrace()
                log_caught(e, entry.bt, "EvalFailed"; mod, file)
                pass.interrupt |= isa(e, InterruptException)
            end
        end
    end
    return progress
end

# Evaluate every entry of the worklist. An expression can fail because it uses a
# definition that a file later in the worklist supplies in this same pass (all
# deletions precede evaluation, so nothing is lost by waiting); after a round in which
# some expression succeeded, the failed expressions are tried again. Rounds end when
# one makes no progress. Only then are the results recorded: the stored expressions
# and `queue_errors` for files whose expressions all succeeded, and the errors of the
# rest. Nothing is recorded for unedited files: `redefine_bindings!` evaluates their
# expressions again and reports any error.
function evaluate_worklist!(pass::RevisionPass)
    worklist = pass.worklist
    progress = true
    while progress && !pass.interrupt
        pass.round += 1
        progress = false
        p = 0
        while p < length(worklist)
            p += 1
            entry = worklist[p]
            # Skip entries already attempted this round (evaluated inline by
            # `schedule_include!`).
            (isempty(entry.pending) || entry.round == pass.round) && continue
            progress |= evaluate_entry!(pass, entry, p)
        end
        all(entry -> isempty(entry.pending), worklist) && break
    end
    for entry in worklist
        entry.edited || continue
        (; pkgdata, file, idx, pending, err) = entry
        mod_exs_infos_new = entry.mod_exs_infos
        fi = fileinfo(pkgdata, idx)
        if isempty(pending) || isa(err, LoweringException)   # fix #877
            pkgdata.fileinfos[idx] = FileInfo(mod_exs_infos_new, fi)
        end
        if isempty(pending)
            realias_orphaned_bindings!(pkgdata, mod_exs_infos_new, fi.mod_exs_infos)  # issue #239
            # Another inclusion of the same file may have failed
            (pkgdata, file) in pass.revision_errors || delete!(queue_errors, (pkgdata, file))
        else
            pass.throw && Base.throw(err)
            push!(pass.revision_errors, (pkgdata, file))
            queue_errors[(pkgdata, file)] = (err, entry.bt)
        end
    end
    for entry in worklist
        (!entry.edited || isempty(entry.pending) || entry.err === nothing) && continue
        throw_deferred(entry.err, entry.bt)
    end
    return nothing
end

# Retract the bindings of removed types that nothing in the revised source defines. This
# follows evaluation, which reveals the definitions in newly `include`d files and those made
# by macros, and lets a type that merely moved keep its identity. It precedes
# `redefine_bindings!`, so that code still using the type fails instead of silently
# keeping it.
function retract_removed_types!(pass::RevisionPass)
    (; removed_types, reeval_list, handled_types, world) = pass
    defined = Set{Tuple{Module,Symbol}}()
    scanned = PkgData[]
    retracted = RemovedType[]
    for removed in removed_types
        (; pkgdata, idx, mod, name, type) = removed
        any(other -> other.mod === mod && other.name === name, retracted) && continue
        # A file that failed to evaluate keeps its old record, so its next revision finds
        # the removal again
        any(e -> e.pkgdata === pkgdata && e.idx == idx && fileinfo(pkgdata, idx).mod_exs_infos !== e.mod_exs_infos, pass.worklist) && continue
        # Skip a type that evaluation replaced, e.g., by a `const` of the same name
        (@invokelatest(isdefinedglobal(mod, name)) && @invokelatest(getglobal(mod, name)) === type) || continue
        any(pd -> pd === pkgdata, scanned) || add_defined_types!(defined, pass, pkgdata)
        push!(scanned, pkgdata)
        ((mod, name) in defined || haskey(pass.predictions.preserved, (mod, name))) && continue
        # The definition may be in an expression that could not be evaluated
        any(e -> e.pkgdata === pkgdata && any(rexes -> any(rex -> mentions(rex.ex, name), rexes), values(e.pending)), pass.worklist) && continue
        push!(retracted, removed)
    end
    # Find the users of every type before deleting any binding; see `retract_or_defer!`
    if any(removed -> removed.type ∉ handled_types, retracted)
        alltypes = all_named_types(world)
        for (; type) in retracted
            type in handled_types || record_invalidations_for_type_deletion!(type, reeval_list, handled_types, alltypes)
        end
    end
    for (; mod, name) in retracted
        delete_undefined_binding!(mod, name)
    end
    return nothing
end

# Collect the types defined by the current source of `pkgdata`'s files.
function add_defined_types!(types::Set{Tuple{Module,Symbol}}, pass::RevisionPass, pkgdata::PkgData)
    current = Dict{Tuple{String,Int},ModuleExprsInfos}()
    for e in pass.worklist
        e.pkgdata === pkgdata && (current[(e.file, e.idx)] = e.mod_exs_infos)
    end
    for (idx, file) in enumerate(srcfiles(pkgdata))
        mod_exs_infos = try
            source_view(pkgdata, file, idx, current)
        catch err
            err isa StaleCacheError || rethrow()
            continue
        end
        for (mod, exs_infos) in mod_exs_infos, (rex, exinfos) in exs_infos
            add_defined_types!(types, mod, rex, exinfos)
        end
    end
    return types
end

# Whether the symbol `name` occurs anywhere in `ex`
mentions(@nospecialize(ex), name::Symbol) = ex === name || (isa(ex, Expr) && any(a -> mentions(a, name), ex.args))

"""
    revise(; throw=false)

`eval` any changes in the revision queue. See [`Revise.revision_queue`](@ref).
If `throw` is `true`, throw any errors that occur during revision or callback;
otherwise these are only logged.
"""
revise(; throw::Bool=false) = frozen(_revise; throw)

function _revise(; throw::Bool=false)
    active[] || return nothing

    # Restore relinquished watches before draining the revision queue.
    rearm_watching()
    new_extensions = Threads.atomic_xchg!(extensions_stale, false)

    @lock revise_lock begin
        prior_errors = Set(keys(queue_errors))
        have_queue_errors = !isempty(prior_errors)

        # Julia 1.12+: when bindings switch to a new type, we need to re-evaluate method
        # definitions using the new binding resolution.
        reeval_list = IdSet{Union{Method,Type}}()
        handled_types = IdSet{Type}()
        world = Base.get_world_counter()
        worker_ps = record_worker_worlds()

        # Do all the deletion first. This ensures that a method that moved from one file to another
        # won't get redefined first and deleted second.
        revision_errors = Tuple{PkgData,String}[]
        queue = sort!(collect(revision_queue); lt=pkgfileless)
        # A watcher task can queue a `PkgData` that has since been replaced in
        # `pkgdatas` (e.g., by `Revise.track` of a package whose record had been
        # dropped, as for packages baked into a sysimage — issue #685). If both the
        # stale and the current record are queued for the same file, keep only the
        # current one: each holds its own copy of the file's old signatures, and
        # processing both would delete the same methods twice.
        keep = trues(length(queue))
        for (i, (pkgdata, file)) in enumerate(queue)
            current = get(pkgdatas, PkgId(pkgdata), nothing)
            (current === nothing || current === pkgdata) && continue
            if any(((qpkgdata, qfile),) -> qpkgdata === current && qfile == file, queue)
                keep[i] = false
            end
        end
        queue = queue[keep]
        finished = eltype(revision_queue)[]
        finished_idx = Int[]
        mod_exs_infos = ModuleExprsInfos[]
        interrupt = false

        # Parse every queued file, then predict which already-defined types the new
        # code re-creates unchanged (e.g., a `@kwdef` struct whose only edit is a
        # default value — issue #1022). The prediction must precede `delete_missing!`,
        # which consults it to skip the expensive subtype-tree walk, and it must span
        # all queued files so a type moved between files is still recognized. It runs
        # only when a type deletion is actually pending, and only under `__bpart__[]`
        # (the consumer of the walk it can skip).
        predictions = TypePredictions()
        # A file `include`d into several modules has one `FileInfo` per inclusion,
        # all sharing the queued filename; each is parsed and revised independently,
        # so `idx` identifies which `FileInfo` a parse result belongs to (issue #730).
        parsed = Tuple{PkgData,String,Int,Any,ModuleExprsInfos,Bool}[]
        pending_type_deletion = false
        deferred_missing = Tuple{PkgData,String}[]
        for (pkgdata, file) in queue
            for idx in fileindices(pkgdata, file)
                try
                    pr, mod_exs_infos_old, fileok = parse_for_revision(pkgdata, file, idx)
                    pr.donotparse && continue
                    mod_exs_infos_new = pr.success ? pr.modexinfos : nothing
                    if fileok
                        delete!(missing_file_times, (pkgdata, file))
                    else
                        # The file may be missing only transiently (e.g., mid-rewrite by a
                        # code generator). Within the grace period, leave it queued and
                        # untouched; see `missing_file_grace`.
                        tfirst = get!(missing_file_times, (pkgdata, file), time())
                        if time() - tfirst < missing_file_grace[]
                            push!(deferred_missing, (pkgdata, file))
                            continue
                        end
                    end
                    pending_type_deletion |= __bpart__[] && has_pending_type_deletion(mod_exs_infos_new, mod_exs_infos_old)
                    push!(parsed, (pkgdata, file, idx, mod_exs_infos_new, mod_exs_infos_old, fileok))
                catch err
                    handle_caught(err, catch_backtrace(), "ParseFailed"; throw, file)
                    interrupt |= isa(err, InterruptException)
                    push!(revision_errors, (pkgdata, file))
                    queue_errors[(pkgdata, file)] = (err, catch_backtrace())
                end
            end
        end
        if pending_type_deletion
            with_logger(_debug_logger) do
                for (_pkgdata, _file, _idx, mod_exs_infos_new, mod_exs_infos_old, _fileok) in parsed
                    mod_exs_infos_new isa ModuleExprsInfos || continue
                    predict_changes!(predictions, mod_exs_infos_new, mod_exs_infos_old)
                end
            end
        end

        # Do not evaluate files whose inclusions are being removed.
        orphans = orphaned_includes(parsed; throw)
        if !isempty(orphans)
            filter!(parsed) do entry
                pkgdata, file, idx = entry[1], entry[2], entry[3]
                !any(o -> o[1] === pkgdata && o[2] == file && o[3] == idx, orphans)
            end
        end

        warn_replaced_modules(parsed)

        # Apply the deletions
        retractions = Retraction[]
        for (pkgdata, file, idx, mod_exs_infos_new, mod_exs_infos_old, fileok) in parsed
            try
                delete_for_revision(pkgdata, file, idx, mod_exs_infos_new, mod_exs_infos_old, fileok,
                                    reeval_list, handled_types, world, predictions; retractions)
                if mod_exs_infos_new !== nothing
                    push!(mod_exs_infos, mod_exs_infos_new)
                    push!(finished, (pkgdata, file))
                    push!(finished_idx, idx)
                end
            catch err
                handle_caught(err, catch_backtrace(), "DeleteFailed"; throw, file)
                interrupt |= isa(err, InterruptException)
                push!(revision_errors, (pkgdata, file))
                queue_errors[(pkgdata, file)] = (err, catch_backtrace())
            end
        end
        # Keep failed deletions registered so `queue_errors` can retry them.
        deleted_orphans = empty(orphans)
        for (pkgdata, file, idx, unwatch) in orphans
            try
                delete_orphaned_include!(pkgdata, file, idx, unwatch, reeval_list, handled_types, world, predictions; retractions)
                push!(deleted_orphans, (pkgdata, file, idx, unwatch))
            catch err
                handle_caught(err, catch_backtrace(), "DeleteOrphanFailed"; throw, file)
                interrupt |= isa(err, InterruptException)
                push!(revision_errors, (pkgdata, file))
                queue_errors[(pkgdata, file)] = (err, catch_backtrace())
            end
        end
        # Retract bindings only after all deletions (see `retract_or_defer!`), and find what
        # is affected in every file before retracting any.
        removed_types = RemovedType[]
        replaced = Set{Tuple{Module,Symbol}}()
        failed = Retraction[]
        for stage in (
                r -> add_removed_types!(removed_types, r, world),
                r -> find_replaced_definitions!(replaced, r, removed_types, reeval_list, handled_types, world),
                r -> (retract_restored_imports!(r); retract_removed_bindings!(r, world, retractions)),
            ), r in retractions
            r in failed && continue
            (; pkgdata, file, idx) = r
            try
                stage(r)
            catch err
                push!(failed, r)
                handle_caught(err, catch_backtrace(), "RetractFailed"; throw, file)
                interrupt |= isa(err, InterruptException)
                push!(revision_errors, (pkgdata, file))
                queue_errors[(pkgdata, file)] = (err, catch_backtrace())
                keep = [!(pd === pkgdata && f == file && i == idx) for ((pd, f), i) in zip(finished, finished_idx)]
                finished, finished_idx, mod_exs_infos = finished[keep], finished_idx[keep], mod_exs_infos[keep]
            end
        end
        delete_bindings!(replaced)

        # Do the evaluation
        pass = RevisionPass(removed_types, revision_errors, reeval_list, handled_types, world, predictions, throw)
        for ((pkgdata, file), i, mod_exs_infos_new) in zip(finished, finished_idx, mod_exs_infos)
            push!(pass.worklist, RevisionEntry(pkgdata, file, i, mod_exs_infos_new, false))
        end
        __bpart__[] && add_dependent_types!(pass)
        evaluate_worklist!(pass)
        interrupt |= pass.interrupt
        isempty(pass.removed_types) || retract_removed_types!(pass)

        # The steps above rely on stable `pkgdata.fileinfos` indices.
        isempty(deleted_orphans) || deregister_orphaned_includes!(deleted_orphans)

        # Keep `Base.pkgorigins` version in sync with revised source (issue #684)
        for pkgdata in unique!(first.(finished))
            update_pkgversion!(PkgId(pkgdata))
        end

        # Do binding redefinitions
        if __bpart__[]
            # Verify the predictions that suppressed deletion walks: they were made
            # before any queued change was applied, so a same-revision change to a
            # binding the type's structure depends on (a field-type alias, a
            # supertype, a parameter bound) can falsify them. If the binding moved
            # anyway, run the walk now — `world` still resolves the old type. Relative
            # to a pre-evaluation walk, signature extraction for files that have not
            # yet been parsed sees the new binding, so methods in such files may
            # escape re-evaluation.
            for (typeinfo, oldtype) in predictions.skipped
                tn = typeinfo.typname
                current = @invokelatest(isdefinedglobal(tn.module, tn.name)) ?
                          @invokelatest(getglobal(tn.module, tn.name)) : nothing
                current === oldtype && continue
                handle_type_deletion!(typeinfo, reeval_list, handled_types, world)
            end
        end
        # `reeval_list` also includes surviving duplicate definitions (issue #1105).
        (isempty(reeval_list) && isempty(handled_types)) || redefine_bindings!(revision_errors, reeval_list, handled_types, world, worker_ps)

        # Error handling
        if interrupt
            for pkgfile in finished
                haskey(queue_errors, pkgfile) || delete!(revision_queue, pkgfile)
            end
        else
            empty!(revision_queue)
            # Files missing within the grace period stay queued so the next
            # `revise` revisits them (and `revise_first` keeps firing). A file that
            # this revision untracked (its `include` was removed) has nothing to
            # revisit.
            for pkgfile in deferred_missing
                if isempty(fileindices(pkgfile[1], pkgfile[2]))
                    delete!(missing_file_times, pkgfile)
                    continue
                end
                push!(revision_queue, pkgfile)
            end
        end
        # `extract_all_sigs!` queues the errors of files outside this revision.
        for pkgfile in keys(queue_errors)
            (pkgfile in prior_errors || pkgfile in revision_errors) && continue
            throw && Base.throw(first(queue_errors[pkgfile]))
            push!(revision_errors, pkgfile)
        end
        _errors(revision_errors)
        if !isempty(queue_errors)
            if !have_queue_errors    # only print on the first time errors occur
                io = IOBuffer()
                println(io, "\n") # better here than in the triple-quoted literal, see https://github.com/JuliaLang/julia/issues/34105
                for (pkgdata, file) in keys(queue_errors)
                    println(io, "  ", joinpath(basedir(pkgdata), file))
                end
                str = String(take!(io))
                @warn """The running code does not match the saved version for the following files:$str
                If the error was due to evaluation order, it can sometimes be resolved by calling `Revise.retry()`.
                Use Revise.errors() to report errors again. Only the first error in each file is shown.
                Your prompt color may be yellow until the errors are resolved."""
            end
        end
        # Surface signatures now defined in more than one place within a precompilable
        # package. They evaluate successfully here, but the next precompilation fails with
        # "Method overwriting is not permitted during Module precompilation" (issue #889).
        dupworld = Base.get_world_counter()
        warn_duplicated_signatures(update_duplicated_signatures!(dupworld), dupworld)
        # A package in `rewritten_caches` keeps the prompt yellow for the rest of the
        # session: revision of such a package is best-effort (see `cache_snapshot_is_valid`)
        # and only a restart can restore a session that provably matches the source.
        if isempty(queue_errors) && isempty(duplicated_signatures) && isempty(rewritten_caches)
            maybe_set_prompt_color(:ok)
        else
            maybe_set_prompt_color(:warn)
        end
        tracking_Main_includes[] && queue_includes(Main)

        process_user_callbacks!(; throw)
    end   # @lock revise_lock
    # Outside `revise_lock`, which must not be held while taking `require_lock` (see `update_pkgversion!`)
    new_extensions && load_new_extensions(; throw)

    nothing
end
revise(::REPL.REPLBackend) = revise()

"""
    revise(mod::Module; force::Bool=true)

Revise all files that define `mod`.

If `force=true`, reevaluate every definition in `mod`, whether it was changed or not. This is useful
to propagate an updated macro definition, or to force recompiling generated functions.
Be warned, however, that this invalidates all the compiled code in your session that depends on `mod`,
and can lead to long recompilation times.
"""
revise(mod::Module; force::Bool=true) = frozen(_revise, mod; force)

# The key under which `track(mod, file)` stores `mod` (see #689 for `Main`)
tracked_pkgid(mod::Module) = Base.moduleroot(mod) == Main ? PkgId(mod, string(mod)) : PkgId(mod)

function _revise(mod::Module; force::Bool=true)
    mod == Main && error("cannot revise(Main)")
    id = tracked_pkgid(mod)
    pkgdata = @lock revise_lock pkgdatas[id]
    @lock revise_lock for file in pkgdata.info.files
        push!(revision_queue, (pkgdata, file))
    end
    _revise()
    force || return true
    # The force re-evaluation runs user code and logs through the user's ambient logger;
    # escape Revise's frozen world so both dispatch at the latest world (issue #552).
    Base.invokelatest(force_reeval!, pkgdata)
    return true  # fixme try/catch?
end

function force_reeval!(pkgdata::PkgData)
    # issue #975: re-evaluating every definition rewrites each docstring, and
    # `Base.Docs` warns on every rewrite; suppress that expected noise.
    with_logger(SuppressReplacingDocsLogger(current_logger())) do
        for i = 1:length(srcfiles(pkgdata))
            fi = fileinfo(pkgdata, i)
            for (mod, exs_infos) in fi.mod_exs_infos
                for def_rex in keys(exs_infos)
                    ex = def_rex.ex
                    exuw = unwrap(ex)
                    isexpr(exuw, :call) && is_some_include(exuw.args[1]) && continue
                    try
                        Core.eval(mod, ex)
                    catch err
                        @show mod
                        display(ex)
                        rethrow(err)
                    end
                end
            end
        end
    end
    return nothing
end

"""
    Revise.track(mod::Module, file::AbstractString)
    Revise.track(file::AbstractString)
    Revise.track(mapexpr::Function, [mod::Module], file::AbstractString)

Watch `file` for updates and [`revise`](@ref) loaded code with any
changes. `mod` is the module into which `file` is evaluated; if omitted,
it defaults to `Main`.

If the file was loaded with `include(mapexpr, file)`, pass the same `mapexpr` so
revisions apply the same transform to each top-level expression.

Tracking a file again for the same `mod` has no effect. If `mod` has been replaced by a new
module of the same name (for example, because the file that defines it was `include`d again),
call `track` again with the new module; `file` is then no longer tracked for the old one.
Until you do, changes to `file` are evaluated in the old module, and `revise` prints a warning.

If this produces many errors, check that you specified `mod` correctly.
"""
track(mod::Module, file::AbstractString; mode=:sigs, kwargs...) =
    frozen(_track, mod, file; mode, kwargs...)
track(mapexpr::Function, mod::Module, file::AbstractString; kwargs...) =
    track(mod, file; mapexpr, kwargs...)
track(mapexpr::Function, file::AbstractString; kwargs...) =
    track(mapexpr, Main, file; kwargs...)

function _track(mod::Module, file::AbstractString; mode=:sigs, mapexpr::Function=identity, kwargs...)
    isfile(file) || error(file, " is not a file")
    # Determine whether we're already tracking this file
    id = tracked_pkgid(mod)
    pkgdata = getpkgdata(id)
    replaced = FileInfo[]     # records of `file` for modules that `mod` replaced
    if pkgdata !== nothing
        relfile = relpath(abspath_no_normalize(file), pkgdata)
        if hasfile(pkgdata, relfile)
            tracked = @lock revise_lock pkgdata.fileinfos[fileindices(pkgdata, relfile)]
            any(fi -> includemodule(fi) === mod, tracked) && return nothing
            # `id` does not distinguish modules of the same name
            filter!(fi -> fullname(includemodule(fi)) == fullname(mod), tracked)
            isempty(tracked) && return nothing
            append!(replaced, Iterators.filter(fi -> is_replaced(includemodule(fi)), tracked))
        end
        # Use any "fixes" provided by relpath
        file = joinpath(basedir(pkgdata), relfile)
    else
        # Check whether `track` was called via a @require. Ref issue #403 & #431.
        st = stacktrace(backtrace())
        if any(sf->sf.func === :listenpkg && endswith(String(sf.file), "require.jl"), st)
            nameof(mod) === :Plots || Base.depwarn("Revise@2.4 or higher automatically handles `include` statements in `@require` expressions.\nPlease do not call `Revise.track` from such blocks.", :track)
            return nothing
        end
        file = abspath_no_normalize(file)
    end
    # Set up tracking
    pr = parse_and_maybe_eval_source(file, mod; mode, mapexpr)
    if pr.success
        mod_exs_infos = pr.modexinfos
        if mode === :includet
            mode = :sigs   # we already handled evaluation in `parse_and_maybe_eval_source`
        end
        forgotten = forget_locations!(replaced)
        try
            instantiate_sigs!(mod_exs_infos; mode, kwargs...)
        catch
            # The records in `replaced` stay in use, and revising them requires the locations
            for (key, locdefs) in forgotten
                CodeTracking.method_info[key] = locdefs
            end
            rethrow()
        end
        if !haspkgdata(id)
            # Wait a bit to see if `mod` gets initialized
            sleep(0.1)
        end
        pkgdata = getpkgdata(id)
        if pkgdata === nothing
            pkgdata = PkgData(id, pathof(mod))
        end
        if !haskey(CodeTracking._pkgfiles, id)
            CodeTracking._pkgfiles[id] = pkgdata.info
        end
        @lock revise_lock begin
            relfile = relpath(file, pkgdata)
            fi = FileInfo(mod_exs_infos; mapexpr, extracted=true)
            if isempty(replaced)
                push!(pkgdata, relfile=>fi)
                init_watching(pkgdata, (String(file)::String,))
            else
                replace_records!(pkgdata, relfile, replaced, fi)
            end
            pkgdatas[id] = pkgdata
        end
    end
    # issue #783: in `:includet` mode, return the value of the last evaluated expression
    return isdefined(pr, :ret) ? pr.ret : nothing
end

# Whether the name of `mod` now refers to a different module, as happens when the file
# that defines `mod` is `include`d again.
function is_replaced(mod::Module)
    current = Base.moduleroot(mod)
    for name in Iterators.drop(fullname(mod), 1)
        @invokelatest(isdefinedglobal(current, name)) || return false
        val = @invokelatest(getglobal(current, name))
        val isa Module || return false
        current = val
    end
    # The name may also refer to an imported module, e.g. a package, which replaces nothing
    return current !== mod && fullname(current) == fullname(mod)
end

# Warn about files in `parsed` whose changes will be evaluated in a module that has been replaced.
function warn_replaced_modules(parsed)
    for (pkgdata, file, idx) in parsed
        mod = includemodule(pkgdata, idx)
        is_replaced(mod) || continue
        # The file may be tracked for the new module as well (see `tracking_Main_includes`)
        any(fileindices(pkgdata, file)) do i
            other = includemodule(pkgdata, i)
            fullname(other) == fullname(mod) && !is_replaced(other)
        end && continue
        path = joinpath(basedir(pkgdata), file)
        @warn """$path changed, but it is tracked for an old module `$mod` that has since been replaced. \
                 The changes do not affect the current `$mod`. To apply them, load `$mod` again \
                 and then call `Revise.track($mod, $(repr(path)))`."""
    end
    return nothing
end

# Remove from `CodeTracking.method_info` the locations that the records in `fileinfos` account
# for, and return the original entries. A method that extends another module's function has the
# same signature in a module and in its replacement; if both locations were listed, removing
# the definition from the source would look like removing one of two duplicates.
function forget_locations!(fileinfos::Vector{FileInfo})
    forgotten = Dict{MethodInfoKey,Vector{Tuple{LineNumberNode,Expr}}}()
    for fi in fileinfos, exs_infos in values(fi.mod_exs_infos), (rex, exinfos) in exs_infos
        exinfos === nothing && continue
        line = firstline(rex)
        line === nothing && continue
        for exinfo in exinfos
            exinfo isa SigInfo || continue
            key = MethodInfoKey(exinfo)
            locdefs = get(CodeTracking.method_info, key, nothing)
            isa(locdefs, Vector{Tuple{LineNumberNode,Expr}}) || continue
            remaining = filter(locdef -> linediff(line, locdef[1]) == typemax(Int), locdefs)
            length(remaining) == length(locdefs) && continue
            get!(forgotten, key, locdefs)
            if isempty(remaining)
                delete!(CodeTracking.method_info, key)
            else
                CodeTracking.method_info[key] = remaining
            end
        end
    end
    return forgotten
end

# Put `fi` in the place of `replaced`, which are records of `file` in `pkgdata`.
function replace_records!(pkgdata::PkgData, file::AbstractString, replaced::Vector{FileInfo}, fi::FileInfo)
    indices = filter(i -> any(old -> old === pkgdata.fileinfos[i], replaced), fileindices(pkgdata, file))
    if isempty(indices)    # a concurrent `revise` updated the records
        push!(pkgdata, file=>fi)
    else
        pkgdata.fileinfos[first(indices)] = fi
        deleteat!(srcfiles(pkgdata), indices[2:end])
        deleteat!(pkgdata.fileinfos, indices[2:end])
    end
    # An error may have come from evaluating the file in the replaced module
    haskey(queue_errors, (pkgdata, file)) && push!(revision_queue, (pkgdata, file))
    return pkgdata
end

function track(file::AbstractString; kwargs...)
    startswith(file, juliadir) && error("use Revise.track(Base) or Revise.track(<stdlib module>)")
    track(Main, file; kwargs...)
end

"""
    includet(filename::AbstractString)
    includet(mapexpr::Function, filename::AbstractString)

Load `filename` and track future changes. `includet` is intended for quick "user scripts"; larger or more
established projects are encouraged to put the code in one or more packages loaded with `using`
or `import` instead of using `includet`. See https://timholy.github.io/Revise.jl/stable/cookbook/
for tips about setting up the package workflow.

Like `include`, `includet` returns the value of the last evaluated expression in `filename`,
and accepts a leading `mapexpr` that transforms each top-level expression before it is
evaluated; revisions of `filename` apply the same transform.

Unlike `include`, `includet` evaluates `filename` into `Main` rather than into the module from
which it is called. To evaluate into the caller's module instead, use [`@includet`](@ref) or pass
the module explicitly with `includet(mod, filename)`.

By default, `includet` only tracks modifications to *methods*, not *data*. See the extended help for details.
Note that this differs from packages, which evaluate all changes by default.
This default behavior can be overridden; see [Configuring the revise mode](@ref).

# Extended help

## Behavior and justification for the default revision mode (`:evalmeth`)

`includet` uses a default `__revise_mode__ = :evalmeth`. The consequence is that if you change

```
a = [1]
f() = 1
```
to
```
a = [2]
f() = 2
```
then Revise will update `f` but not `a`.

This is the default choice for `includet` because such files typically mix method definitions and data-handling.
Data often has many untracked dependencies; later in the same file you might `push!(a, 22)`, but Revise cannot
determine whether you wish it to re-run that line after redefining `a`.
Consequently, the safest default choice is to leave the user in charge of data.

## Workflow tips

If you have a series of computations that you want to run when you redefine your methods, consider separating
your method definitions from your computations:

- method definitions go in a package, or a file that you `includet` *once*
- the computations go in a separate file, that you re-`include` (no "t" at the end) each time you want to rerun
  your computations.

This can be automated using [`entr`](@ref).

## Internals

`includet` is essentially shorthand for

    Revise.track(Main, filename; mode=:includet, skip_include=true)

Do *not* use `includet` for packages, as those should be handled by `using` or `import`.
If `using` and `import` aren't working, you may have packages in a non-standard location;
try fixing it with something like `push!(LOAD_PATH, "/path/to/my/private/repos")`.
(If you're working with code in Base or one of Julia's standard libraries, use
`Revise.track(mod)` instead, where `mod` is the module.)

`includet` is deliberately non-recursive, so if `filename` loads any other files,
they will not be automatically tracked.
(Call [`Revise.track`](@ref) manually on each file, if you've already `included`d all the code you need.)
Multi-file code that needs all of its files tracked is better organized as a package loaded with
`using`/`import`, which Revise tracks recursively and which gives you a proper module namespace.
"""
includet(mapexpr::Function, mod::Module, file::AbstractString) = frozen(_includet, mapexpr, mod, file)

function _includet(mapexpr::Function, mod::Module, file::AbstractString)
    prev = Base.source_path(nothing)
    file = if prev === nothing
        abspath(file)
    else
        normpath(joinpath(dirname(prev), file))
    end
    tls = task_local_storage()
    tls[:SOURCE_PATH] = file
    result = nothing
    try
        result = track(mod, file; mode=:includet, skip_include=true, mapexpr)
        if prev === nothing
            delete!(tls, :SOURCE_PATH)
        else
            tls[:SOURCE_PATH] = prev
        end
    catch err
        if prev === nothing
            delete!(tls, :SOURCE_PATH)
        else
            tls[:SOURCE_PATH] = prev
        end
        if isa(err, ReviseEvalException)
            printstyled(stderr, "ERROR: "; color=Base.error_color());
            invokelatest(showerror, stderr, err; blame_revise=false)
            println(stderr, "\nin expression starting at ", err.loc)
        else
            rethrow()
        end
    end
    return result
end
includet(mod::Module, file::AbstractString) = includet(identity, mod, file)
includet(mapexpr::Function, file::AbstractString) = includet(mapexpr, Main, file)
includet(file::AbstractString) = includet(identity, Main, file)

"""
    @includet "file.jl"

Load `file` and track future changes, evaluating its code into the module in which the macro
is expanded. This is the only difference from [`includet`](@ref): the function form always
evaluates into `Main` (or an explicitly-passed module), whereas `@includet` uses the caller's
module, just as `include` does.

Use `@includet` when calling from inside a module other than `Main`; at the REPL the two forms
are equivalent. The expansion is simply

    Revise.includet(@__MODULE__, file)
"""
macro includet(file)
    return :(includet($__module__, $(esc(file))))
end

"""
    Revise.silence(pkg)

Silence warnings about not tracking changes to package `pkg`.

The list of silenced packages is stored persistently using Preferences.jl.
See also [`Revise.unsilence`](@ref).
"""
silence(pkg::Symbol) = silence(String(pkg))
function silence(pkg::AbstractString)
    @lock revise_lock push!(silence_pkgs, pkg)
    Preferences.@set_preferences!("silenced_packages" => collect(silence_pkgs))
    nothing
end

"""
    Revise.unsilence(pkg)

Remove `pkg` from the list of silenced packages, re-enabling warnings about
not tracking changes to that package.

See also [`Revise.silence`](@ref).
"""
unsilence(pkg::Symbol) = unsilence(String(pkg))
function unsilence(pkg::AbstractString)
    @lock revise_lock delete!(silence_pkgs, pkg)
    Preferences.@set_preferences!("silenced_packages" => collect(silence_pkgs))
    nothing
end

"""
    Revise.dont_watch(pkg)

Prevent Revise from tracking changes to package `pkg`.

The list of excluded packages is stored persistently using Preferences.jl.
See also [`Revise.allow_watch`](@ref) and [`Revise.silence`](@ref).
"""
function dont_watch(pkg::Symbol)
    @lock revise_lock push!(dont_watch_pkgs, pkg)
    Preferences.@set_preferences!("dont_watch_packages" => String[string(p) for p in dont_watch_pkgs])
    nothing
end
dont_watch(pkg::AbstractString) = dont_watch(Symbol(pkg))

"""
    Revise.allow_watch(pkg)

Remove `pkg` from the list of excluded packages, allowing Revise to track
changes to that package again.

See also [`Revise.dont_watch`](@ref).
"""
function allow_watch(pkg::Symbol)
    @lock revise_lock delete!(dont_watch_pkgs, pkg)
    Preferences.@set_preferences!("dont_watch_packages" => String[string(p) for p in dont_watch_pkgs])
    nothing
end
allow_watch(pkg::AbstractString) = allow_watch(Symbol(pkg))

## Utilities

"""
    success = get_def(method::Method)

As needed, load the source file necessary for extracting the code defining `method`.
The source-file defining `method` must be tracked.
If it is in Base, this will execute `track(Base)` if necessary.

This is a callback function used by `CodeTracking.jl`'s `definition`.
"""
function get_def(method::Method; modified_files=revision_queue)
    yield()   # magic bug fix for the OSX test failures. TODO: figure out why this works (prob. Julia bug)
    if method.file === :none && String(method.name)[1] == '#'
        # This is likely to be a kwarg method, try to find something with location info
        method = bodymethod(method)
    end
    filename = fixpath(String(method.file))
    if startswith(filename, "REPL[")
        isdefined(Base, :active_repl) || return false
        fi = add_definitions_from_repl(filename)
        hassig = false
        for (_, exs_infos) in fi.mod_exs_infos
            for exinfos in values(exs_infos)
                hassig |= !isempty(exinfos)
            end
        end
        return hassig
    end
    id = get_tracked_id(method.module; modified_files=modified_files)
    id === nothing && return false
    pkgdata = @lock revise_lock pkgdatas[id]
    filename = relpath(filename, pkgdata)
    if hasfile(pkgdata, filename)
        def = get_def(method, pkgdata, filename)
        def !== nothing && return true
    end
    # Lookup can fail for macro-defined methods, see https://github.com/JuliaLang/julia/issues/31197
    # We need to find the right file.
    if method.module === Base || method.module === Core || method.module === Core.Compiler
        @warn "skipping $method to avoid parsing too much code" maxlog=1 _id=method
        CodeTracking.invoked_setindex!(CodeTracking.method_info, missing, MethodInfoKey(method))
        return false
    end
    parentfile, included_files = modulefiles(method.module)
    if parentfile !== nothing
        def = get_def(method, pkgdata, relpath(parentfile, pkgdata))
        def !== nothing && return true
        for modulefile in included_files
            def = get_def(method, pkgdata, relpath(modulefile, pkgdata))
            def !== nothing && return true
        end
    end
    rootmod = Base.moduleroot(method.module)
    if rootmod === Base || rootmod === Core || rootmod === Core.Compiler
        @warn "skipping $method to avoid parsing too much code" maxlog=1 _id=method
        CodeTracking.invoked_setindex!(CodeTracking.method_info, missing, MethodInfoKey(method))
        return false
    end
    # As a last resort, try every file in the package
    for file in srcfiles(pkgdata)
        def = get_def(method, pkgdata, file)
        def !== nothing && return true
    end
    @warn "$(method.sig)$(isdefined(method, :external_mt) ? " (overlayed)" : "") was not found"
    # So that we don't call it again, store missingness info in CodeTracking
    CodeTracking.invoked_setindex!(CodeTracking.method_info, missing, MethodInfoKey(method))
    return false
end

function get_def(method, pkgdata, filename)
    fi = try_parse_from_cache!(pkgdata, filename)
    fi === nothing && return nothing
    maybe_extract_sigs!(fi)
    return get(CodeTracking.method_info, MethodInfoKey(method), nothing)
end

function get_tracked_id(id::PkgId; modified_files=revision_queue)
    # Methods from Base or the stdlibs may require that we start tracking
    if !haspkgdata(id)
        recipe = id.name === "Compiler" ? :Compiler : Symbol(id.name)
        recipe === :Core && return nothing
        _track(id, recipe; modified_files=modified_files)
        @info "tracking $recipe"
        if !haspkgdata(id)
            @warn "despite tracking $recipe, $id was not found"
            return nothing
        end
    end
    return id
end
get_tracked_id(mod::Module; modified_files=revision_queue) =
    get_tracked_id(PkgId(mod); modified_files=modified_files)

function get_expressions(id::PkgId, filename)
    get_tracked_id(id)
    pkgdata = @lock revise_lock pkgdatas[id]
    fi = try_parse_from_cache!(pkgdata, filename)
    fi === nothing && return nothing
    maybe_extract_sigs!(fi)
    return fi.mod_exs_infos
end

function add_definitions_from_repl(filename::String)
    hist_idx = parse(Int, filename[6:end-1])
    hp = (Base.active_repl::REPL.LineEditREPL).interface.modes[1].hist::REPL.REPLHistoryProvider
    entry = hp.history[hp.start_idx+hist_idx]
    src = entry isa AbstractString ? entry : entry.content
    id = PkgId(nothing, "@REPL")
    pkgdata = @lock revise_lock pkgdatas[id]
    mod_exs_infos = ModuleExprsInfos(Main::Module)
    parse_and_maybe_eval_source!(mod_exs_infos, src, filename, Main::Module)
    instantiate_sigs!(mod_exs_infos)
    fi = FileInfo(mod_exs_infos; extracted=true)
    push!(pkgdata, filename=>fi)
    return fi
end
add_definitions_from_repl(filename::AbstractString) = add_definitions_from_repl(convert(String, filename)::String)

function update_stacktrace_lineno!(trace)
    local nrep
    for i = 1:length(trace)
        t = trace[i]
        has_nrep = !isa(t, StackTraces.StackFrame)
        if has_nrep
            t, nrep = t
        end
        t = t::StackTraces.StackFrame
        linfo = t.linfo
        if linfo isa Core.CodeInstance
            linfo = linfo.def
            @static if isdefined(Core, :ABIOverride)
                if isa(linfo, Core.ABIOverride)
                    linfo = linfo.def
                end
            end
        end
        if linfo isa Core.MethodInstance
            m = linfo.def
            # Why not just call `whereis`? Because that forces tracking. This is being
            # clever by recognizing that these entries exist only if there have been updates.
            updated = get(CodeTracking.method_info, MethodInfoKey(m), nothing)
            if updated !== nothing
                lnn = updated[1][1]     # choose the first entry by default
                lineoffset = lnn.line - m.line
                t = StackTraces.StackFrame(t.func, lnn.file, t.line+lineoffset, t.linfo, t.from_c, t.inlined, t.pointer)
                if has_nrep
                    @assert @isdefined(nrep) "Assertion to tell the compiler about the definedness of this variable"
                    trace[i] = t, nrep
                else
                    trace[i] = t
                end
            end
        end
    end
    return trace
end

function method_location(method::Method)
    # Why not just call `whereis`? Because that forces tracking. This is being
    # clever by recognizing that these entries exist only if there have been updates.
    updated = get(CodeTracking.method_info, MethodInfoKey(method), nothing)
    if updated !== nothing
        lnn = updated[1][1]
        return lnn.file, lnn.line
    end
    return method.file, method.line
end

# Set the prompt color to indicate the presence of unhandled revision errors
const original_repl_prefix = Ref{Union{String,Function,Nothing}}(nothing)
function maybe_set_prompt_color(color)
    isdefined(Base, :active_repl) || return nothing
    return set_prompt_color!(color, Base.active_repl)
end

function set_prompt_color!(color, repl)
    if isa(repl, REPL.LineEditREPL) && isdefined(repl, :interface)
        # Always recolor the `julia>` prompt, never whatever mode happens to
        # be active, so a revision error raised while in shell/help/pkg mode
        # does not leak that mode's color onto `julia>` (issue #755).
        julia_prompt = repl.interface.modes[1]
        if color === :warn
            # First save the original setting
            if original_repl_prefix[] === nothing
                original_repl_prefix[] = julia_prompt.prompt_prefix
            end
            julia_prompt.prompt_prefix = "\e[33m"  # yellow
        else
            color = original_repl_prefix[]
            color === nothing && return nothing
            julia_prompt.prompt_prefix = color
            original_repl_prefix[] = nothing
        end
    end
    return nothing
end

# `revise_first` gets called by the REPL prior to executing the next command (by having been pushed
# onto the `ast_transform` list).
# This uses invokelatest not for reasons of world age but to ensure that the call is made at runtime.
# This allows `revise_first` to be compiled without compiling `revise` itself, and greatly
# reduces the overhead of using Revise.
function revise_first(ex)
    # Special-case `exit()` (issue #562)
    if isa(ex, Expr)
        exu = unwrap(ex)
        if isexpr(exu, :block, 2)
            arg1 = exu.args[1]
            if isexpr(arg1, :softscope)
                exu = exu.args[2]
            end
        end

        # Try to detect shell mode in the REPL. Might also falsely trigger for certain
        # `julia>` mode commands, but 🤷
        if isexpr(exu, :call, 3) && exu.args[1] == :(Base.repl_cmd)
            return ex
        end

        if isa(exu, Expr)
            exu.head === :call && length(exu.args) == 1 && exu.args[1] === :exit && return ex
            # `Revise.active[] = ...` must not trigger a revision. This is surface syntax,
            # so a plain `:(=)` check suffices; using `LoweredCodeUtils.get_lhs_rhs` here
            # would give this latest-world function static edges into that package.
            if isexpr(exu, :(=), 2)
                lhs = exu.args[1]
                if isexpr(lhs, :ref) && length(lhs.args) == 1
                    arg1 = lhs.args[1]
                    isexpr(arg1, :(.), 2) && arg1.args[1] === :Revise && is_quotenode_egal(arg1.args[2], :active) && return ex
                end
            end
        end
    end
    # Check for queued revisions or new extensions, and if so call `revise` first before executing the expression
    return Expr(:toplevel, :($isempty($revision_queue) && !$extensions_stale[] || $(Base.invokelatest)($revise)), ex)
end

steal_repl_backend(_...) = @warn """
    `steal_repl_backend` has been removed from Revise, please update your `~/.julia/config/startup.jl`.
    See https://timholy.github.io/Revise.jl/stable/config/
    """
wait_steal_repl_backend() = steal_repl_backend()
async_steal_repl_backend() = steal_repl_backend()

"""
    Revise.init_worker(p)

Define methods on worker `p` that Revise needs in order to perform revisions on `p`,
and replay onto `p` any revisions already applied on the master this session.
Revise itself does not need to be running on `p`.

Call this after the relevant packages have been loaded on `p` (e.g. via
`@everywhere using MyPkg`); otherwise the replayed revisions, which evaluate into
those modules, are silently skipped and `p` stays at the on-disk state. Replaying
is what keeps closures serialized across workers (such as `@distributed` bodies)
in sync after a revision, including for workers added later (issue #637).
"""
function init_worker(p::AbstractWorker)
    @invokelatest remotecall_impl(Core.eval, p, Main, quote
        function whichtt(mt::Union{Nothing, Core.MethodTable}, @nospecialize sig)
            ret = Base._methods_by_ftype(sig, mt, -1, Base.get_world_counter())
            isempty(ret) && return nothing
            m = ret[end][3]::Method   # the last method returned is the least-specific that matches, and thus most likely to be type-equal
            methsig = m.sig
            (sig <: methsig && methsig <: sig) || return nothing
            return m
        end
        function delete_method_by_sig(mt::Union{Nothing, Core.MethodTable}, @nospecialize sig)
            m = whichtt(mt, sig)
            isa(m, Method) || return nothing
            (; file) = m
            root = Base.moduleroot(m.module)
            # Also delete outdated copies (see `delete_method_and_copies`). The worker has no
            # tracking data, so it recognizes only those from the same file.
            while isa(m, Method) && m.file === file && Base.moduleroot(m.module) === root
                Base.delete_method(m)
                m = whichtt(mt, sig)
            end
            return nothing
        end
        # Set by the master at the start of each revision (see `record_worker_worlds`)
        global pre_revision_world::UInt = Base.get_world_counter()
        function delete_method_by_sig(mt::Union{Nothing, Core.MethodTable}, sigbytes::AbstractVector{UInt8})
            # Look up the loaded module by `PkgId`: `import Serialization` would require
            # it to be resolvable from the worker's load path.
            Serialization = Base.root_module(Base.PkgId(Base.UUID("9e88b42a-f829-5b0c-bbe9-9e923198166b"), "Serialization"))
            sig = Base.invoke_in_world(pre_revision_world, Serialization.deserialize, IOBuffer(sigbytes))
            delete_method_by_sig(mt, sig)
        end
    end)
    @invokelatest(is_master_worker(p)) && return nothing
    actions = lock(revise_lock) do
        copy(worker_replay_log)
    end
    # Unlike the best-effort propagation during `revise`, this is an explicit
    # synchronization point: wait for each action so the worker is fully caught up
    # before `init_worker` returns and the caller starts dispatching work to it.
    for (mod, expr) in actions
        try
            @invokelatest wait(remotecall_impl(Core.eval, p, mod, expr))
        catch  # e.g. `mod` not loaded on the worker yet
        end
    end
    return nothing
end

init_worker(p::Int) = init_worker(DistributedWorker(p))

active_repl_backend_available() = isdefined(Base, :active_repl_backend) && Base.active_repl_backend !== nothing

# Wait for the REPL backend to come up, then register `revise_first` on it.
# #719: this runs async in case Revise is loaded from startup.jl, before the
# backend exists. issue #900: keep this a named function (not an anonymous
# `@async` closure) so it has a stable, precompilable signature.
function wait_for_repl_backend()
    iter = 0
    while !active_repl_backend_available() && iter < 20
        sleep(0.05)
        iter += 1
    end
    if active_repl_backend_available()
        push!(Base.active_repl_backend.ast_transforms, revise_first)
    end
    return nothing
end

function __init__()
    ccall(:jl_generating_output, Cint, ()) == 1 && return nothing
    run_on_worker = get(ENV, "JULIA_REVISE_WORKER_ONLY", "0")

    # Find the Distributed module if it's been loaded
    distributed_pkgid = Base.PkgId(Base.UUID("8ba89e20-285c-5b6f-9357-94700520ee1b"), "Distributed")
    distributed_module = get(Base.loaded_modules, distributed_pkgid, nothing)

    # We do a little hack to figure out if this is the master worker without
    # loading Distributed. When a worker is added with Distributed.addprocs() it
    # calls julia with the `--worker` flag. This is processed very early during
    # startup before any user code (e.g. through `-E`) is executed, so if
    # Distributed is *not* loaded already then we can be sure that this is the
    # master worker. And if it is loaded then we can just check
    # Distributed.myid() directly.
    if !(isnothing(distributed_module) || distributed_module.myid() == 1 || run_on_worker == "1")
        return nothing
    end

    # Pin Revise's own dispatch to the world it sees now, after Revise and its dependencies
    # are fully loaded (issue #552). See `advance_world!`.
    advance_world!()

    # Setting up the paths relative to package module location

    global basebuilddir = find_basebuilddir()
    global juliadir = find_juliadir()
    global basesrccache = normpath(joinpath(expected_juliadir(), "base.cache"))

    # Check Julia paths (issue #601)
    if !isdir(juliadir)
        @warn """Expected non-existent $juliadir to be your Julia directory.
                 Certain functionality will be disabled.
                 To fix this, try deleting Revise's cache files in $(revise_cache_dir()), then restart Julia and load Revise.
                 If this doesn't fix the problem, please report an issue at https://github.com/timholy/Revise.jl/issues."""
    end
    # Preferences are untyped. Keep the calls on their values concrete or behind `frozen`, so
    # that `convert` and `Symbol` methods of other packages do not invalidate `__init__`.
    excluded = Preferences.@load_preference("dont_watch_packages", String[])
    for pkg in excluded
        push!(dont_watch_pkgs, frozen(Symbol, pkg)::Symbol)
    end
    silenced = Preferences.@load_preference("silenced_packages", String[])
    for pkg in silenced
        push!(silence_pkgs, pkg::String)
    end
    __bpart__[] = Base.VERSION >= v"1.12.0-DEV.2047" && Preferences.@load_preference("revise_structs", true)
    polling = get(ENV, "JULIA_REVISE_POLL", "0")
    if polling == "1"
        polling_files[] = watching_files[] = true
    end
    tracking_Main_includes[] = Base.get_bool_env("JULIA_REVISE_INCLUDE", false)
    # Correct line numbers for code moving around
    Base.update_stackframes_callback[] = update_stacktrace_lineno!
    if isdefined(Base, :methodloc_callback)
        Base.methodloc_callback[] = method_location
    end
    # Add `includet` to the compiled_modules (fixes #302)
    for m in methods(includet)
        push!(JuliaInterpreter.compiled_methods, m)
    end
    # Set up a repository for methods defined at the REPL
    id = PkgId(nothing, "@REPL")
    @lock revise_lock begin
        pkgdatas[id] = PkgData(id, nothing)
    end
    # Set the lookup callbacks
    CodeTracking.method_lookup_callback[] = get_def
    CodeTracking.expressions_callback[] = get_expressions

    # Watch the manifest file for changes
    mfile = manifest_file()
    if mfile !== nothing
        @lock revise_lock begin
            push!(watched_manifests, mfile)
            wmthunk = TaskThunk(watch_manifest, (mfile,))
            schedule(Task(wmthunk))
        end
    end
    push!(Base.include_callbacks, watch_includes)
    push!(Base.package_callbacks, watch_package_callback)

    mode = get(ENV, "JULIA_REVISE", "auto")
    if mode == "auto"
        pushfirst!(REPL.repl_ast_transforms, revise_first)
        # #664: once a REPL is started, it no longer interacts with REPL.repl_ast_transforms
        if active_repl_backend_available()
            push!(Base.active_repl_backend.ast_transforms, revise_first)
        else
            # wait for active_repl_backend to exist. Schedule the named function
            # directly (rather than `@async`, which wraps it in an anonymous
            # closure) so the task body carries a stable, precompilable signature.
            t = Task(wait_for_repl_backend)
            schedule(t)
            isdefined(Base, :errormonitor) && Base.errormonitor(t)
        end

        if isdefined(Main, :Atom)
            Atom = getfield(Main, :Atom)
            if Atom isa Module && isdefined(Atom, :handlers)
                setup_atom(Atom)
            end
        end
    end

    return nothing
end

const REVISE_ID = Base.PkgId(@__MODULE__)
function watch_package_callback(id::PkgId)
    # `Base.package_callbacks` fire immediately after module initialization, and
    # would fire on Revise itself. This is not necessary for most users, and has
    # the downside that the user doesn't get to the REPL prompt until
    # `watch_package` finishes compiling.  To prevent this, Revise hides the
    # actual `watch_package` method behind `frozen` (a world-pinned `invoke_in_world`),
    # whose runtime dispatch also delays compilation of everything `watch_package` requires,
    # leading to faster perceived startup times.
    if id != REVISE_ID
        frozen(watch_package, id)
    end
    return
end

function setup_atom(atommod::Module)::Nothing
    handlers = getfield(atommod, :handlers)
    for x in ["eval", "evalall", "evalshow", "evalrepl"]
        if haskey(handlers, x)
            old = handlers[x]
            Main.Atom.handle(x) do data
                revise()
                old(data)
            end
        end
    end
    return nothing
end

function add_revise_deps()
    # Populate CodeTracking data for dependencies and initialize watching on code that Revise depends on
    @lock revise_lock begin
        for mod in (CodeTracking, OrderedCollections, JuliaInterpreter, LoweredCodeUtils, Revise)
            id = PkgId(mod)
            pkgdata = parse_pkg_files(id)
            init_watching(pkgdata, srcfiles(pkgdata))
            pkgdatas[id] = pkgdata
        end
    end
    return nothing
end

include("precompile.jl")
_precompile_()
