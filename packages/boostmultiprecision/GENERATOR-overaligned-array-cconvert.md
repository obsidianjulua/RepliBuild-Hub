# Runtime regression: once a record is declared `@over_aligned`, Base's `reinterpret` of a Julia array of it fails (`unsafe_convert(::Type{Ptr{UInt8}}, ::Checked{T, MemoryRef{T}})`)

> **STATUS:** OPEN (filed 2026-12-13)
> **PACKAGE:** boostmultiprecision 1.92.0 (`ce3db86f`), wrapper
> `packages/boostmultiprecision/julia/Boostmultiprecision.jl` generated on 2026-12-13
> **STAGE:** runtime: `RepliBuild.AlignedRecords.@over_aligned`, which every
> generated wrapper writes once for each such record
> **KIND:** defect, and a regression on this package. `6d5c6b96` (2026-12-11)
> started declaring records that C aligns to exactly 16 and whose Julia struct
> is aligned less, and so it declares 34 of this package's records (0 in the
> 2026-12-11 wrapper). The method behind it came in with `ec434890`
> (2026-12-10).
> **BLOCKS:** any Julia code that reads such a record's bytes through
> `reinterpret` of an array: `collect(reinterpret(UInt8, [x]))`,
> `reinterpret(UInt8, v)` for a `Vector` of them, and everything Base
> routes through `cconvert(Ptr{S}, parent)` for a reinterpreted array. Here it
> is every byte-level check in `test_deep.jl`: `int256_t` limbs (2^200, 50!),
> the `cpp_bin_float_50` mantissa (sqrt(2) to 50 digits), and the bytes
> compared with C++'s. No library call is involved.
> **HUB PIN:** none. The test helper `bytes(x)` is left as it is, and the
> checks that use it are `@test_broken` with this report. The values are
> checked a second way through the library's own `str()`, which was restored
> to the recipe today.
> **ENGINE AT:** RepliBuild.jl `f08cb03e` (read only)

## Triggered by

A C or C++ record aligned to 16 whose Julia struct is aligned less: a byte
blob, `alignas(16)` over `unsigned char[N]`, a record with an `unsigned
__int128` in a union (Boost.Multiprecision's `cpp_int_backend`), or doubles
under `alignas(16)`. The wrapper declares it
`RepliBuild.AlignedRecords.@over_aligned T 16`. Any library with such a
record hits this.

## Symptom

```
julia> collect(reinterpret(UInt8, [make(:int256, -5.0)[]]))
MethodError: no method matching unsafe_convert(::Type{Ptr{UInt8}}, ::RepliBuild.AlignedRecords.Checked{…cpp_int_backend_256UL_256UL…, MemoryRef{…}})
```

`test_deep.jl` at `f08cb03e` (today's sweep): 13 errors of this kind in
"Making a value", "Numeric correctness" and "__int128".

## Minimal reproduction (library removed)

`repro/overaligned-array-cconvert/`:

- `runtime_only.jl`: the engine's macro alone, with no library and no build:

  ```
  Plain (not declared)       collect(reinterpret(UInt8, [v]))[1:4] => UInt8[0x01, 0x02, 0x03, 0x04]
  Rec16 (@over_aligned 16)   collect(reinterpret(UInt8, [v]))[1:4] => MethodError: no method matching unsafe_convert(::Type{Ptr{UInt8}}, ::RepliBuild.AlignedRecords.Checked{Rec16, MemoryRef{Rec16}})
  ```

- `run.jl` with `src/al.h`, `src/al.cpp` and `replibuild.toml`: a library
  with `struct alignas(16) Big { unsigned char b[32]; }`, built and wrapped.
  Output is in `expected-output.txt`.

## Why this is not a TOML mistake

Nothing in the recipe concerns alignment. The declaration is the
generator's (`Wrapper._over_aligned_chunk`), and the failing call is Base's.

## Pipeline stage (read only)

- `src/Runtime/AlignedRecords.jl:212-236` `@over_aligned`. Line 226 defines
  `Base.cconvert(::Type{Ptr{T}}, x::Array) = Checked{T}(Base.cconvert(Ptr{Cvoid}, x))`.
  The `Checked{T}` it returns converts only to `Ptr{T}` or `Ref{T}` (`:164-167`).
- Base's `cconvert(::Type{Ptr{S}}, a::ReinterpretArray{S,N,T})` asks
  `cconvert(Ptr{T}, a.parent)` of the parent array and then
  `unsafe_convert(Ptr{S}, …)` of the result. With `S = UInt8` and
  `T = Rec16`, that is `unsafe_convert(Ptr{UInt8}, ::Checked{Rec16})`, and
  there is no such method.
- `src/Wrapper/Utils.jl:2950` `_over_aligned_chunk` decides which records are
  declared. Since `6d5c6b96` this includes the 16-aligned ones whose Julia
  struct is aligned less, which was the change that reached this package.

## What would settle it (not done; engine is read-only from the Hub)

Make `Checked{T}` convert to any pointer type, checking the address against
`alignment(T)` first. Alternatively, define the `Array`/`Memory` methods only
for `Ptr{T}` positions a wrapper itself generates (its own `ccall`s), and not
as a global `cconvert` method that Base's generic code also reaches.

## Checked here

- boostmultiprecision 1.92.0 at `f08cb03e`: 34 records declared
  `@over_aligned … 16`. Every `reinterpret(UInt8, [x])` of `int256_t`,
  `int128_t` and the `cpp_bin_float_50` mantissa fails, and the helper
  `bytes()` in `test_deep.jl` does too.
- Library-free: `repro/overaligned-array-cconvert/` (see above).
