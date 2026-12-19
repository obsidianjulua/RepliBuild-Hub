#!/usr/bin/env julia
# jsoncpp Hub package — integration test
#
# Tests the RepliBuild pipeline for JsonCpp 1.9.8:
#   build → wrap (thunks compiled ahead of time) → load → one parse
# and asserts what the build is made of: the three library sources, the
# ownership facts the compiler gave for Json::Value and std::vector<std::string>,
# and the thunks library.
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only jsoncpp
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/jsoncpp/test.jl
#
# For "does the wrapper work?" reach for test_deep.jl instead.

using Test
using RepliBuild
using JSON

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "jsoncpp Hub Package" begin

local lib
@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libjsoncpp.so") || endswith(lib, "libjsoncpp.dll")
    @test filesize(lib) > 1_000_000
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    @test basename(wrapper) == "Jsoncpp.jl"
    # `aot_thunks = true`: wrap compiles the thunks into a library of their own.
    @test isfile(joinpath(JULIA_DIR, "libjsoncpp_thunks.so")) ||
          isfile(joinpath(JULIA_DIR, "libjsoncpp_thunks.dll"))
    @test isfile(joinpath(JULIA_DIR, "thunk_manifest.json"))
end

META = JSON.parsefile(joinpath(JULIA_DIR, "compilation_metadata.json"))

@testset "What was compiled" begin
    @test META["language"] == "c++"
    # Exactly upstream's three library sources; everything else the build
    # compiled is a unit it generated itself under .replibuild_cache/.
    own = sort([basename(s) for s in META["source_files"] if occursin("/src/lib_json/", s)])
    @test own == ["json_reader.cpp", "json_value.cpp", "json_writer.cpp"]
    @test all(s -> occursin("/src/lib_json/", s) || occursin(".replibuild_cache/replibuild_", s),
              META["source_files"])
    # Nothing from the test runner, the unit tests or the fuzzer reached the API.
    @test !any(f -> occursin(r"main|LLVMFuzzerTestOneInput|JsonTest", String(f["name"])), META["functions"])
    # The upstream defines are in the flags the build used.
    @test "-DJSON_DLL_BUILD" in META["compile_flags"]
    @test "-DNDEBUG" in META["compile_flags"]
end

@testset "Signatures come from DWARF" begin
    byname(n) = [f for f in META["functions"] if f["mangled"] == n]
    # Json::Reader::parse(const std::string&, Value&, bool)
    p = byname("_ZN4Json6Reader5parseERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEERNS_5ValueEb")
    @test length(p) == 1
    @test get(p[1], "parameters_source", "dwarf") != "inferred"
    @test [q["name"] for q in p[1]["parameters"] if q["name"] != "this"] == ["document", "root", "collectComments"]
    # Json::Value::asString() const
    s = byname("_ZNK4Json5Value8asStringB5cxx11Ev")
    @test length(s) == 1
    @test get(s[1], "return_type_source", "dwarf") != "inferred"
    @test META["function_count"] >= 400
    # Only functions with no parameters at all are described without DWARF
    # parameters (Json::version(), Features::all(), Value::nullSingleton(), ...).
    @test all(f -> isempty(f["parameters"]), filter(f -> get(f, "parameters_source", "") == "inferred", META["functions"]))
end

@testset "Ownership facts from the compiler" begin
    own = META["ownership"]
    # Json::Value has to be ended: a value returned by value is held by Julia.
    @test get(own["types"]["Value"], "ends", false) == true
    # Value::Members = std::vector<std::string>: an array of text the
    # build's functions copy into a Julia Vector{String}.
    @test any(k -> startswith(k, "vector<std::__cxx11::basic_string<char"), keys(own["arrays"]))
end

@testset "Load and call" begin
    include(joinpath(JULIA_DIR, "Jsoncpp.jl"))
    J = Jsoncpp
    @test J.THUNKS_LIBRARY_PATH != "" && isfile(J.THUNKS_LIBRARY_PATH)
    # The library is the pinned release.
    @test J.Json_version() == "1.9.8"
    # One parse through Json::Reader, from a Julia String.
    rd = Ptr{J.Reader}(Libc.malloc(J.struct_size(:Reader)))
    root = Ptr{J.Value}(Libc.malloc(J.struct_size(:Value)))
    J.Json_Reader_Reader(rd)
    J.Json_Value_Value(root)
    @test J.Json_Reader_parse(rd, """{"a": [1, 2, 3]}""", root) == true
    @test J.Json_Value_getMemberNames_abi_cxx11(root) == ["a"]
    @test J.Json_Value_size(J.Json_Value_operatorindex(root, "a")) == 3
    J.Json_Value_destroy_Value(root); Libc.free(root)
    # Json::Reader's destructor is implicit and inline, so the library has no
    # symbol for it and the wrapper no `Json_Reader_destroy_Reader`: the
    # Reader is left as it is (see GENERATOR-wrapper-audit-4.6.1.md).
    @test !isdefined(J, :Json_Reader_destroy_Reader)
end

end
