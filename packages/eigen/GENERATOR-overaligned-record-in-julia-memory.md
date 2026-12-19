# Generator gap: a record aligned above 16 bytes is held in Julia memory aligned to 16, and the library's aligned loads fault on it

> **STATUS:** FIXED in RepliBuild.jl `ec434890` "Over-aligned records: Ref
> storage at their alignment, misplaced addresses refused" (with `6d5c6b96`,
> `77ea5983`, `491b0fc3`; in `main` at `f08cb03e`). Verified 2026-12-13: the
> repro rerun on a scratch copy gives `Ref{V8}` addresses `Dict(0 => 2000)`
> and `v8_sum` 16.0. In eigen (cold sweep) 400 of 400 `Ref`s of a Matrix4f are
> 0 mod 32, `sum` on one is 14 as C++, and a Matrix4f at 16 mod 32 is an
> ArgumentError before the library runs. `Base.datatype_alignment` stays 4/8
> (Julia cannot align a type above 16); the two `test_deep.jl` checks that
> asked for it were replaced by checks of the `AlignedRef` storage.
> **PACKAGE:** eigen 5.0.1 (`bc3b3987`), built with `-mavx`
> **STAGE:** wrap (the Julia struct a record becomes; `pointer_arg` for a `Ref`)
> **BLOCKS:** in eigen, every function of `Matrix4f`, `Vector4d` and
> `Matrix2d` that is called on an object Julia holds. These types are 32-byte
> aligned under AVX (`EIGEN_MAX_STATIC_ALIGN_BYTES=32`). A `Ref(m)` or a value a
> wrapper returned sits at an address that is 0 or 16 mod 32, about half and
> half. At 16, `DenseBase<Matrix4f>::sum()` segfaults in `pload<Packet8f>`
> (`vmovaps ymm`).
> **HUB PIN:** none. `test_deep.jl` uses memory from `aligned_alloc(32, …)`
> for its fixed-size work, which is how the library has to be used from
> Julia today. It also marks `Base.datatype_alignment(Matrix4f) >= 32` as
> `@test_broken` with a pointer here, and shows the fault in a child process.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

`struct alignas(32) V8 { float v[8]; };`, or any record whose DWARF alignment
is above 16, taken by reference or as a method's object, by a library that
uses aligned 256-bit loads or stores on it. The C++ ABI lets it.

## Symptom

The wrapper's struct for such a record is a plain Julia struct of its fields,
so its Julia alignment is its fields' (`NTuple{8, Float32}`: 4). Julia's
allocator places a 32-byte or 64-byte object 16-aligned. `pointer_arg` passes a
`RefValue`'s address as it is (`src/IRGen/JITManager.jl:615-618`), and so does
a method's `this::Any`. Nothing checks or fixes the alignment. The functions
are not refused either: the ledger's over-alignment rule (CLAUDE.md, "Open
problems", "Over-aligned records") covers by-value crossings and return
buffers, and every call here passes the record by address.

Minimal repro (`repro/overaligned-record-in-julia-memory/`, library removed;
`v8_sum` does one `vmovaps ymm`, as Eigen's `pload<Packet8f>` does):

```
C++ alignof(V8) = 32; Julia sizeof = 32, datatype_alignment = 4
Ref{V8} address mod 32 over 2000 allocations: Dict(16 => 1023, 0 => 977)
v8_sum on a 32-aligned Ref => 16.0
v8_sum on a Ref at 16 mod 32 ...
[746634] signal 11 (128): Segmentation fault
v8_sum at …/oa.cpp:8
oa_v8_sum at …/julia/Oarepro.jl:298
```

eigen (an exploratory run on the wrapper; `test_deep.jl` repeats the fault in a child process, calling the library's `DenseBase<Matrix4f>::sum()` on a Matrix4f at 16 mod 32):

```
signal 11 (128): Segmentation fault
pload<__attribute__((__vector_size__(8 * sizeof(float)))) float> at …/Eigen/src/Core/arch/AVX/PacketMath.h:1476 [inlined]
…
sum at …/Eigen/src/Core/Redux.h:490
invoke_aot_ptr at …/RepliBuild.jl/src/IRGen/JITManager.jl:1195
Eigen_DenseBase_Eigen_Matrix_float_4_4_0_4_4_sum at …/julia/Eigen.jl
```

This was on a `Ref(G)`, where `G` is the `Matrix4f` that
`DenseBase<Product<Matrix4f,Matrix4f>>::eval()` returned by value. The same
call passes when Julia happens to put `Ref(G)` at 0 mod 32. Run twice, it
crashed once and passed once.

What does work:
- a `Matrix4f` returned by value is correct (`(F*F).eval()`: `G(0,3) = 10`,
  sum `14`, as C++), because the thunk's return slot is aligned;
- every call on memory from `aligned_alloc(32, …)`.

## Why this is not a TOML mistake

Building Eigen without AVX (no `-mavx`) brings the alignment to 16, which
Julia's allocator happens to meet. That changes the library to avoid the
mechanism, and the same record with `alignas(32)` in any other library has no
such flag. There is no key for a record's alignment.

## What would settle it (not done; engine is read-only from the Hub)

The record's alignment is already in the metadata (`_c_record_align`).
Either the struct is emitted so that Julia aligns it (Julia has no `alignas`;
padding plus an aligned allocator would be needed), or `pointer_arg` copies an
under-aligned `Ref` into an aligned temporary and back around the call, or the
function becomes a refusal that names the alignment. Today it is none of
these.

## Checked here

- eigen 5.0.1 with `-mavx`: `Matrix<float,4,4>` (64 bytes, align 32) segfaults
  in `sum()` on a 16-mod-32 `Ref`. `Matrix<double,4,1>` and
  `Matrix<double,2,2>` (32 bytes, align 32) are the same shape (not
  separately crashed).
- 2026-12-13, eigen at `f08cb03e`: fixed (above).
