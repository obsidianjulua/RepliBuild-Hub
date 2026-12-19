# Generator bug: the `<Derived>_as_<Base>` upcast helper refuses the `Owned` object a by-value return gives

> **STATUS:** FIXED in RepliBuild.jl `9e1388c5` "An upcast helper takes every
> object a caller holds for the class" (in `main` at `f08cb03e`). Verified
> 2026-12-13: `repro/upcast-owned-object/run.jl` rerun on a scratch copy gives
> Unexpected Pass (`Item_as_Counted(owned)` returns a `Ptr{Counted}`); in
> yamlcpp `iterator_value_as_pair_YAML_Node_YAML_Node(*it)` takes the Owned
> value and reads key "k", value 5, as C++ (`test_deep.jl`, now `@test`).
> **PACKAGE:** yamlcpp 0.9.0 (`56e3bb55`)
> **STAGE:** wrap (the upcast helpers, `src/Wrapper/Cpp/GeneratorCpp.jl:5179-5211`)
> against the runtime's `Owned` (`src/Runtime/CxxObjects.jl`)
> **BLOCKS:** the documented way to reach a second base
> (`docs/src/calling.md`, "Inheritance": "Call the base's methods on its
> result") for any object the wrapper returns by value. In yaml-cpp:
> `iterator_value_as_pair_YAML_Node_YAML_Node(*it)`, which is how a map's
> `kv.first` / `kv.second` are read. Not a crash: an error.
> **HUB PIN:** none. `test_deep.jl` passes the pointer
> (`Base.unsafe_convert(Ptr{T}, owned)`, under `GC.@preserve`), which the
> runtime defines for `Owned`, and marks the helper on the object
> `@test_broken`.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

```cpp
struct Named { std::string name; };
struct Counted { int count = 0; };
struct Item : Named, Counted { Item(); };   // Counted at +32
Item make_item(int n);                      // by value: an Owned{Item} in Julia
int count_of(const Counted& c);
```

A class with a base at a non-zero offset (multiple inheritance), returned by
value, and not copyable bytewise (here its `std::string`), so the wrapper
holds it as `RepliBuild.CxxObjects.Owned{Item}`. yaml-cpp's
`detail::iterator_value : Node, std::pair<Node, Node>` (pair at +64),
returned by `iterator_base::operator*() const`, is this shape.

## Symptom

`repro/upcast-owned-object/run.jl` (`expected-output.txt`):

```
make_item returns: RepliBuild.CxxObjects.Owned{Main.Upcastowned.Item}
upcast helpers: [Symbol("#Item_as_Counted"), :Item_as_Counted]
Item_as_Counted(owned) => a C++ `Item` held as `Main.Upcastowned.Item` has no field `handle`
Item_as_Counted(pointer) then count_of => 7
```

On yaml-cpp:

```
julia> v = it_deref(Y.YAML_Node_begin(m))     # Owned{iterator_value}
julia> Y.iterator_value_as_pair_YAML_Node_YAML_Node(v)
ERROR: a C++ `iterator_value` held as `iterator_value` has no field `handle`
```

## Pipeline stage (read only)

- `src/Wrapper/Cpp/GeneratorCpp.jl:5185` (and `:5207` for a virtual base):
  the helper is `p = obj isa Ptr ? Ptr{Cvoid}(obj) : Ptr{Cvoid}(obj.handle)`;
  its docstring says it "Accepts a raw `Ptr` or any wrapper with a `.handle`
  field".
- `src/Runtime/CxxObjects.jl:228` (`getproperty(::Owned{T}, name)`): an
  `Owned` exposes the C++ record's fields, so `.handle` is looked up as a
  member of `Item` and refused. `Owned` does define
  `Base.unsafe_convert(::Type{Ptr{T}}, o)` (`CxxObjects.jl:315-316`), which
  is what the helper could use.

## What would settle it (not done; engine is read-only from the Hub)

In the helper, take the address the way the call sites do
(`Base.unsafe_convert(Ptr{Cvoid}, obj)` for anything that is not a `Ptr`,
which `Managed` types and `Owned` both define), and say in the docstring that
the caller must keep `obj` alive while the result is used. Tests: `Item`
above, from `Owned` and from a `Managed` object.

## Checked here

- yamlcpp 0.9.0: `iterator_value_as_Node`, `iterator_value_as_pair_YAML_Node_YAML_Node`
  and `iterator_value_as__pair_base_YAML_Node_YAML_Node` on `*it`. The
  offsets are right (+0, +64, +64; `sizeof(iterator_value) == 192` in C++
  and `struct_size(:iterator_value) == 192`), and map / sequence iteration
  works through the pointer (`test_deep.jl`, "Iteration").
- Not checked: other packages' helpers on by-value returns.
- 2026-12-13, yamlcpp at `f08cb03e`: fixed for all three helpers' shape;
  checked on `iterator_value_as_pair_…` with the Owned `*it`.
