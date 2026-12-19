#!/usr/bin/env julia
# simdjson Hub package — deep behaviour test
#
# Assumes the wrapper is already built (test.jl builds and wraps; this only
# verifies). simdjson 5.4.1 is in the Hub to push the pipeline, so every
# testset aims at one of the mechanisms FINDINGS.md lists:
#
#   * runtime CPU dispatch: the `implementation` objects, the available list,
#     the active implementation, and a virtual call through a base pointer
#   * error_code and error_message(); C++ exceptions (simdjson_error)
#   * padded_string from a Julia String; padded_string::load(path);
#     padded_string_view from a Julia String
#   * simdjson_result<T> returned by value: the value and the error
#   * std::string_view returned by value
#   * the DOM API (dom::parser, element, array, object) and the On-Demand API
#     (ondemand::parser, document, value, forward-only lookup)
#   * how much of the header's inline surface became callable
#
# What the wrapper cannot do is marked @test_broken with the report that
# explains it (a GENERATOR-*.md beside this file, or the existing report in
# another package that already covers the mechanism). A @test_broken that
# starts passing means the engine fixed it: change it to @test.
#
# The C++ answers asserted below were taken from a C++ program compiled
# against the same amalgamation (g++ 16.2, -O2 -std=c++17): cref/ref.cpp and
# cref/pm.cpp beside this file.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/simdjson/test_deep.jl

using Test

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Simdjson.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    using RepliBuild
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end

include(WRAPPER)
import RepliBuild
import JSON

const S = Simdjson
const CxxException = RepliBuild.JITManager.CxxException
const META = JSON.parsefile(joinpath(PKG_DIR, "julia", "compilation_metadata.json"))

# ── Helpers ──────────────────────────────────────────────────────────────────
# Most simdjson values are small plain structs (an element is a tape pointer
# and an index); a member function wants their address.
at(::Type{T}, r::Ref) where {T} = Base.unsafe_convert(Ptr{T}, r)
# A std::string_view returned by value is its struct (`_M_len`, `_M_str`).
view_text(v) = unsafe_string(v._M_str, v._M_len)

# The first document of a dom::parser::parse_many stream: dom::parser::parse
# itself is not bound (ref-qualified, see "DOM"). Returns the root element,
# the stream (to keep alive) and the error.
function dom_root(p, ps)
    st = S.simdjson_dom_parser_parse_many(p, ps)
    st.second == S.SUCCESS || return (nothing, st, st.second)
    it = Ref(S.simdjson_dom_document_stream_begin(
        Ptr{S.simdjson_dom_document_stream}(RepliBuild.CxxObjects.address(st))))
    r = GC.@preserve st it S.simdjson_dom_document_stream_iterator_operatormul(at(S.simdjson_dom_document_stream_iterator, it))
    return (r.first, st, r.second)
end
elem_at(root::S.element, path) = (r = Ref(root); GC.@preserve r S.simdjson_dom_element_at_pointer(at(S.element, r), path))
with_elem(f, e::S.element) = (r = Ref(e); GC.@preserve r f(at(S.element, r)))

# The first document of an ondemand::parser::iterate_many stream, as a value.
function od_root(p, ps)
    st = S.simdjson_fallback_ondemand_parser_iterate_many(p, ps)
    it = Ref(S.simdjson_fallback_ondemand_document_stream_begin(
        Ptr{S.simdjson_fallback_ondemand_document_stream}(RepliBuild.CxxObjects.address(st))))
    dr = GC.@preserve st it S.simdjson_fallback_ondemand_document_stream_iterator_operatormul(
        at(S.simdjson_fallback_ondemand_document_stream_iterator, it))
    d = Ref(dr.first)
    v = GC.@preserve d S.simdjson_fallback_ondemand_document_reference_get_value(at(S.document_reference, d))
    return (Ref(v.first), st, v.second)
end

# Compiled callers.
compiled_double(e::S.element) = with_elem(p -> S.simdjson_dom_element_get_double(p), e)
compiled_throw(e::S.element) = try
    with_elem(p -> S.simdjson_dom_element_operator_double(p), e); nothing
catch err
    err
end

const DOC = """{"a": 1.5, "s": "h\\u00e9llo \\u2713", "arr": [1, 2, 3], "n": -7, "t": true, "u": 18446744073709551615, "obj": {"k": "v", "z": 0}}"""

@testset "simdjson 5.4.1 — deep" begin

# First, before anything parses: the active implementation is still the
# detector object, which picks the best kernel on its first virtual call.
@testset "Runtime CPU dispatch" begin
    det = S.simdjson_internal_atomic_ptr_simdjson_implementation_const_operatorminusgreater(
        S.simdjson_get_active_implementation())
    @test det isa Ptr{S.simdjson_implementation}
    al = S.simdjson_get_available_implementations()
    @test S.simdjson_internal_available_implementation_list_size(al) == 4
    impls = Dict(n => S.simdjson_internal_available_implementation_list_operatorindex(al, n)
                 for n in ("icelake", "haswell", "westmere", "fallback"))
    @test all(p -> p != C_NULL, values(impls))
    for (n, p) in impls
        @test S.simdjson_implementation_name_abi_cxx11(p) == n       # std::string by value: a String
    end
    @test S.simdjson_implementation_description_abi_cxx11(impls["haswell"]) == "Intel/AMD AVX2"
    @test S.simdjson_implementation_supported_by_runtime_system(impls["fallback"]) == true
    best = first(n for n in ("icelake", "haswell", "westmere", "fallback")
                 if S.simdjson_implementation_supported_by_runtime_system(impls[n]))
    # The compile-time kernel of the amalgamation (no -march): fallback.
    @test S.simdjson_implementation_name_abi_cxx11(S.simdjson_builtin_implementation()) == "fallback"
    # A virtual returning a scalar, through the base pointer, runs the
    # detector's override: it detects and answers for the best kernel.
    @test S.simdjson_implementation_required_instruction_sets(det) ==
          S.simdjson_implementation_required_instruction_sets(impls[best])
    # A virtual returning std::string by value through the same pointer is
    # called statically: it reads the detector's own name. C++ prints the best
    # kernel's ("haswell" here). GENERATOR-virtual-class-return-static-dispatch.md
    # 2026-12-13: the mechanism is fixed in RepliBuild.jl 5b8e40da (the forced
    # unit makes the virtual call), but not for simdjson: simdjson::implementation
    # is declared in the amalgamated simdjson.cpp, which the forced unit cannot
    # include (GENERATOR-amalgamation-decl-in-source.md). The wrap now names the
    # four members it still calls by symbol.
    @test S.simdjson_implementation_name_abi_cxx11(det) == "best_supported_detector"
    @test_broken S.simdjson_implementation_name_abi_cxx11(det) == best
    # After detection the active pointer is the best kernel itself.
    now_active = S.simdjson_internal_atomic_ptr_simdjson_implementation_const_operatorminusgreater(
        S.simdjson_get_active_implementation())
    @test S.simdjson_implementation_name_abi_cxx11(now_active) == best
    # A lookup of a name that is not there: NULL, as in C++.
    @test S.simdjson_internal_available_implementation_list_operatorindex(al, "nope") == C_NULL
end

@testset "error_code and error_message" begin
    @test Int(S.NUM_ERROR_CODES) == 34
    @test S.simdjson_error_message(S.SUCCESS) == "SUCCESS: No error"
    @test S.simdjson_error_message(S.INCORRECT_TYPE) == "INCORRECT_TYPE: The JSON element does not have the requested type."
    @test S.simdjson_error_message(S.INSUFFICIENT_PADDING) ==
          "INSUFFICIENT_PADDING: simdjson requires the input JSON string to have at least SIMDJSON_PADDING extra bytes allocated, beyond the string's length. Consider using the simdjson::padded_string class if needed."
    msgs = [S.simdjson_error_message(S.error_code(i)) for i in 0:33]
    @test allunique(msgs)
    @test all(i -> startswith(msgs[i + 1], split(string(S.error_code(i)), '.')[end] * ":"), 0:33)
end

@testset "padded_string from Julia" begin
    s = "{\"k\": \"Zoë ✓ 日本\"}"
    ps = S.Managedpadded_string(s)
    @test S.simdjson_padded_string_size(ps) == ncodeunits(s)
    @test S.simdjson_padded_string_data(ps) == s
    # The bytes are copied: the padded_string does not point at the String.
    @test Ptr{UInt8}(S.simdjson_padded_string_data_ptr(ps)) != pointer(s)
    # padded_string::load(path) returns simdjson_result<padded_string>, held by Julia.
    f = tempname() * ".json"
    write(f, "[1, 2, 3]")
    L = S.simdjson_padded_string_load(f)
    @test L isa RepliBuild.CxxObjects.Owned{S.simdjson_result_simdjson_padded_string}
    @test L.second == S.SUCCESS
    @test unsafe_string(L.first.data_ptr, L.first.viable_size) == "[1, 2, 3]"
    RepliBuild.release!(L)
    @test !RepliBuild.isalive(L)
    @test S.simdjson_padded_string_load(joinpath(tempdir(), "no-such-dir-$(getpid())", "x.json")).second == S.IO_ERROR
    rm(f)
    # padded_string_view(const std::string&) keeps a view of the string it is
    # given. A Julia String reaches it as a temporary std::string the wrapper
    # destroys when the call returns, so the view points at freed memory.
    # GENERATOR-string-temporary-kept-view.md
    # 2026-12-13, RepliBuild.jl 9e767dbe: the module has `std_string(text)`, a
    # std::string that lasts (C++'s named string), and a function whose
    # `const std::string&&` twin C++ deletes refuses a String. C++ keeps the
    # view of a named string: `padded_string_view v(json2); v.data() ==
    # json2.data()` is 1 (cref/pm.cpp). padded_string_view has no deleted
    # twin, so a String still compiles to a temporary there, as
    # `padded_string_view(std::string(...))` does in C++; that read is not asserted.
    long = "{\"key\": \"" * "A"^200 * "\"}"
    ls = S.std_string(long)
    v = Ref(S.padded_string_view())
    GC.@preserve v ls S.simdjson_padded_string_view_padded_string_view(at(S.padded_string_view, v), ls)
    @test v[]._M_len == ncodeunits(long)
    @test GC.@preserve ls unsafe_string(v[]._M_str, v[]._M_len) == long
    # parse_many(const std::string&) beside `parse_many(const std::string&&) = delete`.
    @test_throws ArgumentError S.simdjson_dom_parser_parse_many(S.Managedsimdjson_dom_parser(), "[1]")
end

@testset "DOM: dom::parser" begin
    # The entry points are ref-qualified (`parse(...) &`, `load(...) &`, with
    # the `&&` twins deleted): the forced unit cannot name them. Already
    # reported for [types] instantiate at
    # ../tomlplusplus/GENERATOR-instantiate-ref-qualified.md; here it is the
    # forced unit (FINDINGS.md).
    @test_broken isdefined(S, :simdjson_dom_parser_parse)
    @test_broken isdefined(S, :simdjson_dom_parser_load)
    # parse_many is not ref-qualified, and a one-document stream is a parse.
    p = S.Managedsimdjson_dom_parser()
    ps = S.Managedpadded_string(DOC)
    root, st, err = dom_root(p, ps)
    @test err == S.SUCCESS
    GC.@preserve p ps st begin
        @test with_elem(S.simdjson_dom_element_type, root) == S.OBJECT
        a = elem_at(root, "/a")
        @test a.second == S.SUCCESS
        @test compiled_double(a.first).first == 1.5
        @test with_elem(S.simdjson_dom_element_get_int64, elem_at(root, "/n").first).first == -7
        @test with_elem(S.simdjson_dom_element_get_uint64, elem_at(root, "/u").first).first == typemax(UInt64)
        @test with_elem(S.simdjson_dom_element_get_bool, elem_at(root, "/t").first).first == true
        # operator[] with a key, and a missing key.
        @test with_elem(p -> S.simdjson_dom_element_operatorindex(p, "a"), root).second == S.SUCCESS
        @test with_elem(p -> S.simdjson_dom_element_operatorindex(p, "zz"), root).second == S.NO_SUCH_FIELD
        @test elem_at(root, "/arr/7").second == S.INDEX_OUT_OF_BOUNDS
        @test elem_at(root, "bad pointer").second == S.INVALID_JSON_POINTER
        # Arrays: size, at(), and iteration with begin/end/++/*.
        arr = with_elem(S.simdjson_dom_element_get_array, elem_at(root, "/arr").first)
        @test arr.second == S.SUCCESS
        ar = Ref(arr.first)
        GC.@preserve ar begin
            ap = at(S.simdjson_dom_array, ar)
            @test S.simdjson_dom_array_size(ap) == 3
            @test S.simdjson_dom_array_at(ap, 9).second == S.INDEX_OUT_OF_BOUNDS
            b = Ref(S.simdjson_dom_array_begin(ap)); e = Ref(S.simdjson_dom_array_end(ap))
            out = Int[]
            GC.@preserve b e while !S.simdjson_dom_array_iterator_operatorassignassign(at(S.simdjson_dom_array_iterator, b), at(S.simdjson_dom_array_iterator, e))
                push!(out, with_elem(S.simdjson_dom_element_get_int64, S.simdjson_dom_array_iterator_operatormul(at(S.simdjson_dom_array_iterator, b))).first)
                S.simdjson_dom_array_iterator_operatorplusplus(at(S.simdjson_dom_array_iterator, b))
            end
            @test out == [1, 2, 3]
        end
        # Objects: key/value iteration.
        obj = with_elem(S.simdjson_dom_element_get_object, elem_at(root, "/obj").first)
        or_ = Ref(obj.first)
        GC.@preserve or_ begin
            op = at(S.simdjson_dom_object, or_)
            @test S.simdjson_dom_object_size(op) == 2
            b = Ref(S.simdjson_dom_object_begin(op)); e = Ref(S.simdjson_dom_object_end(op))
            keys_ = String[]
            GC.@preserve b e while !S.simdjson_dom_object_iterator_operatorassignassign(at(S.simdjson_dom_object_iterator, b), at(S.simdjson_dom_object_iterator, e))
                push!(keys_, view_text(S.simdjson_dom_object_iterator_key(at(S.simdjson_dom_object_iterator, b))))
                S.simdjson_dom_object_iterator_operatorplusplus(at(S.simdjson_dom_object_iterator, b))
            end
            @test keys_ == ["k", "z"]
        end
    end
    # A malformed document: the error comes back in the result.
    bad = S.Managedpadded_string("{\"a\": [1, 2,, }")
    _, st2, err2 = dom_root(p, bad)
    @test err2 != S.SUCCESS
    @test S.simdjson_error_message(err2) isa String
end

@testset "simdjson_result<T>: the value and the error" begin
    p = S.Managedsimdjson_dom_parser()
    ps = S.Managedpadded_string(DOC)
    root, st, err = dom_root(p, ps)
    GC.@preserve p ps st begin
        # simdjson_result<double> is a struct of its std::pair base: `first`
        # is the value, `second` the error_code. Both readable, as in C++'s
        # `auto [v, e] = ...`.
        r = with_elem(S.simdjson_dom_element_get_double, elem_at(root, "/a").first)
        @test r isa S.simdjson_result_double
        @test fieldnames(typeof(r))[1:2] == (:first, :second)
        @test (r.first, r.second) == (1.5, S.SUCCESS)
        # The wrong type: the error, and C++'s value-initialised payload.
        w = with_elem(S.simdjson_dom_element_get_double, elem_at(root, "/s").first)
        @test w.second == S.INCORRECT_TYPE
        @test with_elem(S.simdjson_dom_element_get_int64, elem_at(root, "/a").first).second == S.INCORRECT_TYPE
        @test with_elem(S.simdjson_dom_element_get_int64, elem_at(root, "/u").first).second == S.NUMBER_OUT_OF_RANGE
        # simdjson_result<T>'s own members (error(), value(), get(T&) &&) are
        # members of a class template's specialization: the wrap says to list
        # it in [types] templates, and that stops the build (simdjson_result's
        # rvalue conversion operator is ill-formed for every T on purpose).
        # Already reported: ../eigen/GENERATOR-class-template-member-static-assert.md
        @test_broken isdefined(S, :simdjson_simdjson_result_double_error)
        @test_broken isdefined(S, :simdjson_simdjson_result_double_value)
    end
end

@testset "std::string_view returned by value" begin
    p = S.Managedsimdjson_dom_parser()
    ps = S.Managedpadded_string(DOC)
    root, st, err = dom_root(p, ps)
    GC.@preserve p ps st begin
        g = with_elem(S.simdjson_dom_element_get_string, elem_at(root, "/s").first)
        @test g.second == S.SUCCESS
        # As docs/src/calling.md says: a returned view is its pointer and
        # length, not a String. The text is there, unescaped, non-ASCII intact.
        @test g.first isa S.basic_string_view_char_std_char_traits_char
        @test view_text(g.first) == "héllo ✓"
        # The view points into the parser's string buffer, not the input.
        @test !(UInt(g.first._M_str) in UInt(pointer(DOC)):UInt(pointer(DOC) + ncodeunits(DOC)))
        # The conversion operator's view, the same struct.
        @test view_text(with_elem(S.simdjson_dom_element_operator_std_basic_string_view_char_std_char_traits_char,
                                  elem_at(root, "/s").first)) == "héllo ✓"
        # A string with a NUL inside keeps it (a view has a length). A second
        # parser: parsing again with `p` would end `root`'s document, as in C++.
        p2 = S.Managedsimdjson_dom_parser()
        ps2 = S.Managedpadded_string("[\"a\\u0000b\"]")
        r2, st2, _ = dom_root(p2, ps2)
        GC.@preserve p2 ps2 st2 begin
            v = with_elem(S.simdjson_dom_element_get_string, elem_at(r2, "/0").first)
            @test view_text(v.first) == "a\0b"
        end
    end
end

@testset "On-Demand: ondemand::parser" begin
    # iterate() is ref-qualified like dom::parser::parse, and so are
    # array::begin() and object::begin(): not bound (see "DOM: dom::parser").
    @test_broken isdefined(S, :simdjson_fallback_ondemand_parser_iterate)
    @test_broken isdefined(S, :simdjson_fallback_ondemand_array_begin)
    # value::get_string(bool) shares its name with a member function template
    # (get_string(string_type&, bool)): the forced unit's overload pick cannot
    # deduce through that set. Already reported for [types] instantiate at
    # ../eigen/GENERATOR-instantiate-overload-with-template.md; here it is the
    # forced unit (FINDINGS.md).
    # 2026-12-13: fixed in RepliBuild.jl 94cb5a33 for get_string(bool); value
    # checked below against cref/od.cpp. C++'s `get_string()` (the default
    # argument left out) is still not bound: the default-argument row names the
    # member through the same overload set (third site of
    # ../eigen/GENERATOR-instantiate-overload-with-template.md; repro/default-arg-beside-template/).
    @test isdefined(S, :simdjson_fallback_ondemand_value_get_string)
    @test_broken hasmethod(S.simdjson_fallback_ondemand_value_get_string, Tuple{Ptr{S.value}})
    p = S.Managedsimdjson_fallback_ondemand_parser()
    ps = S.Managedpadded_string("""{"x": [10, 20, 30], "name": "zoë", "pi": 3.25, "s": "txt"}""")
    vr, st, err = od_root(p, ps)
    @test err == S.SUCCESS
    GC.@preserve p ps st vr begin
        vp = at(S.value, vr)
        @test S.simdjson_fallback_ondemand_value_type(vp).first == S.json_type_object
        pi_ = Ref(S.simdjson_fallback_ondemand_value_find_field(vp, "pi").first)
        @test (GC.@preserve pi_ S.simdjson_fallback_ondemand_value_get_double(at(S.value, pi_))).first == 3.25
        s = S.simdjson_fallback_ondemand_value_find_field(vp, "s")
        @test s.second == S.SUCCESS
        sr = Ref(s.first)
        GC.@preserve sr begin
            # get_wobbly_string() is bound: a string_view struct again.
            @test view_text(S.simdjson_fallback_ondemand_value_get_wobbly_string(at(S.value, sr)).first) == "txt"
            # A string value as a double: C++ throws simdjson_error.
            @test_throws CxxException S.simdjson_fallback_ondemand_value_operator_double(at(S.value, sr))
        end
        # Forward-only: "x" came before "s", so an ordered lookup now fails,
        # as it does in C++ (find_field never goes back).
        @test S.simdjson_fallback_ondemand_value_find_field(vp, "x").second == S.NO_SUCH_FIELD
    end
    # get_string(false) on "name": C++ gives zoë, SUCCESS (cref/od.cpp).
    p2 = S.Managedsimdjson_fallback_ondemand_parser()
    vr2, st2, _ = od_root(p2, ps)
    GC.@preserve p2 ps st2 vr2 begin
        nm = Ref(S.simdjson_fallback_ondemand_value_find_field(at(S.value, vr2), "name").first)
        g = GC.@preserve nm S.simdjson_fallback_ondemand_value_get_string(at(S.value, nm), false)
        @test g.second == S.SUCCESS
        @test view_text(g.first) == "zoë"
    end
end

@testset "C++ exceptions: simdjson_error" begin
    p = S.Managedsimdjson_dom_parser()
    ps = S.Managedpadded_string(DOC)
    root, st, err = dom_root(p, ps)
    GC.@preserve p ps st begin
        s = elem_at(root, "/s").first
        e = compiled_throw(s)
        @test e isa CxxException
        @test sprint(showerror, e) == "C++ exception: INCORRECT_TYPE: The JSON element does not have the requested type."
        # 200 times from compiled code, and the next call is fine.
        @test all(_ -> compiled_throw(s) isa CxxException, 1:200)
        @test compiled_double(elem_at(root, "/a").first).first == 1.5
        # A simdjson_error made from Julia, and its what().
        x = S.Managedsimdjson_error(S.NO_SUCH_FIELD)
        @test S.simdjson_simdjson_error_what(x) == S.simdjson_error_message(S.NO_SUCH_FIELD)
        # The thrown object's error_code is only in the text: the exception
        # crosses as its what(). Already reported:
        # ../poco/GENERATOR-exception-object-dropped.md
        @test_broken hasproperty(e, :error)
    end
end

@testset "How much of the inline surface is callable" begin
    im = META["inline_methods"]
    @test length(im["forced"]) >= 500
    reason(r) = String(r["reason"])
    refq = count(r -> occursin(r"^_ZNK?[RO]", String(r["symbol"])), im["skipped"])
    @test refq >= 700           # ref-qualified members the forced unit cannot name
    @test count(r -> startswith(reason(r), "declared in no header the unit can include"), im["skipped"]) > 0
    # Classes the library's own source declares (the amalgamated
    # simdjson.cpp carries every declaration inline) get no forced members:
    # the unit includes headers only. GENERATOR-amalgamation-decl-in-source.md
    nohdr = Set(String(r["class"]) for r in im["skipped"]
                if startswith(reason(r), "declared in no header the unit can include"))
    @test_broken isempty(nohdr)
    # [types] records warns that eight classes it made visible have no
    # definition, though every one is defined (keyed by its scoped name).
    # Already reported (another trigger): ../boostmultiprecision/GENERATOR-records-typedef-warning.md
    # 2026-12-13: fixed in RepliBuild.jl a1c43165. The build asks the compiler
    # which type each entry names and writes the answers beside the records
    # unit (.replibuild_cache/replibuild_records.json); the check is made with
    # them, as the build makes it, over all 13 of the recipe's entries. The
    # rebuild prints no "still have no definition" line. (The old check called
    # `_invisible_records` without the answers, which it now needs.)
    @test haskey(META["struct_definitions"], "simdjson::dom::parser")
    spellings = JSON.parsefile(joinpath(PKG_DIR, ".replibuild_cache", "replibuild_records.json"))
    recs = RepliBuild.TOML.parsefile(joinpath(PKG_DIR, "replibuild.toml"))["types"]["records"]
    @test length(recs) == 13 && all(r -> haskey(spellings, r), recs)
    @test isempty(RepliBuild.Compiler._invisible_records(recs, META["struct_definitions"]; spellings = spellings))
end

end
