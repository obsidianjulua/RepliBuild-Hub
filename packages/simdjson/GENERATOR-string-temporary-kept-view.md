# Generator bug: a Julia `String` passed where C++ takes `const std::string&` becomes a temporary the wrapper destroys at return, so a callee that keeps a view of it dangles — including where C++ deletes the `&&` overload to forbid exactly that

> **STATUS:** FIXED in RepliBuild.jl `9e767dbe` "Refuse a Julia string where
> C++ deletes the temporary; add a lasting std::string" (with `8936a1e1`; in
> `main` at `f08cb03e`). Verified 2026-12-13: `repro/string-temporary-kept-view/run.jl`
> rerun on a scratch copy stops at `mini_Keep_hold(kp, s)` with "ArgumentError:
> mini_Keep_hold keeps a reference to the std::string it is given (C++ deletes
> its overload for a temporary …). Make one that lasts, `s =
> Keeprepro.std_string(text)`", and the wrap says so. In simdjson the seven
> `parse_many` / `iterate_many` `std::string` bodies refuse a String, and
> `padded_string_view(Simdjson.std_string(long))` reads back the 211 bytes
> (`test_deep.jl`). `padded_string_view(const std::string&)` has no deleted
> twin, so a String there is still a temporary, as `padded_string_view(std::string(…))`
> is in C++; the engine's manual says so. The repro's run.jl still passes a
> String, so it now ends at that ArgumentError (kept as is).
> **PACKAGE:** simdjson 5.4.1 (`e1aec421`)
> **STAGE:** wrap (GeneratorCpp's `std::string` parameter plan) and the
> runtime (`StdStrings.string_arg` / `release!`)
> **KIND:** defect. The wrapper makes, from a Julia `String`, the call C++
> refuses to compile (`f(const std::string&&) = delete`), and the object it
> builds is left pointing at freed memory with no error.
> **BLOCKS:** in simdjson, `padded_string_view(const std::string&)` (the
> view is wrong from the moment the constructor returns) and
> `dom::parser::parse_many(const std::string&[, …])` (three overloads; the
> returned `document_stream` would read the freed buffer; today it stops
> earlier with `INSUFFICIENT_PADDING`, because the temporary has no spare
> capacity). Any class that stores `s.data()` of a `const std::string&` it
> is given is the same: views, parsers, tokenizers, string interners keyed
> by pointer.
> **HUB PIN:** none. `test_deep.jl` "padded_string from Julia" marks the
> view's bytes `@test_broken`; the package's own tests use
> `padded_string(const std::string&)`, which copies.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

```cpp
class Keep {
public:
    void hold(const std::string& s) noexcept { p_ = s.data(); n_ = s.size(); }
    void hold(const std::string&& s) = delete;   // a temporary would dangle
    const char* data() const noexcept { return p_; }
    size_t length() const noexcept { return n_; }
private:
    const char* p_; size_t n_;
};
```

In C++ `k.hold(s)` with a named string compiles and `k.hold(std::string(…))`
does not (`check.cpp`: "call to deleted member function 'hold'").

## Symptom

`repro/string-temporary-kept-view/run.jl`:

```
length kept: 300  read back == the String passed: false  first bytes: "ZZZZZZZZZZZZ"
```

simdjson (`test_deep.jl`, and run by hand):

```julia
v = Ref(S.padded_string_view())
S.simdjson_padded_string_view_padded_string_view(ptr(v), long)   # long::String, 211 bytes
v[]._M_str == pointer(long)                                      # false: the temporary's buffer
unsafe_string(v[]._M_str, v[]._M_len) == long                    # false, right after the call
# after 256 mallocs: first bytes "\0\0\0\0\0\0\0\0\0\xf0\xff\xff\xff\xff\xff\xff"
```

and `dom::parser::parse_many(p, json::String)` returns `INSUFFICIENT_PADDING`
where C++ with a `std::string` built by concatenation (capacity 620 for 320
bytes) returns `SUCCESS` (`cref/pm.cpp` in the session; the stream it returns
would point at the destroyed temporary).

## Cause

`src/Wrapper/Cpp/GeneratorCpp.jl:6627-6651` plans every `std::string` /
`const std::string&` parameter as a string built before the call
(`StdStrings.string_arg`, `src/Runtime/StdStrings.jl:298-320`), and
`:6779` ends it in the `finally` around the call. That is right for a callee
that only reads the string during the call, which is most of them, and wrong
for one that keeps `s.data()`. The wrap has the signal for the clearest
case: the deleted `const std::string&&` twin of the same member (its DIE is
`DW_AT_deleted`), which C++ libraries write precisely to say "this one keeps
a view". It is passed over.

What would settle it: where the `&&` twin is deleted, take only a
`CppString` (or another held object) at that position, not a Julia
`String`; or build the `std::string` as a held `Owned` the caller keeps,
the way a by-value class argument is held.

## Smallest reproduction

`repro/string-temporary-kept-view/` (`keep.h`, `keep.cpp`, `check.cpp`,
`run.jl`).

## Checked here

- simdjson 5.4.1: `padded_string_view(const std::string&)` (wrong bytes at
  return), `dom::parser::parse_many(const std::string&)` and its two
  `batch_size`/`format` overloads (INSUFFICIENT_PADDING; would dangle).
- 2026-12-13, simdjson at `f08cb03e`: fixed as above.
