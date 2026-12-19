# Generator bug: a record whose base or member is a template instantiated on a `const` type cannot cross by value; the classifier drops the `const` from the name before looking it up

> **STATUS:** FIXED in RepliBuild.jl `925c499a` "Keep a const inside template
> arguments when the SysV classifier reads a name" (in `main` at `f08cb03e`).
> Verified 2026-12-13: the repro rerun on a scratch copy prints `OK` for
> `make_view`, `view_size` (2) and `view_first` (2.5); eigen's cold sweep
> wrapper has no "is neither a scalar the classifier knows" trap left, and
> `adjoint()` / `LLT::matrixL()` return their views (holding &A and the LLT's
> matrix, as C++), now `@test` in `test_deep.jl`.
> **PACKAGE:** eigen 5.0.1 (`bc3b3987`)
> **STAGE:** wrap (SysV classification of a by-value record, `src/IRGen/ir_gen/SysVRecordABI.jl`)
> **BLOCKS:** in eigen, 35 functions become ABI Safety Traps. Among them
> `MatrixBase<MatrixXd>::adjoint()` (returns `Transpose<const MatrixXd>`),
> `LLT<MatrixXd>::matrixL()` and `matrixU()` (return `TriangularView<const MatrixXd, Lower/Upper>`),
> `cwiseAbs()` and `cwiseInverse()` (return `CwiseUnaryOp<op, const VectorXd>`),
> `array()` (returns `ArrayWrapper<const VectorXd>`), and products with a
> triangular view. Every one of these Eigen expression types carries
> `const M` as a template argument of itself or of its base.
> **HUB PIN:** none. The recipe is not bent around it, and `test_deep.jl`
> marks `adjoint()` and `matrixL()` `@test_broken` with a pointer here.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

A record crossed by value, where the spelling of a base class or of a member
type has `const` inside a template argument list:

```cpp
template <class T> struct View : ViewBase<const T> { Ptr<const T> data; long n; };
View<double> make_view(const double* p, long n);
```

`_sysv_type_leaves!` normalizes each member and base type with
`_sysv_norm` (`SysVRecordABI.jl:126-127`):

```julia
_sysv_norm(t::AbstractString) = String(strip(replace(
    replace(String(t), r"\b(?:const|volatile|restrict|_Atomic)\b" => ""), r"\s+" => " ")))
```

The regex takes out every `const` in the whole spelling, so the ones inside
`<…>` go too. `Ptr<const double>` becomes `Ptr< double>`. That name is not a
key of the metadata's records (DWARF names it `Ptr<const double>`), so the
lookup at `SysVRecordABI.jl:243` (`_table_entry(t, structs)`) misses. The leaf
falls through to `unknown(...)` at `:267`, and the generator emits a trap.
Stripping a qualifier at the top of a member type is right. Stripping one
inside a template argument renames the type.

## Symptom

Minimal repro (`repro/const-template-arg-record-by-value/`, library removed,
built with `-fstandalone-debug`):

```
ERR  make_view => ABI Safety Trap: cannot call 'cq_make_view' (cq::make_view(double const*, long)). It returns `View<double>` by value, whose SysV class cannot be read from DWARF (View<double>.data: `Ptr< double>` is neither a scalar the classifier knows nor a record in the metadata), so no thunk could call it. …
ERR  view_size => …  (takes View<double> by value: same trap)
```

and the metadata does have the record: `struct_definitions` keys are
`["Ptr<const double>", "View<double>", "ViewBase<const double>"]`.

In eigen (`julia/Eigen.jl`):

```
Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_1_minus1_minus1_adjoint: ABI Safety Trap … It returns
`const Transpose<const Eigen::Matrix<double, -1, -1, 1, -1, -1> >` by value, whose SysV class cannot be read
from DWARF (Transpose<…>'s base `TransposeImpl<const Eigen::Matrix<double, -1, -1, 1, -1, -1>, Eigen::Dense>`:
`TransposeImpl< Eigen::Matrix<double, -1, -1, 1, -1, -1>, Eigen::Dense>` is neither a scalar the classifier
knows nor a record in the metadata) …
```

`TransposeImpl<const Eigen::Matrix<double, -1, -1, 1, -1, -1>, Eigen::Dense>`
is in `struct_definitions` (an empty CRTP base, byte_size 1).

All 35 "is neither a scalar the classifier knows nor a record in the metadata"
traps in the eigen wrapper are this one cause. Grouped by the base the
classifier failed to find:

| record returned | its base, as looked up | traps |
|:--|:--|--:|
| `TriangularView<const M, Mode>` | `TriangularViewImpl< M, Mode, Dense>` | 14 |
| `Transpose<const M>` | `TransposeImpl< M, Dense>` | 9 |
| `CwiseUnaryOp<op, const V>` | `CwiseUnaryOpImpl<op, V, Dense>` | 5 |
| `Product<M, TriangularView<const M,…>>` / `Product<Transpose<const …>,…>` | `ProductImpl<…TriangularView< M…>` | 3 |
| `Solve<…Transpose<const …>…>` | `SolveImpl<…>` | 2 |
| `ArrayWrapper<const V>` | `ArrayBase<ArrayWrapper< V>>` | 2 |

## Why this is not a TOML mistake

There is no recipe key for a record's ABI class. The types are the library's
own, and the DWARF describes them completely.

## Checked here

- eigen 5.0.1: 35 functions trapped, listed above. `LLT::matrixL()` and
  `MatrixXd::adjoint()` are in `test_deep.jl` as `@test_broken`.
- 2026-12-13, eigen at `f08cb03e`: fixed (above); 0 of the 35 traps remain.
