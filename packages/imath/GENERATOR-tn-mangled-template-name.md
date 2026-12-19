# Metadata defect: a template whose non-type template parameter has a dependent type (the `enable_if` idiom) is named by its raw mangled symbol

> **STATUS:** FIXED in RepliBuild.jl `14073c23` ("Demangle clang's Tn names
> through llvm-cxxfilt; keep a symbol name whole"). Verified 2026-12-13 at
> `f08cb03e` in today's sweep build of imath: `Imath_3_2_Vec3_double_length_double_0`
> and `normalized_double_0` give C++'s values; no function is named by a `_Z`
> symbol (2 at 445401be), and the forced unit skips nothing as "does not
> demangle". Library-free repro: see Checked here.
> **PACKAGE:** imath 3.2.3 (`5f27ba2`); the repro alone, library removed
> **STAGE:** build metadata (`Compiler._demangle`), then every name and plan
> derived from the demangling
> **KIND:** defect. The call works; the Julia name, the docstring and every
> step that reads the demangled name do not.
> **BLOCKS:** in Imath, `Vec2/3/4<T>::length`, `normalize`, `normalized`,
> `normalizeExc`, `normalizeNonNull`, `normalizedExc`, `normalizedNonNull`
> (all `template <typename S = T, IMATH_ENABLE_IF(is_float_like<S>::value)>`),
> and Vec3's interop constructors and assignments (`IMATH_ENABLE_IF(has_xyz<V, T>::value)`).
> Instantiated, they are exported and callable, but as
> `Imath._ZNK9Imath_3_24Vec3IdE6lengthIdTnNSt9enable_ifIXsr13is_float_likeIT_EE5valueEiE4typeELi0EEEdv(v)`;
> the forced unit skips the ones nothing instantiated ("the symbol does not
> demangle on this host", 7 members of 6 classes).
> **HUB PIN:** `test_deep.jl` "member function templates with enable_if (Tn
> mangling)" (`@test_broken`); `repro/tn-mangled-template-name/run.jl`.
> **ENGINE AT:** RepliBuild.jl `445401b` (read only)

## Triggered by

A function template (free or member) with a defaulted non-type template
parameter whose type depends on another template parameter:

```cpp
template <class S = T, typename std::enable_if<std::is_floating_point<S>::value, int>::type = 0>
T twice() const;
```

Recent clang (this box: clang 23) mangles that parameter's declaration with
the Itanium `Tn` prefix (`…IdTnNSt9enable_ifI…E4typeELi0EE…`). The SFINAE
`enable_if` idiom is in most modern C++ math and container libraries.

## Symptom

```
symbol _ZNK2tn1WIdE5twiceIdTnNSt9enable_ifIXsr3std17is_floating_pointIT_EE5valueEiE4typeELi0EEEdv
  llvm-cxxfilt: double tn::W<double>::twice<double, 0>() const
  RepliBuild.Compiler._demangle: nothing
wrapper names: [:_ZN2tn7half_ofIdTnNSt9enable_ifIXsr3std17is_floating_pointIT_EE5valueEiE4typeELi0EEES2_S2, :_ZNK2tn1WIdE5twiceIdTnNSt9enable_ifIXsr3std17is_floating_pointIT_EE5valueEiE4typeELi0EEEdv]
```

(`repro/tn-mangled-template-name/run.jl`, with `[types] instantiate =
["tn::W<double>::twice<double>", "tn::half_of<double>"]`.) GNU c++filt 2.47
on this box does not demangle it either; LLVM's demangler does.

The free function's Julia name also lost its last character (`…S2_S2_` →
`…S2_S2`, the curated pass strips trailing `_`), so it is not even the symbol.

## Engine

- `src/Builder/Compiler.jl:3605-3622` (`_demangle`): the in-process
  `__cxa_demangle` (`_cxa_demangle_ptr`, `:3580`, the first `libstdc++`
  Julia's `dlopen` finds) answers status `-2` (invalid name) for `Tn`; the
  function then `return nothing` (`:3621`) and never reaches the
  `c++filt`/`llvm-cxxfilt` fallback below it (`:3623`), which is only tried
  when no `__cxa_demangle` was found at all.
- Every reader of a `nothing` demangling falls back to the symbol:
  the function's Julia name (`Utils._curated_function_name`, fallback to
  `mangled`), its docstring, and `_inline_method_plan`'s skip ("the symbol
  does not demangle on this host", `Compiler.jl:4012`).

## Checked here

- imath 3.2.3: `Vec3<double>::length<double>`, `normalized<double>`
  (instantiated, bound under the symbol, values right); 7 more members of
  `Vec2/Vec3/Vec4` skipped by the forced unit for the same reason.
- spdlog 1.17.0: bundled fmt's `enable_if` templates named by their symbol
  (`_ZN3fmt3v126detail15format_hexfloatIeTnNSt9enable_ifI…`); fmt internals
  only. Not reduced.
- tomlplusplus 3.5.1: 5 functions constrained by `enable_if_t<…, int> = 0`
  (`insert_or_assign`, 3 `emplace_hint`, `insert_if_absent`), named e.g.
  `_ZN4toml2v35table16insert_or_assignISt17basic_string_view…NS0_11value_flagsE`
  and callable. Repro: `packages/tomlplusplus/repro/constrained-template-name/`.
  - 2026-12-13, tomlplusplus at `f08cb03e`: FIXED. The repro's demangling
    lines now read `int mini::twice<int, 0>(int)` and the Julia name is
    `mini_twice_int_0` (the script itself then stops with "collection must be
    non-empty": it looked for the old `_Z` name, a script bug). In the package
    `toml_v3_table_insert_or_assign_std_basic_string_view_char_std_char_traits_char_long_0`
    is called (`test_deep.jl`) and no function is named by a `_Z` symbol.
- 2026-12-13, spdlog at `f08cb03e`: fixed for spdlog. No wrapper function is named by a raw `_Z…` symbol (0, where there were 50 at 445401be).
- 2026-12-13, imath at `f08cb03e`: fixed. Repro rerun: `RepliBuild.Compiler._demangle` gives `double tn::half_of<double, 0>(double)` and `double tn::W<double>::twice<double, 0>() const` (it gave `nothing`). In imath: `Imath_3_2_Vec3_double_length_double_0`.
