# Generator gap: `[types] templates` cannot list a class template with a member that is ill-formed for the listed arguments

> **STATUS:** OPEN. Re-checked 2026-12-13 at RepliBuild.jl `f08cb03e`: no
> engine commit since `445401be` names this mechanism. The repro rerun on a
> scratch copy still stops on `static assertion failed due to requirement
> '2 == 3'` in `replibuild_templates.cpp`, and eigen's `test.jl` check of
> `template class Eigen::Matrix<double,-1,-1>;` is still `@test_broken`
> (cold sweep 2026-12-13).
> **PACKAGE:** eigen 5.0.1 (`bc3b3987`)
> **STAGE:** build (the templates unit, `replibuild_templates.cpp`)
> **BLOCKS:** listing any `Eigen::Matrix<…>` in `[types] templates`. The build
> stops on the generated unit; nothing is compiled.
> **HUB PIN:** none. The recipe lists the matrix types under `[types] records`
> and their members under `[types] instantiate`, which are the documented keys
> for "a class nothing uses" and "a member of a class template's instance"
> (`docs/src/header-only.md`). It does not list them under `templates`.
> `test.jl` writes the bare `template class Eigen::Matrix<double,-1,-1>;` unit
> with the engine's own `_write_template_tu` and marks it compiling `@test_broken`.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

A class template with a **non-template** member whose body is valid only for
some template arguments, typically a `static_assert` on the arguments:

```cpp
Vec(T x, T y, T z) { static_assert(N == 3, "only for 3-vectors"); ... }
```

`[types] templates` writes `template class T;` for each entry
(`src/Builder/Compiler.jl:2718`, `_write_template_tu`). An explicit
instantiation definition instantiates every non-template member of the class,
so that member's body is instantiated and fails. The odr-use block is checked
and dropped if it does not compile (`Compiler.jl:2800-2812`). The bare
`template class` lines are not checked, and there is no per-member fallback.

The same rule hits other shapes too. One is `std::vector<std::unique_ptr<int>>`,
whose copy constructor is instantiated and is ill-formed. Another is any
fixed-size math type with dimension-specific constructors or accessors (Eigen's
`Matrix(x, y, z)` and `Matrix(x, y, z, w)`).

## Symptom (eigen)

Recipe with `templates = ["Eigen::Matrix<double,-1,-1>", "Eigen::Matrix<double,-1,1>",
"Eigen::Matrix<double,3,3>", "Eigen::Matrix<double,3,1>", "Eigen::Matrix<double,4,1>",
"Eigen::Matrix<float,4,4>", …decompositions]`:

```
Eigen/src/Core/Matrix.h:371:46: error: static assertion failed due to requirement 'Eigen::Matrix<double, -1, -1, 0, -1, -1>::IsVectorAtCompileTime': THIS_METHOD_IS_ONLY_FOR_VECTORS_OF_A_SPECIFIC_SIZE
Eigen/src/Core/Matrix.h:380:46: error: static assertion failed due to requirement 'Eigen::Matrix<double, -1, -1, 0, -1, -1>::IsVectorAtCompileTime': THIS_METHOD_IS_ONLY_FOR_VECTORS_OF_A_SPECIFIC_SIZE
… (one pair per listed Matrix type)
10 errors generated.
Compilation failed for …/packages/eigen/.replibuild_cache/replibuild_templates.cpp (exit: 1)
```

The build stopped after 135 s, most of it the odr-use probe. Before that, the
odr-use block had already failed on `Eigen/src/Core/StlIterators.h:598`
(`excess elements in scalar initializer`) and been dropped with the
"Template odr-use forcing did not compile" warning. All six
`Eigen::Matrix` entries fail. All six decomposition entries (`LLT`,
`PartialPivLU`, `HouseholderQR`, `SelfAdjointEigenSolver`, `JacobiSVD`,
`EigenSolver` of `MatrixXd`) compile alone.

## Minimal reproduction (library removed)

`repro/class-template-member-static-assert/`:

```cpp
namespace fx {
template <class T, int N>
struct Vec {
    T v[N];
    Vec() : v{} {}
    Vec(T x, T y, T z) { static_assert(N == 3, "only for 3-vectors"); v[0] = x; v[1] = y; v[2] = z; }
    T get(int i) const { return v[i]; }
    void set(int i, T x) { v[i] = x; }
    int size() const { return N; }
};
}
```

```toml
[types]
template_headers = ["fixed.hpp"]
templates = ["fx::Vec<double,2>"]
```

```
$ julia --project=<RepliBuild.jl> run.jl
fixed.hpp:10:40: error: static assertion failed due to requirement '2 == 3': only for 3-vectors
replibuild_templates.cpp:4:20: note: in instantiation of member function 'fx::Vec<double, 2>::Vec' requested here
    4 | template class fx::Vec<double,2>;
BUILD FAILED: Compilation failed for …/replibuild_templates.cpp (exit: 1)
```

`get`, `set` and `size` are valid for `Vec<double,2>`, and so is the class.
Only one constructor is not, and it takes the whole build with it.

## What would settle it (not done here; engine is read-only from the Hub)

Either check the bare `template class` unit as the odr-use block already is,
and fall back to a per-member form (the `[types] instantiate` machinery already
takes each member's address and reports a refused row by name). Or document
that such a class goes under `records` plus `instantiate`, and refuse the
entry with that advice instead of a compiler error.

## Checked here

- eigen 5.0.1: `Eigen::Matrix<double,-1,-1>`, `<double,-1,1>`, `<double,3,3>`,
  `<double,3,1>`, `<double,4,1>`, `<float,4,4>`, all six refused by the compiler.
- simdjson: every `simdjson_result<T>` entry (`simdjson.h:4090:10: error: no
  viable conversion from returned value of type 'double' to function return
  type 'rvalue_conversion_type'`); 394 member rows of 69 specializations stay
  unbound, the entries are commented in the recipe. Repro:
  `packages/simdjson/repro/template-member-ill-formed/`.
- nlohmannjson 3.12.0: `iter_impl<nlohmann::json>` (`iter_impl.hpp:151:11:
  error: cannot initialize a member subobject of type 'pointer' … with an
  lvalue of type 'const pointer'`), the mutable iterator type; left out of
  the recipe with a comment. Not reduced again.
  - 2026-12-13, at `f08cb03e`: not re-tried (no engine commit since
    `445401be` names this mechanism); the entry stays out of the recipe and
    the wrap still reports `iter_impl<…json…>`'s inline constructor as "does
    not compile in the unit".
- boostmultiprecision 1.92.0: all ten `number<>` types (`number.hpp:726:21:
  error: static assertion failed … The modulus operation is only valid for
  integer types`). Repro: `packages/boostmultiprecision/repro/templates-all-members/`.
- 2026-12-13, boostmultiprecision at `f08cb03e`: still open. `repro/templates-all-members/`, rerun in scratch, gives `BUILD FAILED: Compilation failed for …/replibuild_templates.cpp` (`v %= o.v`: invalid operands, 'double' and 'const double'). The recipe still lists no `[types] templates`.
- 2026-12-13, eigen at `f08cb03e`: still open (above). simdjson's repro
  (`template-member-ill-formed/`) rerun: still "no viable conversion …
  Compilation failed for 1 files".
