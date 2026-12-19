# Generator gap: a class whose inline members are defined in a header other than the one that declares it has no member API, and its destructor's absence drops the whole ownership unit

> **STATUS:** FIXED in RepliBuild.jl `de7d5267` "Include the header a class's
> inline members are defined in, found from the DWARF" and `c035b2ae` "Refuse
> one ownership type that reaches a symbol defined nowhere, not the whole
> unit" (both in `main` at `f08cb03e`). Verified 2026-12-13:
> `repro/inline-defs-in-other-header/run.jl` rerun on a scratch copy gives
> Unexpected Pass on both lines: without the umbrella header `ih_Widget_get`
> is bound and `make()` is ended, as with it. yamlcpp keeps its
> `shim_headers` line (`[types] instantiate` needs it).
> **PACKAGE:** yamlcpp 0.9.0 (`56e3bb55`)
> **STAGE:** build (the forced unit, `replibuild_ctors.cpp`; the ownership
> unit, step 4d)
> **BLOCKS:** in the recipe without `[wrap] shim_headers`: every member of
> `YAML::Node` (`Type`, `size`, `IsDefined`, `begin`, `end`, `operator[]`,
> `Mark`, `reset`, …; 25 skipped rows), and every by-value return of the
> library: the ownership unit fails to link, so 14 functions return a `Node`
> "as a copy of its bytes that nothing ends" (each one leaks its
> `shared_ptr<memory_holder>`, that is, the whole parsed document).
> **HUB PIN:** none that works around it. The recipe names the umbrella
> header `yaml-cpp/yaml.h` in `[wrap] shim_headers`, which it needs anyway
> for `[types] instantiate` (that key's headers come from shim_headers).
> With it, both units see `node/impl.h` and the gap is closed for this
> package. A library with no instantiate entries would have no reason in
> the docs to name it.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

```cpp
// widget.h — declares the class
class Widget {
 public:
  Widget(); explicit Widget(int v); Widget(const Widget&); ~Widget();
  int get() const; void set(int v);
 private:
  std::string tag_; std::shared_ptr<int> p_;
};
Widget make(int v);
// widget_impl.h — defines its members, `inline`, outside the class
inline Widget::~Widget() = default;
inline int Widget::get() const { return *p_; }
// ih.h — the umbrella a user includes: #include "widget_impl.h"
```

yaml-cpp has exactly this shape: `node/node.h` declares `YAML::Node`,
`node/impl.h` defines its members, `yaml.h` includes both. So do abseil and
folly (`-inl.h`), glog, and any library that keeps a class's declaration
readable by moving its inline bodies out of it. The library's own `.cpp`
files are compiled at `-O2` and inline every use, so no symbol is left for
any of them.

## Symptom

`repro/inline-defs-in-other-header/run.jl` builds the fixture twice
(`expected-output.txt`):

```
┌ Warning: The library did not build with RepliBuild's ownership unit; it is built without it, and no object it returns by value is ended.
│   reason = ".../libinlineother.so: undefined symbol: _ZN2ih6WidgetD1Ev"
  wrap: 1 class(es) with an inline constructor left undefined, declared in its header with no body there, and defined nowhere the library loads from: Widget
  wrap: 1 class(es) with an inline member function left undefined, declared in its header with no body there: Widget
  wrap: 1 function(s) return a C++ object as a copy of its bytes that nothing ends, because the build could not describe its type (the reason is beside each call): ih_make
no umbrella:
  ih_Widget_get               false
  ih_Widget_set               false
  ih_Widget_shared_with       false
  ih_Widget_destroy_Widget    false
  make() ended: false
umbrella named:
  ih_Widget_get               true
  ...
  make() ended: true
```

On yaml-cpp, the recipe without its `shim_headers` line (first build of
this package):

```
┌ Warning: The library did not build with RepliBuild's ownership unit; it is built without it, and no object it returns by value is ended.
│   reason = ".../packages/yamlcpp/julia/libyamlcpp.so: undefined symbol: _ZN4YAML4NodeD1Ev"
  wrap: 1 class(es) with an inline constructor left undefined, declared in its header with no body there, and defined nowhere the library loads from: Node
  wrap: 1 class(es) with an inline member function left undefined, its definition needs YAML::Node::Type() const, which nothing the library loads with defines: Node
  wrap: 14 function(s) return a C++ object as a copy of its bytes that nothing ends, ...: YAML_Clone, YAML_DecodeBase64, YAML_Exp_Comment, YAML_Load, YAML_LoadAll, ...
```

and `YAML_Load`'s body says `# C++ \`Node\` is returned as a copy of its
bytes, and nothing ends it: the library did not build with its ownership
unit: ...undefined symbol: _ZN4YAML4NodeD1Ev`. The only `YAML_Node_*`
function in that wrapper is `YAML_Node_destroy_Node`.

"declared in its header with no body there" is true of `node.h` and is
read by a recipe author as "this member has no body", which is false: the
body is in a header the library ships.

## Pipeline stage (read only)

- `src/Builder/Compiler.jl:3774` `_inline_ctor_headers_of`: the forced
  unit's headers for a record are its `decl_files`, the headers DWARF saw the
  class declared in. `node/impl.h` declares no type, so it is never among
  them.
- `src/Builder/Compiler.jl:5278` `unit_headers`: `[wrap] shim_headers`
  first, then those `decl_files`. Nothing else brings in a header that only
  defines members.
- `src/Builder/OwnershipUnit.jl:440` `headers_of`: the ownership unit uses
  the same `decl_files` (plus shim_headers, `OwnershipUnit.jl:2037-2039`),
  so its `Node` row names `~Node()` without a definition, and the relink
  fails on the D1 symbol.
- `src/Builder/Compiler.jl:7466-7480`: one undefined symbol refuses the
  ownership unit as a whole ("every type refused with the reason"), so the
  types the unit could have ended (here 6 others besides `Node`) go with it.

## Why this is not a TOML mistake

`docs/src/toml.md` ("Code that lives in headers") says "C++ functions
defined inside a class need nothing", and shim_headers is documented for
macros, stb-style implementation headers and `[types] instantiate`. Nothing
tells an author that a C++ class with out-of-class inline definitions needs
its umbrella header named, and the skip reason points the other way.

## What would settle it (not done; engine is read-only from the Hub)

Either (a) the build adds, for a record whose inline members are declared
and not defined in its `decl_files`, the headers that include those files
(the translation units' include graph, which `-H` or the line tables of the
library's own CUs give), or (b) the skip reason and the docs say that a
member declared in its header may be defined in another one, and to name the
library's umbrella header in `[wrap] shim_headers`. Separately, the
ownership unit could drop the row whose symbol is undefined and keep the
others, as the forced unit already does row by row.

## Checked here

- yamlcpp 0.9.0: `YAML::Node` (node/node.h + node/impl.h). With
  `shim_headers = ["yaml-cpp/yaml.h"]`: 121 inline members forced,
  `ownership.types["Node"].ends == true`, `YAML_Load` returns
  `Owned{Node}`, memory flat over 10,000 loads (test_deep.jl "Lifetime").
- Not checked: other Hub packages for classes split this way.
- 2026-12-13, yamlcpp at `f08cb03e`: fixed (repro rerun above; yamlcpp's
  `Node` members and ownership facts unchanged with the umbrella header).
- 2026-12-13, spdlog at `f08cb03e` (cross-reference only; spdlog was not checked here before): the fix `de7d5267` brings in spdlog's compiled-library `-inl.h` headers, and this exposes two regressions, both filed in spdlog. `packages/spdlog/GENERATOR-inl-header-defines-not-judged.md`: the ownership unit is refused whole. `packages/spdlog/GENERATOR-heap-row-error-unnamed.md`: the forced unit is refused whole.
