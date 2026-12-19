# Wrapper defect: the refusal of a C++ function with `long double` by value blames a missing record layout and advises flags that cannot help

> **STATUS:** FIXED in RepliBuild.jl `ad464f47` ("Say what is true when a C++
> function crosses a long double by value"). Verified 2026-12-13 at `f08cb03e`:
> `Imath_3_2_Math_long_double_sqrt(2.0)` is still refused, and its text no
> longer names `-fstandalone-debug` (`test_deep.jl`, `@test` now).
> Library-free repro: see Checked here.
> **PACKAGE:** imath 3.2.3 (`5f27ba2`); the repro alone, library removed
> **STAGE:** wrap (`GeneratorCpp`, the MLIR-dispatch trap text)
> **KIND:** defect in the message only. Refusing the call is right and
> documented (`docs/src/calling.md`, "long double"); the reason given is not.
> **BLOCKS:** nothing more than the refusal itself. A reader of the trap is
> sent to `-fstandalone-debug` / `-Xclang -fno-use-ctor-homing`, which the
> recipe may already set (Imath's does) and which cannot change a scalar.
> The manual's remedy for `long double` (a `[wrap.macros]` entry through
> `double`) is not mentioned.
> **HUB PIN:** `test_deep.jl` "long double by value is refused"
> (`@test_broken`); `repro/long-double-trap-text/run.jl`.
> **ENGINE AT:** RepliBuild.jl `445401b` (read only)

## Triggered by

Any C++-wrapped function (`[wrap] language = "cpp"`) that takes or returns
`long double` by value. In Imath: `Imath::Math<long double>::sqrt` (from
`[types] templates = ["Imath::Math<long double>"]` + `instantiate`).

## Symptom

`repro/long-double-trap-text/` (`long double ld_half(long double x)` in a
`.cpp`, built with `-fstandalone-debug`):

```
ld_plain(3.0) = 1.5
ABI Safety Trap: cannot call 'ld_half' (ld_half(long double)). It takes `long double` by value; returns `long double` by value, and that record's layout is not in this library's DWARF, so no call could pass it correctly. A type only declared here (header-only, constructor homing) is recovered by building with `-Xclang -fno-use-ctor-homing` or `-fstandalone-debug` in [compile] flags; otherwise keep the function out with [wrap] exclude_symbols.
```

The manual's example of the same refusal (calling.md, "long double") reads
"It takes `long double` x by value and returns `long double`. …".

## Engine

- `src/Wrapper/Cpp/GeneratorCpp.jl:6543-6551`: every `crossings.layout_trap`
  gets the "that record's layout is not in this library's DWARF … A type only
  declared here … `-fstandalone-debug`" sentence. `long double` reaches it as
  a `layout_trap` from `FunctionGen.thunk_crossings`, although it is not a
  record.

Related, not the same: RepliBuild.jl CLAUDE.md, "The refusal for a toolchain
record with no layout advises `-fstandalone-debug` when the library is
already built with it" (records with no layout; this is a scalar).

## Checked here

- imath 3.2.3: `Imath_3_2_Math_long_double_sqrt`.
- boostmultiprecision 1.92.0: the same wrong text for `__float128` by value
  as a scalar ("that record's layout is not in this library's DWARF…
  -fstandalone-debug"); the missing carrier itself is
  `packages/boostmultiprecision/GENERATOR-float128-by-value.md`.
- 2026-12-13, yamlcpp at `f08cb03e`: the refusal of `YAML_FpToString_abi_cxx11` now reads "take or return `long double` by value ... Julia has no type for `long double`" (`ad464f47`); the text is right for yamlcpp.
- 2026-12-13, imath at `f08cb03e`: fixed. Repro rerun: the refusal reads "It takes `long double` x by value and returns `long double` by value. Julia has no type for `long double` …", with no `-fstandalone-debug`. The same holds for `Imath_3_2_Math_long_double_sqrt`.
- 2026-12-13, boostmultiprecision at `f08cb03e`: fixed for the scalar text. `repro/float128-by-value/` now reads "It takes `__float128` x by value … Julia has no type for `__float128`". The carrier is still missing: `packages/boostmultiprecision/GENERATOR-float128-by-value.md` stays OPEN.
