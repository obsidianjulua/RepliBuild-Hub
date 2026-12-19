# Generator gap: an inline member function whose symbol carries an ABI tag is never defined by the forced unit (every inline member returning `std::string` on libstdc++)

> **STATUS:** FIXED in RepliBuild.jl `27364e82` "Forced unit: define inline
> members whose symbols carry an ABI tag" (in `main` at `f08cb03e`). Verified
> 2026-12-13: `repro/abi-tagged-inline-member/run.jl` rerun on a scratch copy
> gives Unexpected Pass on both `@test_broken` lines (`tg_Label_text_abi_cxx11`
> and `tg_Label_upper_abi_cxx11` bound); in yamlcpp `Node::Scalar()` is "hello"
> and `Node::Tag()` is "?", as C++ gives (`test_deep.jl`, now `@test`).
> **PACKAGE:** yamlcpp 0.9.0 (`56e3bb55`)
> **STAGE:** build (the forced unit's member plan, `_inline_method_plan` /
> `_method_spelling`)
> **BLOCKS:** `YAML::Node::Scalar() const` and `YAML::Node::Tag() const`,
> which are how a C++ caller reads a scalar's text and a node's tag. With
> `Node::as<std::string>()` also refused (`[types] instantiate`, see
> `packages/nlohmannjson/GENERATOR-instantiate-abi-tag.md`), a Julia caller
> has no way to read a string scalar except `YAML::Dump(node)`, which is
> the emitter's YAML text of it (quoted where YAML needs quotes). 9 members
> of this build in all.
> **HUB PIN:** none.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

```cpp
class Label {
 public:
  explicit Label(const std::string& s) : s_(s) {}
  const std::string& text() const { return s_; }   // _ZNK2tg5Label4textB5cxx11Ev
  std::string upper() const { ... }                // _ZNK2tg5Label5upperB5cxx11Ev
  int length() const { return int(s_.size()); }    // control
 private:
  std::string s_;
};
```

On libstdc++ (`_GLIBCXX_USE_CXX11_ABI=1`, the default) `std::string` is
`std::__cxx11::basic_string`, which carries `abi_tag("cxx11")`. A function
whose return type carries a tag its parameters do not gets the tag in its
own name: `text[abi:cxx11]() const`. So every inline getter returning a
`std::string` or a `const std::string&` has one. The C++ spelling of the
member is still `tg::Label::text`; the tag is not part of what a source file
writes.

## Symptom

`repro/abi-tagged-inline-member/run.jl` (`expected-output.txt`):

```
  wrap: 1 class(es) with an inline member function left undefined, cannot be named in C++ (a member template, or a qualifier the unit does not spell): Label
skipped: _ZNK2tg5Label4textB5cxx11Ev — cannot be named in C++ (a member template, or a qualifier the unit does not spell)
skipped: _ZNK2tg5Label5upperB5cxx11Ev — cannot be named in C++ (a member template, or a qualifier the unit does not spell)
length() = 4
text bound: false
```

On yaml-cpp (`julia/compilation_metadata.json`, `inline_methods.skipped`):

```
YAML::EmitterState::GetLastError[abi:cxx11]() const
YAML::Node::Tag[abi:cxx11]() const
YAML::Node::Scalar[abi:cxx11]() const
YAML::detail::node::tag[abi:cxx11]() const
YAML::detail::node::scalar[abi:cxx11]() const
YAML::detail::node_data::tag[abi:cxx11]() const
YAML::detail::node_data::scalar[abi:cxx11]() const
YAML::detail::node_ref::tag[abi:cxx11]() const
YAML::detail::node_ref::scalar[abi:cxx11]() const
```

each with the reason "cannot be named in C++ (a member template, or a
qualifier the unit does not spell)". None is a member template; the
"qualifier" is the ABI tag.

## Pipeline stage (read only)

- `src/Builder/Compiler.jl:3943` (`_method_spelling`): `occursin("[abi:",
  name) && return nothing`. The docstring above it lists "an ABI tag" among
  the spellings the unit cannot take an address by.
- `src/Builder/Compiler.jl:4031`: the row is skipped with the message above.
- The forced unit writes `replibuild_force::instance<A...>::mc(&C::name)`,
  for which the source name (`&YAML::Node::Scalar`) is enough: clang adds the
  tag itself. Checked by hand: `instance<>::mc(&YAML::Node::Scalar)` compiles
  against yaml-cpp's headers and the IR names `_ZNK4YAML4Node6ScalarB5cxx11Ev`.
  The constant holding it is `@_ZL2s0B5cxx11` (tagged too), which is what
  the instantiate unit trips on in nlohmannjson's report. The forced unit
  keeps a member row by the symbols its IR defines
  (`Compiler.jl:5587-5594`), so it should not trip the same way; not
  verified, since no build of the engine can be changed from here.

From poco's copy of this report (merged here): static members are refused
the same way (`static std::string format(double)` inline in the header,
`_ZN4Poco15NumberFormatter6formatB5cxx11Ed`), and the engine already strips
the tag elsewhere for the same reason: `Compiler.jl:6485`,
`replace(sig, r"\[abi:[^\]]*\]" => "")`. The engine's CLAUDE.md list of the
forced unit's reach does not name this case.

`packages/nlohmannjson/GENERATOR-instantiate-abi-tag.md` is the same tag at
another site (the instantiate unit reading its constants back from IR); a
fix to either leaves the other in place.

## What would settle it (not done; engine is read-only from the Hub)

Strip `[abi:…]` groups from the name before spelling it (the source spelling
has none), and keep the mangled symbol as the row's key as now. Tests the
engine would want: `Label` above, on libstdc++ and on libc++ (whose tags are
`B9nqe…`, `CLAUDE.md` "A constructor's marker can carry ABI tags").

## Checked here

- yamlcpp 0.9.0: the 9 members above; `test_deep.jl` marks `Node::Scalar`
  and `Node::Tag` `@test_broken` with a pointer here.
- poco 1.15.4: 73 of the 120 "cannot be named" members, in 21 classes
  (`NumberFormatter::format(double)`, `format(float)`, `format(const void*)`,
  inline members of `Path`, `Exception`, `Logger`, `Message`, `Thread`,
  `Task`, `URI`, `File`, `DateTimeFormatter`, `Dynamic::Var`), from a
  scratch diagnostic. Library-free repro with static overloads:
  `packages/poco/repro/inline-abi-tag-unnamed/` (1 pass, 1 broken);
  poco's `test_deep.jl` "Simple wins" has
  `@test_broken applicable(F.Poco_NumberFormatter_format_abi_cxx11, 2.5)`.
  Filed concurrently as `packages/poco/GENERATOR-inline-abi-tag-unnamed.md`,
  merged here.
- simdjson: 3 rows (`dom::parser::get_error_message`,
  `ondemand::document::to_debug_string`, `json_iterator::to_string`).
- reactphysics3d: 10 members (`PhysicsWorld::getName` and the math types'
  `to_string`). Not reduced again.
- Not checked: other Hub packages' `inline_methods.skipped` lists.
- 2026-12-13, yamlcpp at `f08cb03e`: fixed. `YAML_Node_Scalar_abi_cxx11` and
  `YAML_Node_Tag_abi_cxx11` are bound and return C++'s values.
- 2026-12-13, poco at `f08cb03e`: fixed. `Poco_NumberFormatter_format_abi_cxx11`
  takes a `Float64`/`Float32` and returns C++'s "2.5", "0.3333333333333333",
  "1e+20" (poco's `test_deep.jl` "Simple wins", now `@test`);
  `repro/inline-abi-tag-unnamed/run.jl` passes 2/2 with its line flipped.
- 2026-12-13, reactphysics3d at `f08cb03e`: fixed. `PhysicsWorld::getName()`
  gives "world" and `Vector3(1,2,3).to_string()`
  "Vector3(1.000000,2.000000,3.000000)", as C++ (its `test_deep.jl`, now `@test`).
