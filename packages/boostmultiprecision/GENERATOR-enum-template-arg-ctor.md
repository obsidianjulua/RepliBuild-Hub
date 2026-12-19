# Generator bug: a class template specialised on an enum value gets no inline constructors or members ("cannot be spelled in C++")

> **STATUS:** FIXED in RepliBuild.jl `c09b2ce5` ("Spell a cast-written
> template argument as printed in the forced unit"). Verified 2026-12-13 at
> `f08cb03e`. The repro was rerun in scratch: `ctor forced:  Box<(e::Kind)1> _ZN1e3BoxILNS_4KindE1EEC4Ev`,
> and `e_Box_e_Kind1_Box` is bound. Box's members are now skipped as members
> of a class template's specialization, as the `IBox<3>` control's are. In
> the package, `number<>` constructors are bound (`test.jl`, `test_deep.jl`,
> `@test` now).
> **PACKAGE:** boostmultiprecision 1.92.0 (`ce3db86f`), wrapper
> `packages/boostmultiprecision/julia/Boostmultiprecision.jl`
> **STAGE:** build (the forced unit's plans: `_inline_constructor_plan`,
> `_inline_method_plan`)
> **KIND:** defect (a spelling C++ accepts is refused)
> **BLOCKS:** every constructor of every `boost::multiprecision::number<…>`
> type. `number<Backend, ExpressionTemplates>` takes an enum
> (`expression_template_option`) as its second argument, and
> `cpp_int_backend` takes two more (`cpp_integer_type`, `cpp_int_check_type`).
> Of the build's 372 skipped inline constructors, 369 are "cannot be spelled
> in C++" and 360 of those have a `(` in the class name (48 are the 16
> `number<>` classes' own default/copy/move constructors); of 2,045 skipped
> inline members, 1,866 of the 1,896 "cannot be named" have one (from
> `compilation_metadata.json`'s `inline_constructors` / `inline_methods`). No `number<>` can be
> constructed from Julia; the package makes its values with the wrapper's
> zero form plus `assign<double>` (test_deep.jl).
> **HUB PIN:** none.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

A class template with an enum non-type template parameter, made visible with
`[types] records`, whose constructors and members are written in the class:

```cpp
namespace e {
enum class Kind { plain, fancy };
template <Kind K> struct Box {
    int v;
    Box() : v(K == Kind::fancy ? 7 : 1) {}
    int get() const { return v; }
};
template <int N> struct IBox { int v; IBox() : v(N) {} int get() const { return v; } };  // control
}
```

```toml
[types]
records = ["e::Box<e::Kind::fancy>", "e::IBox<3>"]
```

## Symptom

`repro/enum-template-arg-ctor/run.jl` (`expected-output.txt`):

```
  wrap: 1 inline constructor(s) of 1 class(es) declared in headers and defined by the build's forced unit: IBox<3>
  wrap: 1 class(es) with an inline constructor left undefined, cannot be spelled in C++: e::Box<(e::Kind)1>::Box(): Box<(e::Kind)1>
  wrap: 1 class(es) with an inline member function left undefined, cannot be named in C++ (a member template, or a qualifier the unit does not spell): Box<(e::Kind)1>
ctor skipped: Box<(e::Kind)1> | cannot be spelled in C++: e::Box<(e::Kind)1>::Box()
ctor forced:  IBox<3> _ZN1e4IBoxILi3EEC4Ev
Julia names with Box: [Symbol("#e_IBox_3_IBox"), :Box_e_Kind_1, :IBox_3, :_FPTR__ZN1e4IBoxILi3EEC2Ev, :e_IBox_3_IBox]
C++ constructs e::Box<(e::Kind)1> (the demangler's spelling): exit 0
```

`IBox<3>` gets its constructor (`e_IBox_3_IBox`); `Box<Kind::fancy>` gets
none. The demangler writes an enum template argument as a cast,
`(e::Kind)1`, and that spelling is valid C++: `cxx_check.cpp` constructs an
`e::Box<(e::Kind)1>` with it and reads 7.

On Boost.Multiprecision (the wrap of this package):

```
wrap: 1 class(es) with an inline constructor left undefined, cannot be spelled in C++: mp::number<mp::backends::float128_backend, (mp::expression_template_option)0>::number(): number<boost::multiprecis…
wrap: 1 class(es) with an inline constructor left undefined, cannot be spelled in C++: mp::number<mp::backends::cpp_int_backend<256ul, 256ul, (mp::cpp_integer_type)1, (mp::cpp_int_check_…
… (369 such lines)
wrap: 128 class(es) with an inline member function left undefined, cannot be named in C++ (a member template, or a qualifier the unit does not spell): constant_euler<mp::number<mp::backends::cpp_bin_float<50U, (mp::backends::digit_base_type)10, …
```

`cpp_bin_float<50, digit_base_10, void, int, 0, 0>` (enum `digit_base_type`)
and `cpp_bin_float<113, …, short, (short)-16382, (short)16383>` (a `short`
argument, demangled as a cast as well) are hit the same way.

## Cause

Both spellers refuse any `(` in the class part of the demangled name:

- `src/Builder/Compiler.jl:3756` (`_constructor_spelling`):
  `(unspellable(qualified) || occursin('(', qualified)) && return nothing`
- `src/Builder/Compiler.jl:3943` (`_method_spelling`):
  `(unspellable(type) || occursin('(', type) || occursin("[abi:", name)) && return nothing`

The guard is meant for names C++ cannot write (a function-local class,
`(anonymous namespace)`, which `unspellable` already catches). A `(` inside
the template argument list, `<(E)1>` or `<(short)-16382>`, is a cast the
compiler accepts. The method skip's text ("a member template, or a qualifier
the unit does not spell") names neither.

## Checked here

- boostmultiprecision 1.92.0: 360 inline constructors and 1,866 inline
  members whose class name carries a cast-spelled template argument; all ten
  recipe types' constructors among them.
  Not reachable from any recipe key: `[types] instantiate` refuses
  constructors by design ("is a constructor, which has no address").
