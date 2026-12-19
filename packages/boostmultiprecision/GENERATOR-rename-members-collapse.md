# Generator bug: `[wrap.rename]` of member functions of different classes to one name keeps one, and calls it on the other class's objects

> **STATUS:** FIXED in RepliBuild.jl `77e55cee` ("Members of different classes
> under one Julia name take their own class's object"). Verified 2026-12-13 at
> `f08cb03e` by rerunning the repro in scratch: `get_value(A(1)) = 1` and
> `get_value(B(1)) = 101`, as in C++ (it gave 101 for both). The package's
> recipe still keeps the members' long names. Renaming them is not restored,
> because it would change every member lookup in the tests; this is
> recorded in FINDINGS.md.
> **PACKAGE:** boostmultiprecision 1.92.0 (`ce3db86f`)
> **STAGE:** wrap (`[wrap.rename]` → C++ member wrappers' untyped object
> parameter → `_dedup_method_chunks`)
> **KIND:** defect (contradicts docs/src/toml.md "Names", and gives a wrong
> result without an error)
> **BLOCKS:** one short name per operation across the ten `number<>` types.
> With `convert_to<double>`, `assign<double>`, `sign`, `is_zero` … renamed per
> operation, the wrap dropped 90 of them; the recipe keeps the members' long
> names instead (see its `[wrap.rename]` comment).
> **HUB PIN:** none (the members are simply not renamed).
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

Two classes with a member function of the same name and parameters, renamed
to one Julia name, which docs/src/toml.md ("Names") describes as: "Several
functions may be given one name. They become methods of one Julia function,
told apart by their argument types."

```cpp
namespace r {
struct A { int v; int get() const { return v; } };
struct B { int v; int get() const { return 100 + v; } };
inline int free_a(const A& a) { return a.v; }        // control
inline int free_b(const B& b) { return 100 + b.v; }
}
```

```toml
[wrap.rename]
"r_A_get" = "get_value"
"r_B_get" = "get_value"
"r_free_a" = "free_value"
"r_free_b" = "free_value"
```

## Symptom

`repro/rename-members-collapse/run.jl` (`expected-output.txt`):

```
┌ Info: wrap: dropped 1 duplicate method definition(s) — identical Julia name+signature from distinct C++ symbols; last definition kept (precompilation-safe).
│   1 distinct C++ entry point(s) collapsed to one Julia signature — these are now UNREACHABLE:
│     get_value(Any)
│       lost _ZNK1r1A3getEv
└       kept _ZNK1r1B3getEv
methods(get_value):  Method[get_value(this) @ Main.Renmem …]
methods(free_value): Method[free_value(b::Ref{Main.Renmem.B}) …, free_value(a::Ref{Main.Renmem.A}) …]
free_value(A(1)) = 1   free_value(B(1)) = 101   (C++: 1, 101)
get_value(A(1))  = 101   get_value(B(1))  = 101   (C++: 1, 101)
```

The free functions become two methods, as documented. The members become
one, `get_value(this)`, which runs `B::get` on an `A`: a wrong answer (101 for
1), and with differently laid-out classes a read past the object. The wrap
only says so in an `Info`, and the wrapper loads.

On Boost.Multiprecision, the same rename per operation for ten `number<>`
types:

```
┌ Info: wrap: dropped 90 duplicate method definition(s) — …
│   90 distinct C++ entry point(s) collapsed to one Julia signature — these are now UNREACHABLE:
│     mp_is_zero(Any)
│       lost _ZNK5boost14multiprecision6numberINS0_8backends15cpp_int_backendILm256E…7is_zeroEv
│       kept _ZNK5boost14multiprecision6numberINS0_8backends16float128_backendE…7is_zeroEv
│     mp_sign(Any) …   convert_to_double(Any) …   convert_to_longlong(Any) …
```

## Cause

A C++ member wrapper takes its object as an untyped `this` (it accepts a
`Ptr`, a `Ref`, a `Managed` object: docs/src/calling.md "What a pointer
argument accepts"), so the Julia signature of `A::get` and `B::get` is the same
`(Any)`. `[wrap.rename]` (`src/Wrapper/Utils.jl:541`, `_apply_rename!`) gives
both the name, and `_dedup_method_chunks` (`src/Wrapper/Utils.jl:4409`, the
message at 4470) keeps the last. Renaming changed which functions share a
name; nothing checks that renamed members still differ by signature. The
same collapse without a rename needs two classes whose derived names are
equal, which the derived names (class in the name) avoid.

Either the renamed member's object needs a type (`this::Union{Ptr{A}, Ref{A},
Managed…}`), or a rename that merges members of different classes needs
to be refused at wrap time, as a rename to a taken name already is.

## Checked here

- boostmultiprecision 1.92.0: 90 members (9 of each 10) under
  `convert_to_double`, `convert_to_long_double`, `convert_to_int128`,
  `convert_to_uint128`, `convert_to_longlong`, `assign_double`,
  `assign_long_double`, `assign_int128`, `mp_sign`, `mp_is_zero`. The
  recipe's free-function renames (`mp_sqrt`, `mp_add` …, typed `Ref{number_…}`
  parameters) are methods as documented.
