#!/usr/bin/env julia
# yamlcpp Hub package — deep behaviour test
#
# Assumes the wrapper is already built (test.jl builds and wraps; this only
# verifies). Exercises yaml-cpp 0.9.0 the way a user would, through the
# generated module, aimed at the C++ shapes this library was chosen for:
#
#   * parse: Load(std::string), Load(const char*), LoadFile, LoadAll
#   * member function templates: Node::as<T>() for int, double, bool,
#     std::vector<int>; as<T>(fallback); operator[]<int>; push_back<T>;
#     operator=<T> (all from the recipe's [types] instantiate)
#   * the exception hierarchy: ParserException, BadConversion, BadFile,
#     BadSubscript, InvalidNode thrown through the wrapper
#   * the pimpl: Node returned by value is held by Julia; copy shares the
#     document (C++ copy semantics), Clone does not; memory stays flat
#   * iteration: begin/end, ++, *, != on YAML::iterator, and
#     detail::iterator_value, which derives from Node AND std::pair<Node, Node>
#   * the Emitter: placement-constructed, driven through its members
#     (SetLocalValue with EMITTER_MANIP, Write), c_str()
#   * streams: what a caller can and cannot do with std::istream / std::ostream
#
# Every expected value was checked against the same calls in C++ (a program
# built against the pinned headers; FINDINGS.md, "Notes").
#
# What the wrapper cannot do is marked @test_broken with the report it is
# filed in. A @test_broken that starts passing means the engine fixed it:
# change it to @test.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/yamlcpp/test_deep.jl

using Test

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Yamlcpp.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    using RepliBuild
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end

include(WRAPPER)
import RepliBuild

const Y = Yamlcpp
const CxxException = RepliBuild.JITManager.CxxException
const Owned = RepliBuild.CxxObjects.Owned

# ── Helpers ──────────────────────────────────────────────────────────────────
# `const int&` parameters take a Ref (docs/src/calling.md, "What a pointer
# argument accepts"); a bare Int is a MethodError.
idx(n, i) = Y.YAML_Node_operatorindex_int(n, Ref(Cint(i)))
dump(n) = Y.YAML_Dump_abi_cxx11(n)
errtext(f) = try f(); nothing catch e; e end
# The std::string instantiations (recipe), under the names the wrap gives them.
const SS = "std_cxx11_basic_string_char_std_char_traits_char_std_allocator_char"
yfn(s) = getfield(Y, Symbol(s))
skey(n, k) = yfn("YAML_Node_operatorindex_" * SS)(n, k)          # node["key"]
SAS(n) = yfn("YAML_Node_as_" * SS)(n)                             # as<std::string>()
SAS2(n, d) = yfn("YAML_Node_as_" * SS * "_" * SS)(n, d)           # as<std::string>(fallback)
# The address of an object the wrapper holds (Owned has no `.handle`).
addr(o::Owned{T}) where {T} = Base.unsafe_convert(Ptr{T}, o)

# YAML::iterator's members, from the recipe's instantiate entries.
const IT = "YAML_detail_iterator_base_YAML_detail_iterator_value_"
itf(s) = getfield(Y, Symbol(IT * s))
it_ne(a, b) = itf("operator!assign_YAML_detail_iterator_value")(a, b)
it_eq(a, b) = itf("operatorassignassign_YAML_detail_iterator_value")(a, b)
it_inc(a) = itf("operatorplusplus")(a)
it_deref(a) = itf("operatormul")(a)

# Map iteration as C++ writes `for (auto kv : m) kv.first / kv.second`:
# *it is an iterator_value (Node at +0, std::pair<Node, Node> at +64).
function map_items(m)
    it = Y.YAML_Node_begin(m); en = Y.YAML_Node_end(m)
    out = Tuple{String,Int}[]
    while it_ne(it, en)
        v = it_deref(it)
        GC.@preserve v begin
            first = Ptr{Y.Node}(Y.iterator_value_as_pair_YAML_Node_YAML_Node(addr(v)))
            second = first + Y.struct_size(:Node)
            push!(out, (dump(first), Y.YAML_Node_as_int(second)))
        end
        it_inc(it)
    end
    return out
end
# Sequence iteration: `for (auto e : s) e.as<int>()`, *it read as its Node base.
function seq_sum(s)
    it = Y.YAML_Node_begin(s); en = Y.YAML_Node_end(s); t = 0
    while it_ne(it, en)
        v = it_deref(it)
        t += GC.@preserve v Y.YAML_Node_as_int(Ptr{Y.Node}(Y.iterator_value_as_Node(addr(v))))
        it_inc(it)
    end
    return t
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

const DOC50 = "[" * join(1:50, ", ") * "]"
churn(k) = (s = 0; for _ in 1:k; n = Y.YAML_Load(DOC50); s += Y.YAML_Node_as_int(idx(n, 49)); end; s)
hold(k) = [Y.YAML_Load(DOC50) for _ in 1:k]
copies(n, k) = (for _ in 1:k; c = copy(n); Y.YAML_Node_size(c); end; nothing)
compiled_parse_sum(s) = (n = Y.YAML_Load(s); sum(Y.YAML_Node_as_int(idx(n, i)) for i in 0:Int(Y.YAML_Node_size(n))-1))
compiled_bad(s) = try Y.YAML_Load(s); nothing catch e; e end

@testset "yamlcpp deep" begin

@testset "Parse" begin
    n = Y.YAML_Load("[1, 2.5, true, hello]")          # Load(const std::string&)
    @test n isa Owned{Y.Node}
    @test Y.YAML_Node_Type(n) == Y.YAML_NodeType_value_Sequence
    @test Y.YAML_Node_IsSequence(n) && !Y.YAML_Node_IsMap(n) && Y.YAML_Node_IsDefined(n)
    @test Y.YAML_Node_size(n) == 4
    @test dump(n) == "[1, 2.5, true, hello]"
    # Load(const char*): the Cstring overload.
    s = "{a: 1}"
    m = GC.@preserve s Y.YAML_Load(Base.unsafe_convert(Cstring, s))
    @test Y.YAML_Node_IsMap(m) && Y.YAML_Node_size(m) == 1
    # Non-ASCII text survives the round trip through std::string.
    @test dump(Y.YAML_Load("Zoë ✓ 日本")) == "Zoë ✓ 日本"
    # LoadFile(const std::string&)
    path = tempname() * ".yaml"
    write(path, "- 10\n- 20\n")
    f = Y.YAML_LoadFile(path)
    @test Y.YAML_Node_as_int(idx(f, 1)) == 20
    rm(path)
    # A Node's Mark (pos, line, column; 0-based), a struct returned by value.
    mk = Y.YAML_Node_Mark(idx(Y.YAML_Load("[10, 20]"), 1))
    @test (mk.pos, mk.line, mk.column) == (5, 0, 5)
    @test compiled_parse_sum("[1, 2, 3, 4]") == 10
end

@testset "Member function templates ([types] instantiate)" begin
    n = Y.YAML_Load("[1, 2.5, true, hello]")
    @test Y.YAML_Node_as_int(idx(n, 0)) === Cint(1)            # as<int>()
    @test Y.YAML_Node_as_double(idx(n, 1)) === 2.5             # as<double>()
    @test Y.YAML_Node_as_bool(idx(n, 2)) === true              # as<bool>()
    @test Y.YAML_Node_as_std_vector_int_std_allocator_int(Y.YAML_Load("[4, 5, 6]")) == Int32[4, 5, 6]
    @test Y.YAML_Node_as_int_int(idx(n, 9), Ref(Cint(7))) == 7  # as<int>(fallback), missing index
    @test Y.YAML_Node_as_int_int(idx(n, 0), Ref(Cint(7))) == 1
    # push_back<T>(const T&) and push_back(const Node&)
    s = Y.YAML_Load("[]")
    Y.YAML_Node_push_back_int(s, Ref(Cint(1)))
    Y.YAML_Node_push_back_double(s, Ref(2.5))
    Y.YAML_Node_push_back(s, Y.YAML_Load("[x, y]"))
    @test dump(s) == "[1, 2.5, [x, y]]"
    # operator=<T>: assigning through an existing element changes the document.
    q = Y.YAML_Load("[1, 2, 3]")
    Y.YAML_Node_operatorassign_int(idx(q, 0), Ref(Cint(9)))
    Y.YAML_Node_operatorassign_double(idx(q, 2), Ref(0.5))
    @test dump(q) == "[9, 2, 0.5]"

    # The entries a C++ user writes most cannot be in the recipe: every
    # instantiation whose type names std::string is refused by the build
    # (packages/nlohmannjson/GENERATOR-instantiate-abi-tag.md).
    # 2026-12-13: fixed in RepliBuild.jl ebbfda6b; the recipe has the eight
    # entries again. C++ values: as<std::string>() "hello", m["b"].as<int>() 2,
    # as<std::string>("dflt") on a missing key "dflt", push_back("hi") [hi],
    # m["k"] = "v" {k: v}, remove("a") true and {b: 2}.
    @test SAS(idx(n, 3)) == "hello"                                            # as<std::string>()
    m2 = Y.YAML_Load("{a: 1, b: 2}")
    @test Y.YAML_Node_as_int(skey(m2, "b")) == 2                               # node["key"]
    @test SAS2(skey(Y.YAML_Load("{x: 1}"), "q"), "dflt") == "dflt"             # as<std::string>(fallback)
    @test yfn("YAML_Node_remove_" * SS)(m2, "a") === true && dump(m2) == "{b: 2}"
    s2 = Y.YAML_Load("[]"); yfn("YAML_Node_push_back_" * SS)(s2, "hi")
    @test dump(s2) == "[hi]"
    m3 = Y.YAML_Load("{}"); yfn("YAML_Node_operatorassign_" * SS)(skey(m3, "k"), "v")
    @test dump(m3) == "{k: v}"
    # as<std::map<std::string, int>>() is called and held (48 bytes); nothing
    # reads a held container (RepliBuild CLAUDE.md, Not Yet Built). C++: x=1, y=2.
    asmap = getfield(Y, only(filter(s -> startswith(String(s), "YAML_Node_as_std_map"), names(Y; all = true))))
    @test asmap(Y.YAML_Load("{x: 1, y: 2}")) isa Owned{NTuple{48,UInt8}}
    # Node::Scalar() / Tag(): inline, ABI-tagged, never defined
    # (GENERATOR-abi-tagged-inline-member.md). A scalar's text is reachable
    # only as Dump's YAML text.
    # 2026-12-13: fixed in RepliBuild.jl 27364e82. C++: Scalar() "hello", Tag() "?".
    @test isdefined(Y, :YAML_Node_Scalar_abi_cxx11)
    @test isdefined(Y, :YAML_Node_Tag_abi_cxx11)
    @test Y.YAML_Node_Scalar_abi_cxx11(idx(n, 3)) == "hello"
    @test Y.YAML_Node_Tag_abi_cxx11(idx(n, 3)) == "?"
    @test dump(idx(n, 3)) == "hello"
    # operator[](const Node&), operator=(const Node&), remove(const Node&):
    # non-template members beside templates of the same name; the forced unit
    # cannot name them (packages/eigen/GENERATOR-instantiate-overload-with-template.md;
    # repro/overload-beside-template/ here shows the forced-unit side).
    # 2026-12-13: fixed in RepliBuild.jl 94cb5a33. A Node key is found by
    # identity, not value, so in C++ `m[YAML::Load("b")]` is undefined and
    # `m.remove(YAML::Load("[b]")[0])` is false, {a: 1, b: 2}; `q[0] =
    # YAML::Load("[z]")` gives [[z], 2, 3].
    @test isdefined(Y, :YAML_Node_operatorindex)
    @test isdefined(Y, :YAML_Node_remove)
    m4 = Y.YAML_Load("{a: 1, b: 2}")
    @test !Y.YAML_Node_IsDefined(Y.YAML_Node_operatorindex(m4, Y.YAML_Load("b")))
    @test Y.YAML_Node_remove(m4, idx(Y.YAML_Load("[b]"), 0)) === false && dump(m4) == "{a: 1, b: 2}"
    q2 = Y.YAML_Load("[1, 2, 3]")
    Y.YAML_Node_operatorassign(idx(q2, 0), Y.YAML_Load("[z]"))
    @test dump(q2) == "[[z], 2, 3]"
end

@testset "operator[]: the non-const member inserts, as in C++" begin
    # C++: `YAML::Node m = YAML::Load("{}"); m[1] = 5;` gives {1: 5}. The
    # wrapper bound `const Node operator[]<int>(const int&) const`, which
    # returns an invalid node for a missing key
    # (GENERATOR-const-twin-member-template.md).
    # 2026-12-13: fixed in RepliBuild.jl 001eb94f; the non-const twin is bound.
    # C++: m[1] is not defined before the assignment, no exception, {1: 5}.
    m = Y.YAML_Load("{}")
    r = idx(m, 1)
    @test !Y.YAML_Node_IsDefined(r)
    e = errtext(() -> Y.YAML_Node_operatorassign_int(r, Ref(Cint(5))))
    @test e === nothing
    @test dump(m) == "{1: 5}"
    # A sequence grows in C++ by `s[s.size()] = v`: [1, 2], size 2.
    s = Y.YAML_Load("[1]")
    @test (errtext(() -> Y.YAML_Node_operatorassign_int(idx(s, 1), Ref(Cint(2)))); Y.YAML_Node_size(s) == 2)
    @test dump(s) == "[1, 2]"
end

@testset "Exceptions" begin
    # ParserException: what() is "yaml-cpp: error at line L, column C: msg",
    # L and C 1-based, exactly as C++ prints it.
    e = errtext(() -> Y.YAML_Load("a: [1, 2"))
    @test e isa CxxException
    @test e.message == "yaml-cpp: error at line 1, column 1: end of sequence flow not found"
    # BadConversion (as<int>() on "hello", at column 16 of the line)
    n = Y.YAML_Load("[1, 2.5, true, hello]")
    e = errtext(() -> Y.YAML_Node_as_int(idx(n, 3)))
    @test e isa CxxException && e.message == "yaml-cpp: error at line 1, column 16: bad conversion"
    # BadFile
    e = errtext(() -> Y.YAML_LoadFile("/nonexistent/x.yaml"))
    @test e isa CxxException && e.message == "bad file: /nonexistent/x.yaml"
    # BadSubscript: operator[] on a scalar
    e = errtext(() -> idx(Y.YAML_Load("abc"), 0))
    @test e isa CxxException && e.message == "yaml-cpp: error at line 1, column 1: operator[] call on a scalar (key: \"0\")"
    # as<int>() on a missing element. On a const Node C++ gives InvalidNode
    # ("invalid node; first invalid key: \"7\""); on a non-const one C++'s
    # operator[] makes the element and as<int>() is "bad conversion" (no
    # mark). Until 2026-12-13 the wrapper bound the const operator[] and gave
    # the first (GENERATOR-const-twin-member-template.md, fixed in 001eb94f);
    # it now gives what C++ gives on the Node a caller holds.
    e = errtext(() -> Y.YAML_Node_as_int(idx(Y.YAML_Load("{a: 1}"), 7)))
    @test e isa CxxException && e.message == "bad conversion"
    # 200 in a row, then a call that works; and from a compiled function.
    @test all(_ -> errtext(() -> Y.YAML_Load("[")) isa CxxException, 1:200)
    @test Y.YAML_Node_size(Y.YAML_Load("[1, 2]")) == 2
    @test compiled_bad("{") isa CxxException
    # Only the text crosses: not the class (ParserException vs BadConversion)
    # and not its `mark` member (packages/poco/GENERATOR-exception-object-dropped.md).
    @test fieldnames(CxxException) == (:message,)
    @test_broken hasfield(typeof(e), :mark)
end

@testset "Pimpl: copy, clone, lifetime" begin
    n = Y.YAML_Load("[1, 2, 3]")
    a = copy(n)                            # Node(const Node&): shares the document
    @test a isa Owned{Y.Node}
    @test Y.YAML_Node_is(n, a)
    Y.YAML_Node_push_back_int(a, Ref(Cint(4)))
    @test Y.YAML_Node_size(n) == 4         # as in C++
    c = Y.YAML_Clone(n)                    # a deep copy
    Y.YAML_Node_push_back_int(c, Ref(Cint(9)))
    @test Y.YAML_Node_size(n) == 4 && Y.YAML_Node_size(c) == 5
    @test !Y.YAML_Node_is(n, c)
    RepliBuild.release!(a)
    @test Y.YAML_Node_size(n) == 4         # n still holds the document
    @test_throws ArgumentError Y.YAML_Node_size(a)
    if Sys.islinux()
        churn(10)
        a0 = allocated()
        deltas = Int[]
        for _ in 1:5
            churn(2000)
            push!(deltas, allocated() - a0)
        end
        # 10,000 documents of 50 elements parsed and dropped: under 512 KB
        # from start to end, and no growth between rounds 2 and 5.
        @test maximum(deltas) < 512 * 1024
        @test abs(deltas[end] - deltas[2]) < 64 * 1024
        h = hold(2000)
        grown = allocated() - a0
        foreach(RepliBuild.release!, h)
        @test grown > 10_000_000                      # 2,000 documents held
        @test allocated() - a0 < 1024 * 1024          # and given back
        copies(n, 10); b0 = allocated()
        for _ in 1:3; copies(n, 2000); end
        @test abs(allocated() - b0) < 64 * 1024
    end
end

@testset "LoadAll: std::vector<Node>" begin
    v = Y.YAML_LoadAll("---\na: 1\n---\nb: 2\n---\n- x\n")
    # Held as 24 bytes; C++ has 3 documents in it. Its elements are not plain
    # data, so the vector is neither a Julia Vector nor readable (wrap:
    # "takes no Julia vector and is not read into one: its elements
    # (`YAML::Node`) are not plain data"; RepliBuild CLAUDE.md, Not Yet Built,
    # "C++ ownership, what is left": nothing reads a held container).
    @test v isa Owned{NTuple{24,UInt8}}
    @test_broken v isa AbstractVector && length(v) == 3
end

@testset "Iteration and iterator_value (multiple inheritance)" begin
    @test Y.struct_size(:Node) == 64
    @test Y.struct_size(:iterator_value) == 192            # sizeof in C++
    m = Y.YAML_Load("{a: 1, b: 2, c: 3}")
    @test map_items(m) == [("a", 1), ("b", 2), ("c", 3)]
    @test seq_sum(Y.YAML_Load("[1, 2, 3, 4]")) == 10
    e = Y.YAML_Load("[]")
    @test it_eq(Y.YAML_Node_begin(e), Y.YAML_Node_end(e))
    v = it_deref(Y.YAML_Node_begin(Y.YAML_Load("{k: 5}")))
    @test v isa Owned{Y.iterator_value}
    # The pair base is at +64, as C++ lays it out.
    @test GC.@preserve v (Y.iterator_value_as_pair_YAML_Node_YAML_Node(addr(v)) - Ptr{Cvoid}(addr(v))) == 64
    # The upcast helpers take a Ptr; the Owned object *it returns is refused
    # (GENERATOR-upcast-owned-object.md).
    # 2026-12-13: fixed in RepliBuild.jl 9e1388c5. C++: kv.first "k", kv.second 5.
    @test !(errtext(() -> Y.iterator_value_as_pair_YAML_Node_YAML_Node(v)) isa Exception)
    GC.@preserve v begin
        pr = Ptr{Y.Node}(Y.iterator_value_as_pair_YAML_Node_YAML_Node(v))
        @test dump(pr) == "k" && Y.YAML_Node_as_int(pr + Y.struct_size(:Node)) == 5
    end
end

@testset "Emitter" begin
    em = Ptr{Y.Emitter}(Libc.malloc(Y.struct_size(:Emitter)))
    Y.YAML_Emitter_Emitter(em)                             # Emitter()
    # The fluent members return Emitter&, a Ptr{Emitter}, so they chain.
    p = Y.YAML_Emitter_SetLocalValue(em, Y.BeginMap)
    @test p == em
    Y.YAML_Emitter_SetLocalValue(em, Y.Key); Y.YAML_Emitter_Write(em, "name")
    Y.YAML_Emitter_SetLocalValue(em, Y.Value); Y.YAML_Emitter_Write(em, "yaml")
    Y.YAML_Emitter_SetLocalValue(em, Y.Key); Y.YAML_Emitter_Write(em, "ok")
    Y.YAML_Emitter_SetLocalValue(em, Y.Value); Y.YAML_Emitter_Write(em, true)
    Y.YAML_Emitter_SetLocalValue(em, Y.EndMap)
    @test Y.YAML_Emitter_c_str(em) == "name: yaml\nok: true"
    @test Y.YAML_Emitter_good(em)
    # `Flow` is three enums' enumerator; EMITTER_MANIP's is `EMITTER_MANIP_Flow`.
    @test Int.((Y.BeginMap, Y.Key, Y.Value, Y.EndMap, Y.BeginSeq, Y.EMITTER_MANIP_Flow)) == (30, 32, 33, 31, 26, 28)
    # operator<<(Emitter&, const Node&) is compiled in the library (emit.cpp).
    Y.YAML_operatorlessless(em, Y.YAML_Load("[1, 2]"))
    @test Y.YAML_Emitter_c_str(em) == "name: yaml\nok: true\n---\n[1, 2]"
    # A misuse is reported by the Emitter, not thrown.
    Y.YAML_Emitter_SetLocalValue(em, Y.EndSeq)
    @test !Y.YAML_Emitter_good(em)
    @test Y.YAML_Emitter_GetLastError_abi_cxx11(em) == "unexpected end sequence token"
    Y.YAML_Emitter_destroy_Emitter(em); Libc.free(em)
    # The free inline `Emitter& operator<<(Emitter&, T)` overloads (int,
    # const char*, std::string, EMITTER_MANIP, ...) are not in the wrapper:
    # nothing in the library emits them, the forced unit does not reach free
    # inline functions (RepliBuild CLAUDE.md, Not Yet Built), and
    # [types] instantiate refuses them, because stlemitter.h's operator<<
    # templates share their name
    # (packages/eigen/GENERATOR-instantiate-overload-with-template.md).
    # 2026-12-13: fixed in RepliBuild.jl 94cb5a33; the recipe instantiates six
    # of them again (int, double, bool, const char*, const std::string&,
    # EMITTER_MANIP). The old check here, `hasmethod(..., Tuple{Ptr{Emitter},
    # Cint})`, was a test bug: the (Emitter&, const Node&) method spells its
    # Node `::Any` at f08cb03e, so it matched without any int overload.
    # C++: `e << Flow << BeginSeq << 1 << "two" << 2.5 << true << EndSeq` is
    # "[1, two, 2.5, true]"; `e << 42` alone is "42".
    e2 = Ptr{Y.Emitter}(Libc.malloc(Y.struct_size(:Emitter)))
    Y.YAML_Emitter_Emitter(e2)
    @test Y.YAML_operatorlessless(e2, Y.EMITTER_MANIP_Flow) == e2           # Emitter& back
    Y.YAML_operatorlessless(e2, Y.BeginSeq)
    Y.YAML_operatorlessless(e2, Cint(1))
    two = "two"
    GC.@preserve two Y.YAML_operatorlessless(e2, Base.unsafe_convert(Cstring, two))
    Y.YAML_operatorlessless(e2, 2.5)
    Y.YAML_operatorlessless(e2, true)
    Y.YAML_operatorlessless(e2, Y.EndSeq)
    @test Y.YAML_Emitter_c_str(e2) == "[1, two, 2.5, true]"
    Y.YAML_Emitter_destroy_Emitter(e2); Libc.free(e2)
    e3 = Ptr{Y.Emitter}(Libc.malloc(Y.struct_size(:Emitter)))
    Y.YAML_Emitter_Emitter(e3)
    Y.YAML_operatorlessless(e3, Cint(42))
    @test Y.YAML_Emitter_c_str(e3) == "42"
    # `e << "two"` with a Julia String: operator<<(Emitter&, const char*) and
    # operator<<(Emitter&, const std::string&) both take an AbstractString, so
    # the call is a MethodError (ambiguous). Already reported:
    # packages/jsoncpp/GENERATOR-wrapper-audit-4.6.1.md, Finding 2.
    @test_broken !(errtext(() -> Y.YAML_operatorlessless(e3, "two")) isa MethodError)
    Y.YAML_Emitter_destroy_Emitter(e3); Libc.free(e3)
end

@testset "Streams" begin
    # Load(std::istream&), LoadAll(std::istream&), Emitter(std::ostream&) and
    # operator<<(std::ostream&, const Node&) are bound, typed on empty
    # placeholder structs, and nothing in the wrapper makes a stream: no
    # library function returns one and no constructor of
    # std::istringstream / std::ostringstream is wrapped (RepliBuild
    # CLAUDE.md, Confirmed defects 2026-11-23: "Nothing makes a std::variant
    # or a stream").
    @test hasmethod(Y.YAML_Load, Tuple{Ref{Y.basic_istream_char_std_char_traits_char}})
    @test hasmethod(Y.YAML_Emitter_Emitter, Tuple{Ptr{Y.Emitter}, Ref{Y.basic_ostream_char_std_char_traits_char}})
    @test sizeof(Y.basic_istream_char_std_char_traits_char) == 0
    @test_broken any(n -> occursin(r"istringstream|basic_istringstream", String(n)), names(Y; all = true))
end

end
