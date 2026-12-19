# Generator bug: a `[types] records` entry spelled through a typedef is reported as having no definition, with advice that cannot help

> **STATUS:** FIXED in RepliBuild.jl `a1c43165` ("[types] records: ask the
> compiler which type an entry names"). Verified 2026-12-13 at `f08cb03e`:
> the repro (rerun in scratch) prints no "still have no definition" warning,
> and `struct_definitions has B<int>: true`. Today's sweep build of the
> package prints no such warning for its ten entries either.
> **PACKAGE:** boostmultiprecision 1.92.0 (`ce3db86f`)
> **STAGE:** build (`_report_invisible_records`, after DWARF extraction)
> **KIND:** defect (a false warning; nothing is missing)
> **BLOCKS:** nothing. The classes are defined and wrapped; the warning sends
> the reader to a flag the recipe already has.
> **HUB PIN:** none.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

A `[types] records` entry written as the library's own name for a class
template specialization (a typedef or alias), or as a template-id whose
arguments are spelled differently from DWARF's:

```cpp
namespace t {
template <class T> struct B { T v; B() : v(1) {} T get() const { return v; } };
using IntB = B<int>;
}
```

```toml
[types]
records = ["t::IntB"]
```

## Symptom

`repro/records-typedef-warning/run.jl` (`expected-output.txt`), built with
`-fstandalone-debug`:

```
┌ Warning: [types] records: 1 class(es) compiled into the build and still have no definition in its debug info: t::IntB.
│ Under clang's default `-g` a class with a constructor is defined only where a constructor of it is emitted (constructor homing). Add `-fstandalone-debug` (or `-Xclang -fno-use-ctor-homing`) to [compile] flags.
└ @ RepliBuild.Compiler ~/Desktop/Projects/RepliBuild.jl/src/Builder/Compiler.jl:2942
struct_definitions has B<int>: true
```

On Boost.Multiprecision every entry is one (`boost::multiprecision::cpp_int`,
`int256_t`, `cpp_bin_float_50` … are aliases of `number<…>`, and the one
template-id entry writes `number<backends::cpp_dec_float<50>, et_off>` where
DWARF has `number<backends::cpp_dec_float<50U, int, void>,
(expression_template_option)0>`):

```
Warning: [types] records: 10 class(es) compiled into the build and still have no definition in its debug info: boost::multiprecision::cpp_int, boost::multiprecision::int128_t, … boost::multiprecision::float128.
```

All ten are in `struct_definitions` and wrapped (`number_boost_multiprecision_backends_…`).

## Cause

`src/Builder/Compiler.jl:2909-2944`: `_invisible_records` looks each entry up
in `struct_definitions` by `_record_bare_name(entry)`, the text after the last
`::`. An alias (`IntB`) or an argument list spelled other than DWARF spells it
(`cpp_dec_float<50>` against `cpp_dec_float<50U, int, void>`,
`et_off` against `(expression_template_option)0`) never matches. The unit
itself is right: `replibuild_force::record<t::IntB>` is a use of `B<int>`. The
compiler knows the canonical name; the records unit's `tag` instantiation
(as `[types] templates` does with `replibuild_force::tag<T, N>`) could read it
back instead of the entry's text.

Two more spellings miss the same lookup, from other packages:

- **`>>` and spacing** (eigen's copy of this report, merged here): an entry
  written as C++11 writes it, `rn::Out<rn::In<int>>`, has the bare name
  `Out<rn::In<int>>`; clang's DWARF names put a space between closing
  brackets, `Out<rn::In<int> >`. Spaces after commas are the same hazard
  (DWARF writes `<double, -1, -1>`). Nothing normalizes either side. Repro:
  `packages/eigen/repro/records-nested-template-spelling/`, which prints
  `struct_definitions keys: ["In<int>", "Out<rn::In<int> >"]` beside the
  warning.
- **A bare name two classes share** (simdjson): `alpha::parser` and
  `beta::parser` are keyed in `struct_definitions` by their scoped names,
  so the bare name `parser` is no key and both are reported. Repro:
  `packages/simdjson/repro/records-scoped-name-warning/`.

Comparing a canonical spelling (from the compiler, as above) against the
metadata's keys, scoped key first, would cover all of these.

## Checked here

- boostmultiprecision 1.92.0: all 10 records entries (9 aliases, 1 template-id).
- eigen 5.0.1: 4 of 10 `records` entries, all false: the `Map<…,
  Eigen::Stride<0, 0>>` and `Ref<…, Eigen::OuterStride<-1>>` entries, while
  `struct_definitions` has `Map<Eigen::Matrix<double, -1, -1, 0, -1, -1>, 0,
  Eigen::Stride<0, 0> >` and the other three. The recipe already builds with
  `-fno-use-ctor-homing`, so the advice cannot help; the Map constructors
  the forced unit then defines work (`test_deep.jl`, "Map"). Filed
  concurrently as `packages/eigen/GENERATOR-records-nested-template-spelling.md`,
  merged here.
- simdjson: 8 of 13 `records` entries (`simdjson::dom::parser`, …), while
  `struct_definitions` has `simdjson::dom::parser`. Repro above.
- 2026-12-13, simdjson at `f08cb03e`: fixed (`a1c43165`). `packages/simdjson/repro/records-scoped-name-warning/` rerun builds with no "still have no definition" line (keys `alpha::parser`, `beta::parser`); simdjson's cold rebuild prints none for its 13 entries, and `test_deep.jl` checks `_invisible_records` with the compiler's answers (`replibuild_records.json`) as empty.
- 2026-12-13, eigen at `f08cb03e`: fixed (`a1c43165`). `packages/eigen/repro/records-nested-template-spelling/` rerun builds with no "still have no definition" line, and eigen's cold sweep prints none for its four Map/Ref entries; the recipe comment now points here.
