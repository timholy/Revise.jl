# Limitations

## Limitations affecting all Julia versions

#### [Macros and generated functions](@id other-limitations/macros-and-generated-functions)

If you change a macro definition or methods that get called by `@generated` functions
outside their `quote` block, these changes will not be propagated to functions that have
already evaluated the macro or generated function.

You may explicitly call `revise(MyModule)` to force reevaluating every definition in module
`MyModule`.
Note that when a macro changes, you have to revise all of the modules that *use* it.

#### [Code whose existence depends on data](@id data)

Revise does not track toplevel dependencies on "data" by default. For example, if your source code
looks like

```julia
tf = true
if tf
    f() = 1
else
    f() = 2
end
```

and you change `tf` to `false`, Revise will not update the definition of `f`.
This is because there is no record of the fact that `f` depends on the value of `tf`.

This limitation does not affect code like this:

```julia
if true
    f() = 1
else
    f() = 2
end
```

In this case, changing `true` to `false` will redefine `f`, but only because
it's part of the same expression and Revise will re-evaluate the expression.

Revise does not track this by default, as it adds work to every revision for little benefit in
most sessions. To track it, opt in to [reevaluating dependent statements](@ref revise-dependents),
which reevaluates statements that read a changed binding, such as this `if` statement.

#### [`includet` does not update data by default](@id includet-data)

For files loaded with [`includet`](@ref), by default Revise applies changes to method
definitions but not to assignments, including `const` declarations. For example, if you
`includet` a file containing

```julia
const N = 2
f() = 1
```

and then change both lines, `f` is updated but `N` keeps its old value. Revise does not
report that the change to `N` was skipped.

To have Revise evaluate these changes too, set `__revise_mode__ = :evalassign` or
`__revise_mode__ = :eval` in the module that contains the code (`Main`, unless the file
defines its own module); see [Configuring the revise mode](@ref). Packages use `:eval` by
default and are not affected.

#### Toplevel binding changes do not propagate

While struct revision is supported, some forms of "binding revision" do not work.
By default, Revise does not track *implicit* dependencies between top-level bindings.

For example, while *explicit* `struct` revisions work,

```julia
struct MyVec{T}
    v::Vector{T}     # changing this to AbstractVector{T} works
end
```

an "alias" will not:

```julia
MyVecType{T} = Vector{T}  # changing this to AbstractVector{T} won't update MyVec
struct MyVec{T}
    v::MyVecType{T}
end
```

The same applies to `const` bindings and other global bindings
that are referenced in type definitions.

Tracking these by default would require tracking implicit binding edges across all
top-level code in every session. See the related case of [code that depends on data](@ref data)
above.

As a workaround, you can manually call [`revise`](@ref) to force re-evaluation of all definitions in `MyModule`, which will pick up the new bindings.
Alternatively, opt in to [reevaluating dependent statements](@ref revise-dependents),
which reevaluates only the statements that read a changed binding.

#### [Code already running in a task (including `Threads.@spawn`)](@id world-age-tasks)

Revise installs revised methods as *new* definitions, which take effect in a new
[world age](https://docs.julialang.org/en/v1/manual/methods/#Redefining-Methods).
A task observes only the methods that existed when it *started running*: calls
made from within the task dispatch at the task's fixed world age. Consequently a
long-running task that began before you edited the source keeps executing the old
definitions, even though Revise has successfully installed the new ones.

This is most surprising with `Threads.@spawn` (or `@async`), because the REPL
returns to the prompt and everything *appears* up to date—a fresh call from the
REPL, or a newly spawned task, sees the revised code—while a background worker
silently keeps running the old code:

```julia
f() = 1
worker = Threads.@spawn while true
    @show f()      # keeps printing 1, even after `f` is revised to return 2
    sleep(1)
end
```

The same limitation can also surface as an outright error rather than silent
staleness. If a task pinned to an older world age dispatches a method or closure
that was *created* after the task started, Julia raises a world-age error like

```
MethodError: no method matching f()
The applicable method may be too new: running in world age 27916, while current world is 27952.
```

Examples that can trigger this include reactive or event-loop frameworks with
runner Tasks.

This is a consequence of Julia's world-age semantics, not something Revise can
change: Revise cannot retroactively advance the world age of a task that is
already running. There are two workarounds:

- restart the task after revising, so the new task picks up the current world age; or
- route the calls that should track revisions through
  [`Base.invokelatest`](https://docs.julialang.org/en/v1/base/base/#Base.invokelatest),
  which dispatches at the latest world age:

```julia
worker = Threads.@spawn while true
    @show Base.invokelatest(f)   # picks up revisions to `f`
    sleep(1)
end
```

The same caveat applies to any long-lived loop started before a revision,
including a `while true` loop running directly at the REPL; see also
[Editing code that defines REPL](@ref editREPL).

#### Distributed computing (multiple workers) and anonymous functions

Revise supports changes to code in worker processes.
The code must be loaded in the main process in which Revise is running.

Revise cannot handle changes in anonymous functions used in `remotecall`s.
Consider the following module definition:

```julia
module ParReviseExample
using Distributed

greet(x) = println("Hello, ", x)

foo() = for p in workers()
    remotecall_fetch(() -> greet("Bar"), p)
end

end # module
```

Changing the remotecall to `remotecall_fetch((x) -> greet("Bar"), p, 1)` will fail,
because the new anonymous function is not defined on all workers.
The workaround is to write the code to use named functions, e.g.,

```julia
module ParReviseExample
using Distributed

greet(x) = println("Hello, ", x)
greetcaller() = greet("Bar")

foo() = for p in workers()
    remotecall_fetch(greetcaller, p)
end

end # module
```

and the corresponding edit to the code would be to modify it to `greetcaller(x) = greet("Bar")`
and `remotecall_fetch(greetcaller, p, 1)`.

#### Files that another function `include`s stay tracked

When an `include` statement disappears from a revised file, Revise deletes the definitions of
each file the statement included and stops tracking that file. Restoring the statement
registers the file again. The same holds for the files that a statement no longer includes
after [`Revise.revise_dependents`](@ref) reevaluated it, as `include(CHILD)` after `CHILD`
changed.

Revise knows which files a statement includes once it has evaluated the statement or extracted
its signatures. Before that, it reads them from the source, which shows only string-literal
paths and literal destination modules, as in `Base.include(Sub, "file.jl")`. Neither way sees an
`include` that another function calls, as in `foreach(include, files)`. The files such a call
includes stay tracked.

#### Precompilation by another process can discard Revise's baseline

For a precompiled package, Revise reads the "before" state of a source file from the
package's `*.ji` cache, and does so only when that file is first revised. The path of the
cache is determined by the active project and the compile flags rather than by the source,
so a `using` or `Pkg.precompile` in a *separate* process — running the test suite or a
script in a fresh Julia while an interactive session stays open — replaces the very file
Revise recorded.

On platforms where an open handle stays attached to a file that has been renamed away,
Revise holds one on each cache it watches, so the snapshot survives the rebuild and
revision continues normally. Elsewhere, a rebuilt cache costs nothing as long as it was
built from the same source; only a file whose content differs between the build the
session loaded and the build now on disk loses its baseline. For such a file there is
nothing left to compare an edit against, so Revise does not guess: it makes no attempt to
revise it, raises a [`Revise.StaleCacheError`](@ref) naming the file, and turns the prompt
yellow for the rest of the session. The file's definitions stay as the session loaded
them; restart Julia to pick up their current state. Every other file, and every other
package, continues to revise as usual.

#### New package extensions load only after a manifest update

Julia registers a package's [extensions](https://pkgdocs.julialang.org/v1/creating-packages/#Conditional-loading-of-code-in-packages-(Extensions))
when the package loads. Revise registers an `[extensions]` entry added later once a Pkg
operation updates the manifest (e.g., `pkg> resolve`); the extension then loads as soon as
its triggers are loaded. Changing the triggers of an existing extension, or removing one,
requires restarting Julia.

## Historical or Julia version-dependent limitations

### Prior to Julia 1.14

#### Removing a name from `export`

On Julia versions before 1.14, deleting a name from a module's `export` list
leaves the name accessible in any module that had already done `using
ThatModule`. Revise itself supports retracting exported names, but it relies on
a Julia feature that will only become available starting with Julia 1.14
(https://github.com/JuliaLang/julia/pull/62131).

#### `include(mapexpr, filename)`

Julia supports the ability to modify source code after parsing and before evaluation,
via `include(mapexpr, filename)`. Revising such files applies the same transform.
For files included this way *while a package loads*, Revise depends on a record kept
by Julia (`Base.include_mapexprs`) that is available starting with Julia 1.14; on
older Julia versions the transform is silently dropped when the file is revised.
No version restriction applies to [`includet`](@ref)/[`Revise.track`](@ref) (which
accept a leading `mapexpr` of their own) or to `include(mapexpr, filename)` statements
*added* to an already-loaded package, since those transforms are discovered without
the load-time record.

### Prior to Julia 1.12

#### `struct` definitions

On Julia versions prior to 1.12, struct definitions cannot be revised. During early stages of development, 
it's quite common to want to change type definitions. 
You can work around Julia's/Revise's limitations by temporary renaming. 
We'll illustrate this below, using `write` to be explicit about when updates to the file happen. 
But in ordinary usage, these are changes you'd likely make with your editor.

```julia-repl
julia> using Pkg, Revise

julia> Pkg.generate("MyPkg")
  Generating  project MyPkg:
    MyPkg/Project.toml
    MyPkg/src/MyPkg.jl
Dict{String, Base.UUID} with 1 entry:
  "MyPkg" => UUID("69940cda-0c72-4a1a-ae0b-fd3109336fe8")

julia> cd("MyPkg")

julia> write("src/MyPkg.jl","""
       module MyPkg

       export FooStruct, processFoo

       abstract type AbstractFooStruct end
       struct FooStruct1 <: AbstractFooStruct
           bar::Int
       end
       FooStruct = FooStruct1
       function processFoo(foo::AbstractFooStruct)
           @info foo.bar
       end

       end
       """)
230

julia> Pkg.activate(".")
  Activating project at `~/blah/MyPkg`

julia> using MyPkg
  No Changes to `~/blah/MyPkg/Project.toml`
  No Changes to `~/blah/MyPkg/Manifest.toml`
Precompiling MyPkg
  1 dependency successfully precompiled in 2 seconds

julia> processFoo(FooStruct(1))
[ Info: 1

julia> write("src/MyPkg.jl","""
       module MyPkg

       export FooStruct, processFoo

       abstract type AbstractFooStruct end
       struct FooStruct2 <: AbstractFooStruct # change version number
           bar::Float64 # change type of the field
       end
       FooStruct = FooStruct2 # update alias reference
       function processFoo(foo::AbstractFooStruct)
           @info foo.bar
       end

       end
       """);

julia> FooStruct # make sure FooStruct refers to FooStruct2
MyPkg.FooStruct2

julia> processFoo(FooStruct(3.5))
[ Info: 3.5
```

Here, note that we made two changes: we updated the "version number" of FooStruct when we changed something about its fields, and we also re-assigned FooStruct to alias the new version. We did not change the definition of any methods that have been typed AbstractFooStruct.

This works as long as the new type name doesn't conflict with an existing name; within a session you need to change the name each time you change the definition.

Once your development has converged on a solution, it's best to switch to the "permanent" name: in the example above, `FooStruct` is a non-constant global variable, and if used internally in a function there will be consequent performance penalties. Switching to the permanent name will force you to restart your session.

```julia-repl
julia> isconst(MyPkg, :FooStruct)
true

julia> write("src/MyPkg.jl","""
       module MyPkg

       export FooStruct, processFoo

       abstract type AbstractFooStruct end # this could be removed
       struct FooStruct <: AbstractFooStruct # change to just FooStruct
           bar::Float64
       end

       function processFoo(foo::AbstractFooStruct) # consider changing to FooStruct
           @info foo.bar
       end

       end
       """);

julia> run(Base.julia_cmd()) # start a new Julia session, alternatively exit() and restart julia


julia> using Pkg, Revise # NEW Julia Session

julia> Pkg.activate(".")
  Activating project at `~/blah/MyPkg`

julia> using MyPkg
Precompiling MyPkg
  1 dependency successfully precompiled in 2 seconds

julia> isconst(MyPkg, :FooStruct)
true
```
