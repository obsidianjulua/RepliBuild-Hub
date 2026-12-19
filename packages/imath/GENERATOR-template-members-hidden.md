# Build gap: under `visibility = "hidden"`, the members `[types] templates` instantiates for a library class template stay hidden and unbound

> **STATUS:** FIXED in RepliBuild.jl `2cba1214` ("Export the members a
> [types] templates entry instantiates under hidden visibility"); the
> specializations' constructors also come through `982e6501`. Verified
> 2026-12-13 at `f08cb03e` in today's sweep build of imath:
> `Vec3<double>::length2`, `Matrix44<double>::transpose`, `Quat<double>()`
> and `Line3<double>::distanceTo` are bound (`test_deep.jl`, `@test` now), and
> so are the constructors of Vec3<half>, Vec3<short>, Vec2<double>, Box3d,
> C4h and Frustumd. Library-free repro: see Checked here.
> **PACKAGE:** imath 3.2.3 (`5f27ba2`); the repro alone, library removed
> **STAGE:** build, link (`Compiler.create_library`: what is made exportable)
> **KIND:** defect against the build's own advice: the wrap report tells the
> recipe to "list the specialization in [types] templates to instantiate its
> members", and under `visibility = "hidden"` doing so binds none of them.
> `[types] instantiate` entries and the forced unit's definitions ARE made
> exportable; the templates unit's are not.
> **BLOCKS:** every member of every Imath class template a caller would use
> (`Vec3<T>::length2`, `cross`, `dot`, `Matrix44<T>::transpose`,
> `multVecMatrix`, `Quat<T>::Quat()`, `Box<T>::intersects`,
> `Line3<T>::distanceTo`, …) for the 29 specializations the recipe lists.
> Only what `[types] instantiate` names one by one is callable.
> **HUB PIN:** `test_deep.jl` "members a [types] templates entry instantiated"
> (`@test_broken`); `repro/template-members-hidden/run.jl`.
> **ENGINE AT:** RepliBuild.jl `445401b` (read only)

## Triggered by

A library whose upstream build uses `-fvisibility=hidden` (the recipe key
`[compile] visibility = "hidden"`) and whose API is header-only class
templates, with a specialization listed under `[types] templates`. Imath,
Eigen-, glm- and OpenEXR-shaped libraries all fit.

## Symptom

Imath, after `[types] templates = ["Imath::Vec3<double>", …]` (the build's
`replibuild_templates.cpp` has `template class Imath::Vec3<double>;`):

```
$ nm -C --defined-only julia/libimath.so | grep "Vec3<double>::" | awk '{print $2}' | sort | uniq -c
     35 t          # instantiated, local: dimensions(), negate(), operator/=, length2(), …
      8 W          # the constructors, which the forced unit made exportable
$ nm -DC --defined-only julia/libimath.so | grep -c "Vec3<double>::"
4                  # (8 with the C1/C2 aliases): constructors only
```

`isdefined(Imath, :Imath_3_2_Vec3_double_length2)` is `false`; nothing in the
wrap report names the 35 members.

A second effect, seen on the specializations only the templates unit
mentions (`Quat<double>`, `Box<Vec3<double>>`, `Line3<…>`, `Plane3<…>`,
`Frustum<…>`, `Color3/4<…>`): their record's `decl_files` is the templates
unit itself (clang dates the specialization to the explicit instantiation),
so the forced unit skips their constructors:

```
wrap: 21 class(es) with an inline constructor left undefined, declared in no header the unit can include (/…/packages/imath/.replibuild_cache/replibuild_templates.cpp): Box<Imath_3_2::Vec3<double> >, Box<Imath_3_2::Vec3<float> >, Color3<float>, Color4<Imath_3_2::half>, Color4<float>, Frustum<double>, Frustum<float>, Line3<double>, …
```

So `Imath.Imath_3_2_Quat_double_Quat` does not exist (with default
visibility the explicit instantiation would export the constructors anyway;
under hidden nothing does). This second effect was read from Imath's
`compilation_metadata.json`; it is not in the repro (not reduced).

## Reproduction (no library)

`repro/template-members-hidden/`: `tpl.h` is

```cpp
namespace rt { template <class T> struct Acc {
    T v; Acc(T x) : v(x) {}
    T get() const { return v; }
    T twice() const { return v + v; } }; }
```

`lib.cpp` uses `Acc<double>` only as a type. The recipe lists
`templates = ["rt::Acc<double>"]` with `visibility = "hidden"`; `control/`
is the same recipe with default visibility.
`julia --project=<RepliBuild.jl> repro/template-members-hidden/run.jl`:

```
== visibility = hidden
  dynamic table, Acc<double> members: ["00000000000010f8 W rt::Acc<double>::Acc(double)", "00000000000010f8 W rt::Acc<double>::Acc(double)"]
  full symtab, Acc<double>::twice:   ["0000000000001110 t rt::Acc<double>::twice() const"]
  wrapper defines rt_Acc_double_twice: false
== control (default visibility)
  dynamic table, Acc<double> members: ["00000000000010f8 W rt::Acc<double>::Acc(double)", "00000000000010f8 W rt::Acc<double>::Acc(double)", "0000000000001100 W rt::Acc<double>::get() const", "0000000000001110 W rt::Acc<double>::twice() const"]
  full symtab, Acc<double>::twice:   ["0000000000001110 W rt::Acc<double>::twice() const"]
  wrapper defines rt_Acc_double_twice: true
```

## Engine

- `src/Builder/Compiler.jl:2072-2092` (`create_library`): the exportable set
  is `_forced_constructor_symbols(config)` ∪ `_instantiated_symbols(config)`
  (`[types] instantiate`). Nothing adds the templates unit's definitions.
- `src/Builder/Compiler.jl:2030-2035` (`_stl_exportable_ir`): the one
  templates-related unhide, for libc++'s own members only.
- `src/Builder/Compiler.jl:2705`, `:2771` (`_write_template_tu`,
  `generate_template_instantiations`): writes `template class T;`.
- `src/Builder/Compiler.jl:3981` (`_TEMPLATE_MEMBER_SKIP`): the advice the
  wrap report prints.

## Checked here

- imath 3.2.3: 29 specializations listed; members bound only where
  `[types] instantiate` names them (26 entries).
- 2026-12-13, imath at `f08cb03e`: fixed. Repro rerun: `wrapper defines rt_Acc_double_twice: true`, hidden as well as control (it was false at 445401be). In imath, `length2`, `transpose`, `Quat<double>()` and `distanceTo` are bound.
