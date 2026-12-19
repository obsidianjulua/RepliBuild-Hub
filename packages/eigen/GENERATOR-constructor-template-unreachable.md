# Generator gap: a constructor template has no route into the build; the forced unit skips it and `[types] instantiate` refuses it

> **STATUS:** OPEN. Re-checked 2026-12-13 at RepliBuild.jl `f08cb03e`: the
> repro rerun on a scratch copy still gives `functions: [:ct_Box_get]`, no
> constructor for `ct::Box`, and the instantiate entry still stops the build
> ("is a constructor, which has no address"). eigen's `test_deep.jl` keeps
> `Ref<const MatrixXd>` from a matrix `@test_broken` (cold sweep 2026-12-13).
> **PACKAGE:** eigen 5.0.1 (`bc3b3987`)
> **STAGE:** build (forced inline constructors, `[types] instantiate`)
> **BLOCKS:** in eigen, no `Eigen::Ref<const MatrixXd>` or `Ref<MatrixXd>` can
> be made from a matrix. Their converting constructors are templates
> (`Ref(const DenseBase<Derived>&)`, `Ref(PlainObjectBase<Derived>&)`). Nor can
> an expression be made into a matrix by `Matrix(const EigenBase<Other>&)`,
> also a template. The wrapper has the constructors the library's own code
> happened to instantiate (for example `Ref<MatrixXd>` from
> `Map<MatrixXd, 0, Stride<-1,0>>`, and `MatrixXd` from a handful of internal
> products) and nothing a recipe can add.
> **HUB PIN:** none. `test_deep.jl` marks "a `Ref<const MatrixXd>` made from a
> `MatrixXd`" as `@test_broken` with a pointer here. Expressions are made into
> matrices with `DenseBase<Xpr>::eval()`, which is an ordinary member and
> listed in `[types] instantiate`, so that path is the library's own
> API, not a workaround.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

```cpp
struct Box {
    double v;
    template <class T> explicit Box(const T& x) : v(double(x) * 2) {}
    double get() const { return v; }
};
```

## Symptom

`repro/constructor-template-unreachable/` (library removed):

```
functions: [:ct_Box_get]
a constructor for ct::Box: false
with_instantiate: [types] instantiate: 1 entry cannot be emitted:
  ct::Box::Box<int>(const int&): is a constructor, which has no address: the build defines a class's inline constructors itself once the class is in the debug info ([types] records makes a class no source uses visible)
```

The two halves:

- The forced unit plans only the constructors a record's DWARF declares, and
  skips a template one: `skip(name, sym, "a constructor template")`
  (`src/Builder/Compiler.jl:3833`). A specialization nobody instantiated is not
  declared in the DWARF at all.
- `[types] instantiate` takes an address, and a constructor has none, so the
  entry is refused (`Compiler.jl:3179-3181`, `_instance_row_error`). The
  advice ("the build defines a class's inline constructors itself") does not
  hold for a constructor template, as the first half shows.

So no recipe line can produce one.

## Why this is not a TOML mistake

The documented keys were tried. `records` makes the class visible.
`instantiate` names the specialization and is refused. `templates` does not
apply: the class is not a template.

## What would settle it (not done; engine is read-only from the Hub)

The forced unit already writes a placement-new per constructor it defines. An
`instantiate` entry that names a constructor could become such a row (`new (p)
ct::Box(std::declval<const int&>())`, or a `replibuild_force` helper that
takes the constructor's parameter types), instead of an address.

## Checked here

- eigen 5.0.1: `Ref<const Matrix<double,-1,-1>, 0, OuterStride<-1>>` and
  `Ref<Matrix<double,-1,-1>, 0, OuterStride<-1>>`. Their only wrapped
  constructors are the copy constructor and two the library instantiated for
  its own use. `Matrix<double,-1,-1>(const EigenBase<…>&)` exists only for the
  expressions Eigen's own decompositions build.
- tomlplusplus 3.5.1: `template <typename... Args> explicit value(Args&&...)`,
  so no `value<T>` can be made from a `T`
  (`MethodError: no method matching _rb_new_value_long(::Int64)`, scratch).
  Not reduced again.
  - 2026-12-13, at `f08cb03e`: still OPEN for tomlplusplus. On the package's
    own wrapper (now written) `Managedvalue_long(Int64(5))` is still
    `MethodError: no method matching _rb_new_value_long(::Int64)`.
- re2 2026-12-08 (RepliBuild `f08cb03e`): `RE2::Arg::Arg<T>(T*)`, the
  constructor every capture of `FullMatchN`/`PartialMatchN` is made with.
  `instantiate = ["re2::RE2::Arg::Arg<int>(int*)"]` stops the build with
  "is a constructor, which has no address"; the wrapper has only
  `Arg()` and `Arg(nullptr)`. See packages/re2/FINDINGS.md.
- 2026-12-13, eigen at `f08cb03e`: still open (above).
