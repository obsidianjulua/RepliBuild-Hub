# Generator bug: a return type that is a typedef of `void` is taken for a record named after the typedef

> **STATUS:** FIXED in RepliBuild.jl `d8fe00b4` ("Read a typedef with no
> DW_AT_type as void"). Verified 2026-12-13 at `f08cb03e`. The repro was rerun
> in scratch and prints `store<int>: called` and `store_plain: called` (both
> were traps). In the package, `eval_convert_to(double*, int256 backend)`
> writes 2.0 (`test_deep.jl`, `@test` now).
> **PACKAGE:** boostmultiprecision 1.92.0 (`ce3db86f`), wrapper
> `packages/boostmultiprecision/julia/Boostmultiprecision.jl`
> **STAGE:** build (DWARF type resolution, `resolve_type`) → wrap (`thunk_crossings`)
> **KIND:** defect (a `void` function is refused as if it returned an unknown record)
> **BLOCKS:** 77 functions of this build, every one a `void` function spelled
> through SFINAE: `typename std::enable_if<cond, void>::type eval_convert_to(…)`,
> `eval_add`, `eval_multiply`, `eval_divide` … (Boost.Multiprecision's backend
> layer, which the instantiated API calls). None of the recipe's 168
> `[types] instantiate` entries returns one, so the API surface is not hit; the
> backend functions a user could call by reference are.
> **HUB PIN:** none.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

A function whose return type is a typedef of `void`, in DWARF a
`DW_TAG_typedef` with no `DW_AT_type`. The SFINAE idiom produces one on every
instantiation, and a plain `typedef void T;` does too:

```cpp
template <class T>
inline typename std::enable_if<std::is_integral<T>::value, void>::type store(T* p, T x) { *p = x; }
typedef void nothing;
inline nothing store_plain(int* p, int x) { *p = x; }
template <class T>   // control: the same idiom with a non-void type
inline typename std::enable_if<std::is_integral<T>::value, T>::type twice(T x) { return 2 * x; }
```

## Symptom

`repro/void-typedef-return/run.jl` (`expected-output.txt`):

```
twice<int>(21) = 42
store<int>: ABI Safety Trap: cannot call 'v_store_int' (std::enable_if<std::is_integral<int>::value, void>::type v::store<int>(int*, int)). It returns `type` by value, and that record's layout is not in this library's DWARF, so no call could pass it correctly. A type only declared here (header-only, constructor homing) is recovered by building with `-Xclang -fno-use-ctor-homing` or `-fstandalone-debug` in [compile] flags; otherwise keep the function out with [wrap] exclude_symbols.
store_plain: ABI Safety Trap: cannot call 'v_store_plain' (v::store_plain(int*, int)). It returns `nothing` by value, and that record's layout is not in this library's DWARF, …
```

The advice is wrong too: the build has `-fstandalone-debug`, and no flag can
give `void` a layout.

## Cause

`src/Builder/Compiler.jl:10842-10853` (`resolve_type`, the `typedef` branch):
a typedef with a target resolves to the target; one with **no** target
returns the typedef's own name:

```julia
else
    # If no target, return the typedef name itself
    return typedef_name == "" ? "unknown" : typedef_name
```

A typedef DIE without `DW_AT_type` is a typedef of `void`, exactly as the
same function already reads a pointer or qualifier DIE without one
(`kind == "pointer" && return "void*"`, lines 10870-10876). The metadata
then says `return_type.c_type = "type"`, `julia_type = "Any"`, and
`FunctionGen.by_value_crossing` (`src/IRGen/ir_gen/FunctionGen.jl:76`, falling
to `(:opaque, nothing)`) reports a missing record layout, worded by
`src/Wrapper/Cpp/GeneratorCpp.jl:6546`.

## Checked here

- boostmultiprecision 1.92.0: 77 functions returning `type` (all
  `enable_if<…, void>::type`), every one an ABI-trap stub. Counted from the
  wrapper's stub texts ("It returns `type` by value").
