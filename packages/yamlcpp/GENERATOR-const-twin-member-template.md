# Generator bug: of a `const` / non-`const` pair of member function TEMPLATES, the wrapper still binds the `const` one (`_const_shadowed` cannot find the twin)

> **STATUS:** FIXED in RepliBuild.jl `001eb94f` "Pair a const member with its
> twin by the member, not by the symbol" (in `main` at `f08cb03e`). Verified
> 2026-12-13: `repro/const-twin-member-template/run.jl` rerun on a scratch copy
> gives Unexpected Pass on both lines (count after `at(3)` is 1 and after
> `ref(4)` is 2, as C++). In yamlcpp `m[1] = 5` gives `{1: 5}` and `s[1] = 2`
> grows `[1]` to `[1, 2]`, as C++; the wrap lists the `const`
> `operator[]<int>` / `<std::string>` entries as "not called", their
> non-const twins being bound.
> **PACKAGE:** yamlcpp 0.9.0 (`56e3bb55`)
> **STAGE:** wrap (`_const_shadowed`, then `_dedup_method_chunks`)
> **BLOCKS:** `YAML::Node::operator[]<Key>` (the recipe instantiates
> `<int>`): the `const` overload is bound, so a lookup of a missing key never
> creates it, and `node[k] = v` (the C++ way to add a member) raises
> `invalid node; first invalid key: "1"` where C++ inserts. Every
> `const`/non-`const` member template pair a recipe instantiates has the
> same fate.
> **HUB PIN:** none. The recipe's `[wrap.rename]` could keep both, which is a
> workaround and is not done.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

This is the mechanism of `packages/jsoncpp/GENERATOR-wrapper-audit-4.6.1.md`
Finding 1 (the `const` twin of an overload pair is the one bound), in the
one shape the engine's fix for it does not reach. The fix exists at
`445401be` (the wrap prints "N const member function(s) are not wrapped
beside the member of the same name and parameters that is not const"), and
it settles yaml-cpp's ordinary pairs (8 of them). It does not settle a pair
of member function templates.

## Triggered by

```cpp
class Bag {
 public:
  template <class K> const Slot at(const K& k) const;   // never inserts
  template <class K> Slot at(const K& k);               // inserts
  template <class K> const int& ref(const K& k) const;
  template <class K> int& ref(const K& k);              // inserts
  int count() const;
};
// [types] instantiate: at<int> and ref<int>, both forms
```

yaml-cpp (`include/yaml-cpp/node/node.h:101-104`):

```cpp
template <typename Key> const Node operator[](const Key& key) const;
template <typename Key> Node operator[](const Key& key);
```

## Symptom

`repro/const-twin-member-template/run.jl` (`expected-output.txt`):

```
┌ Info: wrap: dropped 2 duplicate method definition(s) — identical Julia name+signature from distinct C++ symbols; last definition kept (precompilation-safe).
│     ct_Bag_ref_int(Any,Ref{Int32})
│       lost _ZN2ct3Bag3refIiEERiRKT_
│       kept _ZNK2ct3Bag3refIiEERKiRKT_
│     ct_Bag_at_int(Any,Ref{Int32})
│       lost _ZN2ct3Bag2atIiEENS_4SlotERKT_
└       kept _ZNK2ct3Bag2atIiEEKNS_4SlotERKT_
after at(3): count = 0 (C++: 1); after ref(4): count = 0 (C++: 2)
```

On yaml-cpp (build log of this package, and `test_deep.jl`):

```
│       lost _ZN4YAML4NodeixIiEES0_RKT_
│       kept _ZNK4YAML4NodeixIiEEKS0_RKT_
```

```julia
m = Y.YAML_Load("{}")
r = Y.YAML_Node_operatorindex_int(m, Ref(Cint(1)))
Y.YAML_Node_operatorassign_int(r, Ref(Cint(5)))
# C++ exception: invalid node; first invalid key: "1"
Y.YAML_Dump_abi_cxx11(m)     # "{}"     (C++: `m[1] = 5;` gives "{1: 5}")
```

## Pipeline stage (read only)

- `src/Wrapper/Cpp/GeneratorCpp.jl:1045` (`_const_shadowed`): the twin is
  looked up as `"_ZN" * sym[5:end]`, the `const` member's symbol with its
  `K` removed. Itanium mangles a function template's return type into its
  symbol (`IiEE` then the return type), and the two forms' return types
  differ in `const` (`KS0_` vs `S0_`, `RKi` vs `Ri`), so the lookup misses
  and the `const` one is never shadowed.
- `src/Wrapper/Utils.jl:4409` (`_dedup_method_chunks`) then keeps the last of
  the two identical Julia signatures, which is the `const` one, as the
  jsoncpp report describes.

## What would settle it (not done; engine is read-only from the Hub)

Key the twin on what the rule already compares (class, name, parameter
list, and `bare` return type) instead of on symbol arithmetic, or for a
template symbol drop the `K` qualifiers of the mangled return type as well.
Tests: `Bag` above (`count()` 1 after `at(3)`, 2 after `ref(4)`).

## Checked here

- yamlcpp 0.9.0: `Node::operator[]<int>`; `test_deep.jl` "Map insert through
  operator[]" is `@test_broken` with a pointer here.
- Not checked: other packages' instantiated member templates.
- 2026-12-13, yamlcpp at `f08cb03e`: fixed. `test_deep.jl` "operator[]: the
  non-const member inserts, as in C++" asserts the C++ results.
