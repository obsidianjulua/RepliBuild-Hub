# Generator gap: `__float128` by value has no carrier, alone or as a record's only member

> **STATUS:** OPEN. Re-checked 2026-12-13 at `f08cb03e` by rerunning the repro
> in scratch. The carrier is still missing: `q_twice`, `q_make` and `q_add`
> are refusals, and the package's 21 `__float128`/`long double` functions are
> too. The wrong text for the scalar case is fixed by `ad464f47`. It now
> reads "It takes `__float128` x by value … Julia has no type for
> `__float128`". The record case still says "whose SysV class cannot be read
> from DWARF".
> **PACKAGE:** boostmultiprecision 1.92.0 (`ce3db86f`), wrapper
> `packages/boostmultiprecision/julia/Boostmultiprecision.jl`
> **STAGE:** wrap (scalar type map; SysV record classification → `thunk_crossings`)
> **KIND:** unbuilt (no type, no thunk carrier), plus a wrong refusal text
> **BLOCKS:** every `boost::multiprecision::float128` operation that returns a
> value: `sqrt`, `exp`, `log`, `abs`, `pow`, `+ - * /` (9 functions, each
> returns `number<float128_backend>` by value), `convert_to<__float128>()`, and
> the two `float128_procs` helpers that take `__float128` by value. `float128`
> is handle-only from Julia: `assign<double>` in, `convert_to<double>()` out.
> **HUB PIN:** none. The recipe keeps the entries; test_deep.jl marks the calls
> `@test_broken` with a pointer here.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

`__float128` (GCC/clang's IEEE binary128 on x86-64) crossing by value, as the
scalar or as the only member of a record:

```cpp
inline __float128 twice(__float128 x) { return x + x; }
struct Box { __float128 v; };                       // 16 bytes, align 16, trivially copyable
inline Box make(double d) { return Box{(__float128)d}; }
inline Box add(Box a, Box b) { return Box{a.v + b.v}; }
```

What the C++ side does is settled: clang lowers both the scalar and the
one-member record to LLVM's `fp128`, one XMM register (SysV class SSE+SSEUP):

```
define linkonce_odr dso_local noundef fp128 @_ZN1q5twiceEg(fp128 noundef %0)
define linkonce_odr dso_local fp128 @_ZN1q4makeEd(double noundef %0)
define linkonce_odr dso_local fp128 @_ZN1q3addENS_3BoxES0_(fp128 %0, fp128 %1)
```

Julia has no `Float128`, so `ccall` cannot carry it. A thunk could, exactly
as the `long double` ledger entry (engine `CLAUDE.md`, "`long double` by value
is a trap on every tier") designs for `x86_fp80`: cross a 16-byte carrier
(`NTuple{16, UInt8}`), the thunk loads/stores `fp128` from the slot, and the
Julia side converts explicitly (to `BigFloat`, or bit-exact through a Julia
binary128 type). Nothing of that exists for `fp128`.

## Symptom

`repro/float128-by-value/run.jl` (`expected-output.txt`):

```
Box: fields (:v,) (NTuple{16, UInt8},), sizeof 16
q_to_double(Ref(Box())) = 0.0
q_twice: ABI Safety Trap: cannot call 'q_twice' (q::twice(__float128)). It takes `__float128` by value; returns `__float128` by value, and that record's layout is not in this library's DWARF, so no call could pass it correctly. A type only declared here (header-only, constructor homing) is recovered by building with `-Xclang -fno-use-ctor-homing` or `-fstandalone-debug` in [compile] flags; otherwise keep the function out with [wrap] exclude_symbols.
q_make: ABI Safety Trap: cannot call 'q_make' (q::make(double)). It returns `Box` by value, whose SysV class cannot be read from DWARF (Box.v: `__float128` is neither a scalar the classifier knows nor a record in the metadata), so no thunk could call it. …
q_add: ABI Safety Trap: cannot call 'q_add' (q::add(q::Box, q::Box)). It takes `Box` by value, whose SysV class cannot be read from DWARF (Box.v: `__float128` is …
```

Two problems, one mechanism:

1. **Unbuilt:** no carrier for `fp128`. The scalar's metadata `julia_type` is
   the `Any` sentinel; the record has a layout (`v::NTuple{16, UInt8}`) but no
   SysV class.
2. **Wrong text for the scalar:** `q_twice` is told "that record's layout is
   not in this library's DWARF" and to add `-fstandalone-debug`, which the
   recipe already has and which cannot help: `__float128` is a base type, not
   a record. The record case's text (`neither a scalar the classifier
   knows`) is accurate.

On Boost.Multiprecision (the recipe as it stands in this package) the same
texts, e.g.:

```
ABI Safety Trap: cannot call 'mp_sqrt' (… sqrt<float128_backend>(number<float128_backend, (expression_template_option)0> const&)). It returns `number<boost::multiprecision::backends::float128_backend, (boost::multiprecision::expression_template_option)0>` by value, whose SysV class cannot be read from DWARF (float128_backend.m_value: `__float128` is neither a scalar the classifier knows nor a record in the metadata), so no thunk could call it. …
```

## Where (read only)

- `src/IRGen/ir_gen/FunctionGen.jl:76` `by_value_crossing`: `__float128` is
  neither `_table_entry` `:direct` nor a record, and falls to
  `return (:opaque, nothing)` (line 107), which `thunk_crossings` reports as a
  missing record layout; `src/Wrapper/Cpp/GeneratorCpp.jl:6546` writes the
  constructor-homing advice for it.
- `src/IRGen/ir_gen/SysVRecordABI.jl:267`: `_sysv_scalar` /
  `_sysv_julia_scalar` know `long double` (`:x87`) and `_Float16`, not
  `__float128`; a record holding one is `unknown(...)`.
- `src/IRGen/ir_gen/TypeUtils.jl:149-163`: the MLIR scalar map has `f80`/`f128`
  for `long double` and `f16`, nothing for `__float128` (LLVM's `fp128`).
- `src/Builder/Compiler.jl:8789-8805` (`"long double" => "NTuple{2, UInt64}"`,
  `"__int128" => "Int128"`): no `__float128` row, so the metadata says `Any`.

## What would close it

The `long double` ledger design applied to `fp128`, which is the simpler of
the two (SSE class, no x87 stack): a 16-byte carrier through Tier 2, the
SysV leaf `__float128 => (:sse128, 16, 16)` merged like the `:vec16` leaf, and
explicit Julia conversions. Until then the scalar's refusal should name the
type ("`__float128` has no Julia type"), not constructor homing.

## Checked here

- boostmultiprecision 1.92.0: 9 `number<float128_backend>` returns, 1
  `__float128` return (`convert_to<__float128>`), 2 functions taking
  `__float128` (`float128_procs::ldexp`, `nextafter`). By reference it works:
  `assign<__float128>(const __float128&)` takes a `Ptr{Cvoid}` (the
  `Ref{Any}` rule), and every member taking `const number<float128_backend>&`
  is bound.
