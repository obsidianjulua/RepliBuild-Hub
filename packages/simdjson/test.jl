#!/usr/bin/env julia
# simdjson Hub package — integration test
#
# Tests the RepliBuild pipeline for simdjson 5.4.1:
#   build → wrap (thunks compiled ahead of time) → load → one parse
# and asserts what the build is made of: the amalgamation and nothing else of
# upstream's tree, the units RepliBuild generated for the recipe's [types]
# entries, signatures from DWARF, and the thunks library.
#
# simdjson is in the Hub to push the pipeline, not because it wraps cleanly:
# what does not work is recorded in FINDINGS.md and test_deep.jl (as
# @test_broken, each with a pointer to its report). This file checks only
# that the package builds, wraps, loads and answers one call.
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only simdjson --out <dir>
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/simdjson/test.jl

using Test
using RepliBuild
using JSON

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "simdjson Hub Package" begin

local lib
@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libsimdjson.so") || endswith(lib, "libsimdjson.dll")
    @test filesize(lib) > 2_000_000
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    @test basename(wrapper) == "Simdjson.jl"
    # `aot_thunks = true`: wrap compiles the thunks into a library of their own.
    @test isfile(joinpath(JULIA_DIR, "libsimdjson_thunks.so")) ||
          isfile(joinpath(JULIA_DIR, "libsimdjson_thunks.dll"))
    @test isfile(joinpath(JULIA_DIR, "thunk_manifest.json"))
end

META = JSON.parsefile(joinpath(JULIA_DIR, "compilation_metadata.json"))

@testset "What was compiled" begin
    @test META["language"] == "c++"
    # Exactly one upstream source, the amalgamation; everything else the build
    # compiled is a unit it generated itself under .replibuild_cache/.
    own = [s for s in META["source_files"] if !occursin(".replibuild_cache/replibuild_", s)]
    @test length(own) == 1
    @test endswith(only(own), "singleheader/simdjson.cpp")
    gen = sort([basename(s) for s in META["source_files"] if occursin(".replibuild_cache/replibuild_", s)])
    # [types] records and instantiate each have their unit; the forced unit
    # defines the inline members the records made visible.
    @test "replibuild_records.cpp" in gen
    @test "replibuild_instantiate.cpp" in gen
    @test "replibuild_ctors.cpp" in gen
    # No benchmark, fuzzer, tool or demo reached the API.
    @test !any(f -> occursin(r"^main$|LLVMFuzzerTestOneInput", String(f["name"])), META["functions"])
    @test "-DSIMDJSON_THREADS_ENABLED=1" in META["compile_flags"]
    @test "-DNDEBUG" in META["compile_flags"]
    @test "-fstandalone-debug" in META["compile_flags"]
end

@testset "Signatures come from DWARF" begin
    byname(n) = [f for f in META["functions"] if f["mangled"] == n]
    # simdjson::error_message(error_code), the one [types] instantiate entry.
    e = byname("_ZN8simdjson13error_messageENS_10error_codeE")
    @test length(e) == 1
    @test [q["name"] for q in e[1]["parameters"]] == ["error"]
    # dom::element::get_double() const, defined by the forced unit.
    g = byname("_ZNK8simdjson3dom7element10get_doubleEv")
    @test length(g) == 1
    @test get(g[1], "return_type_source", "dwarf") != "inferred"
    @test META["function_count"] >= 1000
    # The forced unit defined hundreds of the header's inline members.
    @test length(META["inline_methods"]["forced"]) >= 500
end

@testset "Load and call" begin
    include(joinpath(JULIA_DIR, "Simdjson.jl"))
    S = Simdjson
    @test S.THUNKS_LIBRARY_PATH != "" && isfile(S.THUNKS_LIBRARY_PATH)
    # The amalgamation's compile-time kernel: no -march, so `fallback`.
    @test S.simdjson_implementation_name_abi_cxx11(S.simdjson_builtin_implementation()) == "fallback"
    @test S.simdjson_error_message(S.NO_SUCH_FIELD) ==
          "NO_SUCH_FIELD: The JSON field referenced does not exist in this object."
    # One parse from a Julia String. dom::parser::parse is not bound (see
    # FINDINGS.md), so the document comes through parse_many's stream.
    p = S.Managedsimdjson_dom_parser()
    json = S.Managedpadded_string("""{"a": [1, 2, 3], "b": 2.5}""")
    st = S.simdjson_dom_parser_parse_many(p, json)
    @test st.second == S.SUCCESS
    it = Ref(S.simdjson_dom_document_stream_begin(
        Ptr{S.simdjson_dom_document_stream}(RepliBuild.CxxObjects.address(st))))
    GC.@preserve st it begin
        r = S.simdjson_dom_document_stream_iterator_operatormul(
            Base.unsafe_convert(Ptr{S.simdjson_dom_document_stream_iterator}, it))
        @test r.second == S.SUCCESS
        root = Ref(r.first)
        b = GC.@preserve root S.simdjson_dom_element_at_pointer(Base.unsafe_convert(Ptr{S.element}, root), "/b")
        br = Ref(b.first)
        @test (GC.@preserve br S.simdjson_dom_element_get_double(Base.unsafe_convert(Ptr{S.element}, br))).first == 2.5
    end
end

end
