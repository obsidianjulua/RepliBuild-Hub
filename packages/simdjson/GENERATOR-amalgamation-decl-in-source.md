# Generator gap: a class declared only in the library's own source file (an amalgamated `.cpp`) gets no forced inline constructors or members

> **STATUS:** OPEN. Re-checked 2026-12-13 at RepliBuild.jl `f08cb03e`: the
> repro rerun on a scratch copy still gives the split build `Counter`'s three
> functions and the amalgamated build none; simdjson's rebuild still reports
> "68 class(es) with an inline constructor left undefined, declared in no
> header the unit can include". It now also costs the vtable rows of
> `5b8e40da`: `implementation::name()`/`description()` stay calls by symbol
> (GENERATOR-virtual-class-return-static-dispatch.md).
> **PACKAGE:** simdjson 5.4.1 (`e1aec421`), built from upstream's
> amalgamation `singleheader/simdjson.cpp`
> **STAGE:** build, the forced unit's plans (`_inline_constructor_plan`,
> `_inline_method_plan`)
> **KIND:** unbuilt (the plan includes headers only, by file extension; a
> declaration in a `.cpp` is treated as "no header")
> **BLOCKS:** in simdjson, 978 inline member rows and 167 inline constructor
> rows of 74 classes. Nearly all are the kernels' internal classes; the
> public API escapes it here only because its classes are either `[types]
> records` (whose unit adds `simdjson.h` to their `decl_files`) or emitted by
> the library anyway. Any amalgamated C++ library whose public classes the
> amalgamated source itself uses (so the records unit cannot add a header)
> loses their whole inline API.
> **HUB PIN:** none. The recipe compiles the amalgamation as upstream
> recommends and lists only records the build cannot see; it does not add
> records to supply headers for the classes the source declares.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

An amalgamation: one `.cpp` file that carries every declaration of the
library inline (the amalgamation script pastes the headers into it), shipped
with a header that holds the same declarations for users. SQLite-style C
libraries, simdjson, and other single-file C++ distributions are built this
way.

```cpp
// amal.cpp — the library's only source, declarations included
namespace amal {
class Counter {
public:
    Counter() : n_(0) {}
    explicit Counter(int start) : n_(start) {}
    int bump() { return ++n_; }
    int get() const { return n_; }
private:
    int n_;
};
int library_version();
}
namespace amal { int library_version() { Counter c(6); return c.bump(); } }
```

`amal.h` beside it holds the same class; the recipe names it in `[wrap]
shim_headers`.

## Symptom

`repro/amalgamation-decl-in-source/run.jl` builds the same class twice, as
`amal.cpp` alone (the amalgamation) and as `amal.h` + an `amal.cpp` that
includes it (the control):

```
split        library_version() = 7   Counter functions: ["Counter", "amal_Counter_Counter", "amal_Counter_bump", "amal_Counter_get"]
  wrap: 1 class(es) with an inline constructor left undefined, declared in no header the unit can include (/…/amalgamated/amal.cpp): Counter
  wrap: 1 class(es) with an inline member function left undefined, declared in no header the unit can include: Counter
amalgamated  library_version() = 7   Counter functions: ["Counter"]
```

On simdjson (`julia/compilation_metadata.json`, `inline_methods.skipped` and
`inline_constructors.skipped`):

```
wrap: 68 class(es) with an inline constructor left undefined, declared in no header the unit can include (/…/deps/simdjson/singleheader/simdjson.cpp): adjusted_mantissa, allocated_array<unsigned char>, …, atomic_ptr<const simdjson::implementation>, available_implementation_list, …
wrap: 74 class(es) with an inline member function left undefined, declared in no header the unit can include: …
```

`[wrap] shim_headers = ["singleheader/simdjson.h"]` is in the recipe and
does not help: the plan decides "no header" from the record's `decl_files`
before the umbrella is consulted.

## Cause

`src/Builder/Compiler.jl:3765` (`_HEADER_EXTENSIONS`) and `:3774-3778`
(`_inline_ctor_headers_of`) keep only a record's `decl_files` that end in a
header extension (or have none). A record declared only in `simdjson.cpp`
has none left, and `:3812-3817` / `:3999-4003` skip every row of it with
"declared in no header the unit can include". Including the `.cpp` would
redefine the library (the `_foreign_strong_definitions` check exists for
that), so the rule is right for a class private to one source file; it is
wrong for an amalgamation, whose shipped header declares the same class.

What would settle it in the engine: when `[wrap] shim_headers` (or
`template_headers`) is given, try the record against those headers the way
the unit already probes a header alone (`generate_inline_definitions`'s
header check), and keep the rows when the class compiles there.

## Smallest reproduction

`repro/amalgamation-decl-in-source/` (`amalgamated/` and `split/`, same
class; `julia --project=<RepliBuild.jl> run.jl`).

## Checked here

- simdjson 5.4.1, amalgamation: 978 member rows, 167 constructor rows, 74
  classes. The 13 rows on public classes (`dom::document`'s members and
  constructors, the `implementation` constructors) are bound anyway or
  abstract; the rest are kernel internals.
- 2026-12-13, simdjson at `f08cb03e`: still open (above).
