#!/usr/bin/env julia
# jsoncpp Hub package — deep behaviour test
#
# Assumes the wrapper is already built (test.jl builds and wraps; this only
# verifies). Exercises JsonCpp 1.9.8 the way a user would, through the
# generated module, from top level and from compiled functions:
#
#   * parse from a Julia String: Json::Reader::parse(const std::string&, Value&),
#     and the stream-free CharReader::parse(begin, end, Value*, String* errs);
#     non-ASCII text; a malformed document (false + formatted errors)
#   * build a Json::Value from Julia: numbers, booleans, text, append, members
#   * read it back: asString/asInt/asDouble/asBool, size, isMember,
#     getMemberNames() as a Vector{String}, operator[] with a String and an
#     integer, and which C++ overload of operator[] each Julia call reaches
#   * write it out: toStyledString(), Json::writeString with a StreamWriterBuilder
#   * errors: a C++ exception (asInt() on a string) is a Julia error, and the
#     next call is fine
#   * lifetime: values returned by value are held and ended by Julia; memory
#     stays flat over thousands of them (glibc's mallinfo2)
#
# What the wrapper cannot do yet is marked @test_broken, with the reason in
# GENERATOR-wrapper-audit-4.6.1.md beside this file. A @test_broken that starts
# passing means the engine fixed it: change it to @test.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/jsoncpp/test_deep.jl

using Test

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Jsoncpp.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    using RepliBuild
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end

include(WRAPPER)
import RepliBuild

const J = Jsoncpp
const CxxException = RepliBuild.JITManager.CxxException

# ── Helpers ──────────────────────────────────────────────────────────────────
# A Json::Value built from Julia lives in memory the caller provides (the
# constructor wrappers are placement constructors); `free_value` runs the
# destructor and frees the memory.
alloc(::Type{T}) where {T} = Ptr{T}(Libc.malloc(J.struct_size(nameof(T))))
function new_value(args...)
    p = alloc(J.Value)
    J.Json_Value_Value(p, args...)
    return p
end
free_value(p::Ptr{J.Value}) = (J.Json_Value_destroy_Value(p); Libc.free(p); nothing)

# Text into a Json::Value. `Value(p, s::String)` is ambiguous between
# Value(const char*) and Value(const String&) (Finding 2 of the audit), so the
# String is passed as the Cstring the `const char*` overload takes.
text_value(s::String) = GC.@preserve s new_value(Base.unsafe_convert(Cstring, s))

# The one Json::Reader of this file: its destructor is implicit and inline, so
# the library has no symbol for it and nothing can end a Reader (audit, "known and
# unbuilt"). One Reader is reused for every parse.
const READER = let r = alloc(J.Reader)
    J.Json_Reader_Reader(r)
    r
end
parse_doc(s::AbstractString, root::Ptr{J.Value}) = J.Json_Reader_parse(READER, s, root)

# Which C++ function a Julia call reaches: the method Julia picks for these
# argument types, and the thunk its body calls.
const WRAPPER_LINES = readlines(WRAPPER)
function reached(f, types::Type...)
    m = which(f, Tuple{types...})
    for l in WRAPPER_LINES[m.line:min(end, m.line + 8)]
        mm = match(r"_FPTR_(_Z\w+?)\[\]|\"_mlir_ciface_(_Z\w+?)_thunk", l)
        mm === nothing || return String(something(mm.captures[1], mm.captures[2]))
    end
    return nothing
end

# What the C library has allocated and not freed (glibc's mallinfo2).
struct MallInfo2
    arena::Csize_t; ordblks::Csize_t; smblks::Csize_t; hblks::Csize_t; hblkhd::Csize_t
    usmblks::Csize_t; fsmblks::Csize_t; uordblks::Csize_t; fordblks::Csize_t; keepcost::Csize_t
end
function allocated()
    Sys.islinux() || return nothing
    GC.gc(); GC.gc()
    return Int(ccall(:mallinfo2, MallInfo2, ()).uordblks)
end

const DOC = """{"name": "Zoë ✓ 日本", "n": 42, "x": 2.5, "ok": true, "arr": [1, 2, 3], "obj": {"k": "v"}}"""

# Compiled callers: every call below also runs from inside a function.
compiled_parse(s, root) = parse_doc(s, root)
compiled_name(root) = J.Json_Value_asString_abi_cxx11(J.Json_Value_operatorindex(root, "name"))
compiled_sum(arr) = sum(J.Json_Value_asInt(J.Json_Value_operatorindex(arr, Cuint(i))) for i in 0:J.Json_Value_size(arr)-1)
compiled_members(root) = J.Json_Value_getMemberNames_abi_cxx11(root)
compiled_styled(root) = J.Json_Value_toStyledString_abi_cxx11(root)
# The loops of the lifetime check, at top level so they compile once.
get_k(src, d) = J.Json_Value_get(src, "k", d)
hold_n(src, d, n) = [get_k(src, d) for _ in 1:n]
release_all(h) = foreach(RepliBuild.release!, h)
churn(src, d, n) = (s = 0; for _ in 1:n; s += length(J.Json_Value_asString_abi_cxx11(get_k(src, d))); end; s)
# Each returns nothing that holds the values, so the test's own frame cannot
# keep them alive.
function held_then_released(src, d, n, a0)
    held = hold_n(src, d, n)
    grown = allocated() - a0
    release_all(held)
    return grown, all(h -> !RepliBuild.isalive(h), held)
end
dropped_for_collector(src, d, n) = (hold_n(src, d, n); nothing)
compiled_asint_error(v) = try
    J.Json_Value_asInt(v); nothing
catch e
    e
end

@testset "jsoncpp 1.9.8 — deep" begin

@testset "Parse a Julia String" begin
    root = new_value()
    @test parse_doc(DOC, root) == true
    @test J.Json_Value_type(root) == J.objectValue
    @test J.Json_Value_size(root) == 6
    # Non-ASCII text survives the round trip byte for byte.
    @test J.Json_Value_asString_abi_cxx11(J.Json_Value_operatorindex(root, "name")) == "Zoë ✓ 日本"
    @test compiled_name(root) == "Zoë ✓ 日本"
    # A document with a NUL in a string: a std::string parameter carries it.
    nul = new_value()
    @test parse_doc("[\"a\\u0000b\"]", nul) == true
    @test J.Json_Value_asString_abi_cxx11(J.Json_Value_operatorindex(nul, Cuint(0))) == "a\0b"
    free_value(nul)
    # From compiled code.
    r2 = new_value()
    @test compiled_parse("""{"k": [10, 20, 30]}""", r2) == true
    @test compiled_sum(J.Json_Value_operatorindex(r2, "k")) == 60
    free_value(r2)
    free_value(root)
end

@testset "A malformed document" begin
    bad = new_value()
    @test parse_doc("""{"a": [1, 2,, }""", bad) == false
    @test J.Json_Reader_good(READER) == false
    msg = J.Json_Reader_getFormattedErrorMessages_abi_cxx11(READER)
    @test msg isa String
    @test occursin("* Line 1, Column 13", msg)
    @test occursin("Syntax error: value, object or array expected.", msg)
    # The same Reader parses the next good document.
    @test parse_doc("[true]", bad) == true
    @test J.Json_Reader_good(READER) == true
    free_value(bad)
end

@testset "Stream-free CharReader::parse" begin
    crb = alloc(J.CharReaderBuilder)
    J.Json_CharReaderBuilder_CharReaderBuilder(crb)
    # CharReader has a virtual destructor, so Julia can own it.
    cr = J.ManagedCharReader(J.Json_CharReaderBuilder_newCharReader(crb))
    out = new_value()
    s = """{"a": [1, 2.5, "x"], "b": null}"""
    # `String* errs` is passed as NULL: a std::string the function writes is
    # not converted (known, unbuilt; audit, "known and unbuilt").
    @test (GC.@preserve s J.Json_CharReader_parse(cr, pointer(s), pointer(s) + ncodeunits(s), out, C_NULL)) == true
    @test J.Json_Value_size(J.Json_Value_operatorindex(out, "a")) == 3
    @test J.Json_Value_type(J.Json_Value_operatorindex(out, "b")) == J.nullValue
    bad = "[1, 2"
    @test (GC.@preserve bad J.Json_CharReader_parse(cr, pointer(bad), pointer(bad) + ncodeunits(bad), out, C_NULL)) == false
    free_value(out)
    J.Json_CharReaderBuilder_destroy_CharReaderBuilder(crb); Libc.free(crb)
end

@testset "Read back" begin
    root = new_value()
    @test parse_doc(DOC, root) == true
    at(k) = J.Json_Value_operatorindex(root, k)
    @test J.Json_Value_asInt(at("n")) == 42
    @test J.Json_Value_asDouble(at("x")) == 2.5
    @test J.Json_Value_asDouble(at("n")) == 42.0
    @test J.Json_Value_asBool(at("ok")) == true
    @test J.Json_Value_isMember(root, "arr") == true
    @test J.Json_Value_isMember(root, "nope") == false
    # Value::Members (std::vector<std::string>) is a Vector{String}.
    names = J.Json_Value_getMemberNames_abi_cxx11(root)
    @test names isa Vector{String}
    @test names == ["arr", "n", "name", "obj", "ok", "x"]
    @test compiled_members(root) == names
    # ...and the C++ vector itself under `_held`, ended by Julia.
    held = J.Json_Value_getMemberNames_abi_cxx11_held(root)
    @test held isa RepliBuild.CxxObjects.Owned
    RepliBuild.release!(held)
    @test !RepliBuild.isalive(held)
    # operator[] with an integer index: an int and an ArrayIndex (unsigned).
    arr = at("arr")
    @test J.Json_Value_size(arr) == 3
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(arr, Cint(1))) == 2
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(arr, Cuint(2))) == 3
    @test J.Json_Value_asString_abi_cxx11(J.Json_Value_operatorindex(at("obj"), "k")) == "v"
    # A member read with a default: Value::get(key, default) returns a Value
    # by value, held by Julia.
    d = new_value(Int32(-1))
    g = J.Json_Value_get(root, "n", d)
    @test g isa RepliBuild.CxxObjects.Owned{J.Value}
    @test J.Json_Value_asInt(g) == 42
    @test J.Json_Value_asInt(J.Json_Value_get(root, "missing", d)) == -1
    free_value(d)
    free_value(root)
end

@testset "operator[]: which C++ overload each Julia call reaches" begin
    P = Ptr{J.Value}
    CONST_STR   = "_ZNK4Json5ValueixERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEE"
    CONST_CSTR  = "_ZNK4Json5ValueixEPKc"
    CONST_INT   = "_ZNK4Json5ValueixEi"
    CONST_UINT  = "_ZNK4Json5ValueixEj"
    CONST_VIEW  = "_ZNK4Json5ValueixESt17basic_string_viewIcSt11char_traitsIcEE"
    nonconst(s) = "_ZN" * s[5:end]
    # A Julia String reaches operator[](const String&); a Cstring or a byte
    # pointer reaches operator[](const char*): the `const char*` method's key
    # is `::Any`, the std::string method's names AbstractString, and the more
    # specific wins.
    @test reached(J.Json_Value_operatorindex, P, String) in (CONST_STR, nonconst(CONST_STR))
    @test reached(J.Json_Value_operatorindex, P, SubString{String}) in (CONST_STR, nonconst(CONST_STR))
    @test reached(J.Json_Value_operatorindex, P, Cstring) in (CONST_CSTR, nonconst(CONST_CSTR))
    @test reached(J.Json_Value_operatorindex, P, Ptr{UInt8}) in (CONST_CSTR, nonconst(CONST_CSTR))
    @test reached(J.Json_Value_operatorindex, P, Cint) in (CONST_INT, nonconst(CONST_INT))
    @test reached(J.Json_Value_operatorindex, P, Cuint) in (CONST_UINT, nonconst(CONST_UINT))
    @test reached(J.Json_Value_operatorindex, P, J.basic_string_view_char_std_char_traits_char) in
          (CONST_VIEW, nonconst(CONST_VIEW))
    # The StaticString overload has no const twin.
    @test reached(J.Json_Value_operatorindex, P, Ref{J.StaticString}) == "_ZN4Json5ValueixERKNS_12StaticStringE"
    # The legacy name `Json_Value_operator` binds the same functions.
    @test reached(J.Json_Value_operator, P, String) == reached(J.Json_Value_operatorindex, P, String)

    # Finding 1, fixed in the engine: an operator[] that has a const twin
    # reaches the one that is not const, as C++ does for the non-const object
    # a Julia caller holds.
    @test reached(J.Json_Value_operatorindex, P, String) == nonconst(CONST_STR)
    @test reached(J.Json_Value_operatorindex, P, Cint) == nonconst(CONST_INT)

    # Every one of them is callable.
    root = new_value()
    @test parse_doc("""{"a": 1, "list": [7, 8]}""", root) == true
    key = "a"
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(root, key)) == 1
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(root, SubString("ab", 1, 1))) == 1
    @test J.Json_Value_asInt(GC.@preserve key J.Json_Value_operatorindex(root, Base.unsafe_convert(Cstring, key))) == 1
    @test J.Json_Value_asInt(GC.@preserve key J.Json_Value_operatorindex(root, pointer(key))) == 1
    list = J.Json_Value_operatorindex(root, "list")
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(list, Cint(0))) == 7
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(list, Cuint(1))) == 8
    # A Julia Int fits neither the `int` nor the `unsigned` method (an
    # overload set that differs in integer width takes the exact type), so it
    # falls to the `const char*` method's `::Any` key and is refused there,
    # before any C++ runs.
    @test_throws MethodError J.Json_Value_operatorindex(list, 1)
    # The string_view overload takes its own struct (a view yields to the
    # `const char*` and std::string overloads); built over Julia's bytes.
    sv = J.basic_string_view_char_std_char_traits_char(Csize_t(1), pointer(key))
    @test GC.@preserve key J.Json_Value_asInt(J.Json_Value_operatorindex(root, sv)) == 1
    free_value(root)
end

@testset "Build a value from Julia" begin
    @test J.Json_Value_asInt(new_value(Int32(5))) == 5
    @test J.Json_Value_asInt64(new_value(Int64(2)^40)) == Int64(2)^40
    @test J.Json_Value_asUInt(new_value(Cuint(7))) == 7
    @test J.Json_Value_asDouble(new_value(0.25)) == 0.25
    @test J.Json_Value_asBool(new_value(true)) == true
    t = text_value("héllo ✓")
    @test J.Json_Value_asString_abi_cxx11(t) == "héllo ✓"
    # Finding 2: `Value(p, ::String)` is ambiguous between Value(const char*)
    # and Value(const String&). A @test_broken that passes means it resolves.
    @test_broken (try which(J.Json_Value_Value, Tuple{Ptr{J.Value}, String}); true catch; false end)
    let p = alloc(J.Value)
        @test_throws MethodError J.Json_Value_Value(p, "text")
        Libc.free(p)
    end
    # Value(const char* begin, const char* end) keeps embedded NULs.
    s = "a\0b"
    nb = GC.@preserve s new_value(pointer(s), pointer(s) + ncodeunits(s))
    @test J.Json_Value_asString_abi_cxx11(nb) == "a\0b"
    free_value(nb)

    # An array: append copies the value in.
    arr = new_value(J.arrayValue)
    for x in (Int32(1), Int32(2), Int32(3))
        v = new_value(x)
        J.Json_Value_append(arr, v)
        free_value(v)
    end
    J.Json_Value_append(arr, t)
    @test J.Json_Value_size(arr) == 4
    @test J.Json_Value_asString_abi_cxx11(J.Json_Value_operatorindex(arr, Cuint(3))) == "héllo ✓"

    # An object. A member that exists is assigned through operator[]: the
    # reference C++ returns is the member itself.
    obj = new_value()
    @test parse_doc("""{"count": 0}""", obj) == true
    one = new_value(Int32(1))
    J.Json_Value_operatorassign(J.Json_Value_operatorindex(obj, "count"), one)
    @test J.Json_Value_asInt(J.Json_Value_operatorindex(obj, "count")) == 1
    # A new member: Value::demand(begin, end) inserts it (and returns it).
    k = "title"
    slot = GC.@preserve k J.Json_Value_demand(obj, pointer(k), pointer(k) + ncodeunits(k))
    J.Json_Value_operatorassign(slot, t)
    k2 = "items"
    slot2 = GC.@preserve k2 J.Json_Value_demand(obj, pointer(k2), pointer(k2) + ncodeunits(k2))
    J.Json_Value_operatorassign(slot2, arr)
    @test J.Json_Value_getMemberNames_abi_cxx11(obj) == ["count", "items", "title"]
    @test J.Json_Value_size(J.Json_Value_operatorindex(obj, "items")) == 4
    # Finding 1, fixed in the engine: obj["new"] inserts a null member, as it
    # does in C++ on a non-const Value, and what comes back is that member,
    # never the library's shared null value.
    before = J.Json_Value_size(obj)
    looked = J.Json_Value_operatorindex(obj, "new")
    @test looked != J.Json_Value_nullSingleton()
    @test J.Json_Value_size(obj) == before + 1
    # removeMember with a Julia String.
    J.Json_Value_removeMember(obj, "count")
    @test J.Json_Value_getMemberNames_abi_cxx11(obj) == ["items", "new", "title"]
    free_value(one); free_value(arr); free_value(t); free_value(obj)
end

@testset "Write it out" begin
    root = new_value()
    @test parse_doc("""{"b": [1, 2], "name": "Zoë ✓"}""", root) == true
    # toStyledString: tab-indented, non-ASCII escaped (jsoncpp's default).
    @test J.Json_Value_toStyledString_abi_cxx11(root) ==
          "{\n\t\"b\" : \n\t[\n\t\t1,\n\t\t2\n\t],\n\t\"name\" : \"Zo\\u00eb \\u2713\"\n}\n"
    @test compiled_styled(root) == J.Json_Value_toStyledString_abi_cxx11(root)
    # Json::writeString with a StreamWriterBuilder and its settings.
    wb = alloc(J.StreamWriterBuilder)
    J.Json_StreamWriterBuilder_StreamWriterBuilder(wb)
    yes = new_value(true); none = text_value("")
    J.Json_Value_operatorassign(J.Json_StreamWriterBuilder_operatorindex(wb, "emitUTF8"), yes)
    J.Json_Value_operatorassign(J.Json_StreamWriterBuilder_operatorindex(wb, "indentation"), none)
    # Finding 3: writeString's `const StreamWriter::Factory&` takes only a
    # Ptr{Factory}, so the builder's pointer is converted by hand.
    @test_broken hasmethod(J.Json_writeString_abi_cxx11, Tuple{Ptr{J.StreamWriterBuilder}, Ptr{J.Value}})
    @test J.Json_writeString_abi_cxx11(Ptr{J.Factory}(wb), root) == """{"b":[1,2],"name":"Zoë ✓"}"""
    free_value(yes); free_value(none)
    J.Json_StreamWriterBuilder_destroy_StreamWriterBuilder(wb); Libc.free(wb)
    free_value(root)
end

@testset "C++ exceptions are Julia errors" begin
    root = new_value()
    @test parse_doc("""{"s": "text", "n": 3, "a": [1]}""", root) == true
    s = J.Json_Value_operatorindex(root, "s")
    n = J.Json_Value_operatorindex(root, "n")
    err = try
        J.Json_Value_asInt(s); nothing
    catch e
        e
    end
    @test err isa CxxException
    @test occursin("Value is not convertible to Int.", sprint(showerror, err))
    @test J.Json_Value_asInt(n) == 3
    # getMemberNames() on an array: jsoncpp's JSON_ASSERT, a LogicError.
    @test_throws CxxException J.Json_Value_getMemberNames_abi_cxx11(J.Json_Value_operatorindex(root, "a"))
    # From compiled code, many times over: the process and the next call are fine.
    @test all(_ -> compiled_asint_error(s) isa CxxException, 1:200)
    @test J.Json_Value_asInt(n) == 3
    @test J.Json_Value_asString_abi_cxx11(s) == "text"
    # The wrapper's own refusals are Julia errors too, raised before any C++:
    # ValueConstIterator::operator++(int) (Finding 4 of the audit).
    it = alloc(J.ValueConstIterator)
    @test_throws ErrorException J.Json_ValueConstIterator_operatorplusplus(it, 0)
    Libc.free(it)
    free_value(root)
end

@testset "Lifetime of values returned by value" begin
    long = "x"^256
    src = new_value()
    @test parse_doc("{\"k\": \"$long\"}", src) == true
    d = new_value()
    v = get_k(src, d)
    @test v isa RepliBuild.CxxObjects.Owned{J.Value}   # a Json::Value held by Julia
    @test J.Json_Value_asString_abi_cxx11(v) == long
    # A copy of a held value is a second object, ended on its own.
    c = copy(v)
    RepliBuild.release!(v)
    @test !RepliBuild.isalive(v)
    @test J.Json_Value_asString_abi_cxx11(c) == long
    if allocated() === nothing
        @info "no mallinfo2 here: the memory check is skipped"
    else
        # Warm up: compile the three loops and let the C++ runtime settle
        # (the first round leaves about 100 KB behind once, measured).
        for _ in 1:2
            held_then_released(src, d, 2000, 0); dropped_for_collector(src, d, 2000); churn(src, d, 2000)
        end
        a0 = allocated()
        # The instrument sees these values: holding 2000 keeps at least
        # their strings allocated...
        grown, all_released = held_then_released(src, d, 2000, a0)
        @test grown >= 2000 * 256
        @test all_released
        # ...releasing them gives it back...
        @test allocated() - a0 < 32 * 1024
        # ...and so does dropping them for the collector to end.
        dropped_for_collector(src, d, 2000)
        @test allocated() - a0 < 32 * 1024
        # Thousands made and dropped, with collections between: flat. One
        # round's values, if leaked, would be over 512 KB.
        deltas = Int[]
        for _ in 1:5
            @test churn(src, d, 2000) == 2000 * 256
            push!(deltas, allocated() - a0)
        end
        @info "mallinfo2 after each round of 2000 values (bytes above the baseline)" grown deltas
        @test maximum(deltas) < 32 * 1024
        @test deltas[end] - deltas[1] < 16 * 1024
    end
    free_value(d); free_value(src)
end

@testset "The library's shared null value is untouched" begin
    @test J.Json_Value_type(J.Json_Value_nullSingleton()) == J.nullValue
end

end
