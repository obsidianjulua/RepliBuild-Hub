# Generator bug: a function template returning a vector type (`double __vector(4)`) is named `_vector` with no class

> **STATUS:** FIXED in RepliBuild.jl `8326154b` "Step over a vector type's
> `__vector(N)` when finding a function's own parameters" (in `main` at
> `f08cb03e`). Verified 2026-12-13 on eigen's cold-sweep wrapper: no
> `function _vector(`; the packet functions have their own names
> (`Eigen_internal_pset1_double_vector_2`, `…_vector_4`). Each is still the
> unclassified SIMD-by-value trap (224 functions now carry it, against 42
> deduplicated on 12-11). The repro rerun on a scratch copy names each
> function itself: `vx_splat_double_vector_2`, `vx_twice_double_vector_2`,
> `vx_first`.
> **PACKAGE:** eigen 5.0.1 (`bc3b3987`), built with `-mavx`
> **STAGE:** build (function rows from demangled names, `src/Builder/Compiler.jl`)
> **BLOCKS:** in eigen, 29 functions are one Julia function `_vector`, and
> none has its namespace or class. All are `Eigen::internal` packet math
> (`pset1<Packet4d>`, `pmul<Packet2d>`, `pgather`, `evaluator<…>::packet<32,
> Packet4d>`, …). That is not the API a user calls, so nothing on the
> package's chosen surface is lost. Overloads that collide under the one name
> are dropped by the wrap's dedup.
> **HUB PIN:** none.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

A function template whose return type is a GCC/clang vector type. Itanium
mangles a function template's return type, so the demangler prints it first,
and a vector type prints with parentheses:

```
double __vector(2) vx::splat<double __vector(2)>(double)
```

The function row's `name` is `extract_function_name` (`Compiler.jl:14940`)
of `_name_prefix` (`:14775`), which ends the prefix at the first top-level `(`
(`_param_list_paren`). That `(` is the one in `__vector(2)`. So the name is
`__vector`, the class is empty, and `_strip_return_type` never sees the real
name. The row says `"name": "__vector", "class": ""`. The wrapper then names
the function `_vector`, from the `__vector` row.

## Symptom

`repro/vector-return-template-name/` (library removed; `instantiate = ["vx::splat<vx::v2d>", "vx::twice<vx::v2d>"]`):

```
vx_first                 <= vx::first(double __vector(2) const&)
_vector                  <= double __vector(2) vx::splat<double __vector(2)>(double)
_vector                  <= double __vector(2) vx::twice<double __vector(2)>(double __vector(2) const&)

metadata name='__vector' class=''  <= double __vector(2) vx::splat<double __vector(2)>(double)
metadata name='__vector' class=''  <= double __vector(2) vx::twice<double __vector(2)>(double __vector(2) const&)
```

`vx::first` takes a vector and returns a scalar, and is named correctly. Only
a vector in return position, which the demangler prints first, confuses the
split.

eigen: `grep -c '^function _vector(' julia/Eigen.jl` → 29. For example
`Wrapper for \`double __vector(4) Eigen::internal::pset1<double __vector(4)>(…)\``.

## Why this is not a TOML mistake

The functions are the library's own instantiations, and the name comes from
the demangler's spelling. `[wrap.rename]` could rename a symbol, but the
cause is upstream of it: the row's class is also wrong.

## Checked here

- eigen 5.0.1 `-mavx`: 29 `Eigen::internal` functions returning `Packet2d` /
  `Packet4d` (`double __vector(2)`, `double __vector(4)`).
- 2026-12-13, eigen at `f08cb03e`: fixed (above).
