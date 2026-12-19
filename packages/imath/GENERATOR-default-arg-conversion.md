# Build defect: a "default arguments left out" entry point is made for a call the header has no defaults for, when another overload accepts the shorter call by implicit conversion

> **STATUS:** FIXED in RepliBuild.jl `ee825331` ("Keep a shorter call only
> when it calls its own member"). Verified 2026-12-13 at `f08cb03e` in today's
> sweep build of imath. `Imath_3_2_half_half(h, 3)` is a `MethodError`, there
> is no `(Ref{half}, FromBitsTag)` method, and `half(FromBits, 0x3c00)` gives
> `0x3c00` (`test_deep.jl`, `@test` now). Library-free repro: see Checked here.
> **PACKAGE:** imath 3.2.3 (`5f27ba2`); the repro alone, library removed
> **STAGE:** build, the forced unit's default-argument rows
> (`Compiler._default_argument_plan`, `_default_argument_line`,
> `generate_inline_definitions`)
> **KIND:** defect. The plan's own contract is "a row whose call the header
> has no defaults for does not compile and is removed"; here such a row
> compiles, by calling a different constructor.
> **BLOCKS:** nothing crashes. The wrapper offers a constructor form C++ does
> not have, and calling it runs another constructor. In Imath:
> `half(FromBitsTag, uint16_t bits)` (no defaults) gets a `(this, tag)` entry
> that runs `half(float(tag))`.
> **HUB PIN:** `test_deep.jl` "default arguments: half(FromBitsTag, uint16_t)
> has none" (`@test_broken`); `repro/default-arg-conversion/run.jl`.
> **ENGINE AT:** RepliBuild.jl `445401b` (read only)

## Triggered by

A class with a constructor (or member function) `f(A, B)` that declares **no**
default arguments, beside another overload that a call `f(a)` reaches by an
implicit conversion of `A`: here an unscoped enum tag (converts to `float`)
beside a non-`explicit` `H(float)`. Any library with a tag-dispatch
constructor next to a converting constructor has this shape (Imath's `half`,
and every "from bits" tag constructor of a numeric class).

## Symptom

Imath, `replibuild_ctors.cpp` (the build's forced unit):

```cpp
namespace replibuild_default { void d7(Imath_3_2::half* self, replibuild_force::id<Imath_3_2::half::FromBitsTag> a0) { ::new (static_cast<void*>(self)) Imath_3_2::half(static_cast<replibuild_force::id<Imath_3_2::half::FromBitsTag>&&>(a0)); } }   // _ZN9Imath_3_24halfC4ENS0_11FromBitsTagEt less 1
```

`half(FromBits)` compiles because `FromBitsTag` → `float` → `half(float)`.
The wrapper binds it under the name of `half(FromBitsTag, uint16_t)`:

```julia
h = Ref(Imath.half())
Imath.Imath_3_2_half_half(h, 3)     # wrap: "(this, arg1)", arg1 converted with Cuint
h[]                                  # Imath.half(0x4200): half(3.0f), not a half from bits
```

## Reproduction (no library)

`repro/default-arg-conversion/` — `rp.h` declares

```cpp
struct H { enum Tag { Bits }; unsigned short v;
           H(float f);                     // v = 999 + f
           H(Tag, unsigned short bits); }; // v = bits; NO default
```

`julia --project=<RepliBuild.jl> repro/default-arg-conversion/run.jl` prints:

```
FORCED UNIT: namespace replibuild_default { void d0(rp::H* self, replibuild_force::id<rp::H::Tag> a0) { ::new (static_cast<void*>(self)) rp::H(static_cast<replibuild_force::id<rp::H::Tag>&&>(a0)); } }   // _ZN2rp1HC4ENS0_3TagEt less 1
methods of rp_H_H: # 3 methods for generic function "rp_H_H" from Main.Rpdefarg:
 [1] rp_H_H(this, f::Float32)
 [2] rp_H_H(this, arg1)
 [3] rp_H_H(this, arg1, bits::Integer)
rp_H_H(p, Bits) -> v = 999   <-- H(float) ran: the call named H(Tag, unsigned short) less 1
```

## Engine

- `src/Builder/Compiler.jl:4321-4410` (`_default_argument_plan`): a row per
  proper prefix of every constructor and member; whether the header has
  defaults is left to the compile.
- `src/Builder/Compiler.jl:4566-4568` (`_default_argument_line`, constructor
  row): `::new (self) T(args…)` with nothing tying the call to the
  constructor the row names. The member rows (`:4569-4578`) check, through
  `nonstatic<full>`/`plainfn<full>`, that the member with the FULL list
  exists, not that the short call resolves to it, so a member overload set
  with the same shape is exposed the same way (not run).
- `src/Builder/Compiler.jl:5236` (`generate_inline_definitions`): a row that
  compiles is kept; "compiles" is the only test.
- The heap rows (`_heap_constructor_plan`, `new T(prefix…)`) use the same
  test ("a call the header has no defaults for is dropped without a word, as
  a default-argument row is", `:5240`) — not run with a short prefix here.

From tinygltf's copy of this report (merged here):

- The design note above the pass (`src/Builder/Compiler.jl:4304-4307`)
  states the assumption that fails: "The arguments have exactly F's
  parameter types, so overload resolution takes F or is ambiguous". That
  holds only while F is viable; with fewer arguments than F has
  non-defaulted parameters, any overload reachable by an implicit
  conversion of the prefix (pointer to `bool`, enum or `int` to a
  floating type, a converting constructor) compiles in its place.
- The heap rows do take the wrong call: tinygltf's
  `Value(const unsigned char*, size_t)` (no default) gets both
  `replibuild_default::d1` and `replibuild_new::n99` "less 1", each
  compiled as `Value(bool)` (pointer to `bool`).
- A second consequence: the wrong row is then bound under F's name, and when
  its Julia signature equals another overload's, the wrapper's dedup can
  keep the wrong row and drop the real one. `const char*` and
  `const unsigned char*` are one Julia spelling, so `ManagedValue`'s
  `Value(const char*)` (`n97`) was lost and `n99` kept:
  `ManagedValue(Cstring)` gives a boolean `true` (IsBool=true, Type=3)
  where C++ makes a string (Type=4).
- One more possible check: keep a row only when its compiled body calls F's
  own symbol (the build already reads the IR of its generated units).

What would settle a fix is the engine's call: e.g. read the default
arguments from the declaration (clang's AST, or the DWARF `DW_AT_default_value`
where present) instead of inferring them from "it compiles", or make the
row's call name the constructor/member it stands for.

## Checked here

- imath 3.2.3: `half(FromBitsTag, uint16_t)` → `d7` (the only wrong row of
  the two default-argument rows; the other, `Rand32(unsigned long seed = 0)`
  → `Rand32()`, is a real default).
- tinygltf 2.9.7: `tinygltf::Value(const unsigned char*, size_t)`, placement
  rows `d1`/`d97` and heap rows `n99`/`n100`; `ManagedValue(Cstring)` builds
  a bool. Library-free repro (`Box(bool)`, `Box(const char*)`,
  `Box(const unsigned char*, unsigned long)`):
  `packages/tinygltf/repro/default-arg-other-overload/`. Filed concurrently
  as `packages/tinygltf/GENERATOR-default-arg-other-overload.md`, merged
  here.
  - 2026-12-13, at `f08cb03e`: FIXED for tinygltf. The repro prints
    `ManagedBox(Cstring): kind = 2` (C++ 2); in the rebuilt package
    `ManagedValue(Cstring("text"))` is a string Value (`IsString`, not
    `IsBool`), as C++ (`test_deep.jl`).
- 2026-12-13, imath at `f08cb03e`: fixed. The repro (rerun in scratch) writes no `less` row into `replibuild_ctors.cpp`, `rp_H_H` has only `(this, ::Float32)` and `(this, arg1, bits)`, and the repro's own `rp_H_H(p, Bits)` is now a `MethodError` (the call C++ does not have). In imath, `Imath_3_2_half_half(h, 3)` is a `MethodError`, and `half(FromBits, 0x3c00)` gives `0x3c00`.
