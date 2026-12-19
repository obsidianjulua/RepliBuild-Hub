# Generator gap: a virtual member that returns a class by value (`std::string`) is called statically through a base pointer, and returns the base's answer without a word

> **STATUS:** FIXED in RepliBuild.jl `5b8e40da` "Make virtual calls with a
> record by value through the vtable" (in `main` at `f08cb03e`), for the
> mechanism. Verified 2026-12-13: `repro/virtual-class-return-static-dispatch/run.jl`
> rerun on a scratch copy prints `name() through the base pointer: "fast"`
> (C++ "fast"). NOT fixed in simdjson itself: `simdjson::implementation` is
> declared in the amalgamated `simdjson.cpp`, so the forced unit makes no
> vtable row for `name()`/`description()` (GENERATOR-amalgamation-decl-in-source.md,
> still open); the wrap now names the four members it still calls by symbol,
> and `test_deep.jl` keeps the right answer `@test_broken`. A member template
> of the same name also stops the row
> (../eigen/GENERATOR-instantiate-overload-with-template.md, third site).
> **PACKAGE:** simdjson 5.4.1 (`e1aec421`)
> **STAGE:** thunk generation (`FunctionGen`, the vcall gate)
> **KIND:** unbuilt (ledger, RepliBuild.jl `CLAUDE.md:4689`: "vcall for
> struct-shaped virtual signatures (these keep static dispatch …)"). What is
> not in the ledger is that the call is still made, with no warning, and
> returns a wrong result.
> **BLOCKS:** simdjson's `implementation::name()` and `description()` (both
> `virtual std::string … const`) through `get_active_implementation()`: the
> one place a user asks which kernel runtime dispatch chose.
> **HUB PIN:** none. `test_deep.jl` "Runtime CPU dispatch" asserts the wrong
> answer and marks the right one `@test_broken`.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

```cpp
class Impl {
public:
    virtual ~Impl();
    virtual std::string name() const;   // a class returned by value: sret
    virtual int code() const;           // a scalar
};
class Fast : public Impl {
public:
    std::string name() const override;  // "fast"
    int code() const override;          // 2
};
const Impl* active();                   // returns a Fast as an Impl*
```

## Symptom

`repro/virtual-class-return-static-dispatch/run.jl`; C++ (`ref.cpp`) prints
`fast 2`:

```
code() through the base pointer: 2   (C++: 2)
name() through the base pointer: "base"   (C++: "fast")
```

On simdjson, before the first parse the active implementation is the
detector object, whose `name()` override detects and forwards to the best
kernel:

```julia
det = S.simdjson_internal_atomic_ptr_simdjson_implementation_const_operatorminusgreater(S.simdjson_get_active_implementation())
S.simdjson_implementation_required_instruction_sets(det)  # 0x74: haswell's set — vcall, override ran
S.simdjson_implementation_name_abi_cxx11(det)              # "best_supported_detector" — static call
```

C++ `get_active_implementation()->name()` gives `"haswell"` on this machine.
The scalar virtual dispatches correctly from the same pointer; the
`std::string` one runs `implementation::name()`, which returns the
detector's own `_name`.

## Cause

`src/IRGen/ir_gen/FunctionGen.jl:1926-1936`: "The vcall lowering does no
sret/packed ABI coercion, so only scalar/pointer signatures are eligible;
struct-shaped ones keep the direct-call path". The direct call is
`p->Class::method()`. Nothing in the wrap output or the wrapper's docstring
says the call is static, so the result looks right.

Two smaller things would each help before the vcall lowering learns sret:
the wrap could name these functions (as it names refusals), or a
struct-shaped virtual could be refused instead of called statically.

## Smallest reproduction

`repro/virtual-class-return-static-dispatch/` (`impl.h`, `impl.cpp`,
`ref.cpp`, `run.jl`).

## Checked here

- simdjson 5.4.1: `implementation::name()`, `implementation::description()`
  through the detector (the active implementation before first use).
- 2026-12-13, simdjson at `f08cb03e`: repro fixed; simdjson's own
  `implementation::name()` through the detector still "best_supported_detector"
  (C++ "haswell"), now for the amalgamation reason above, and said by the wrap.
