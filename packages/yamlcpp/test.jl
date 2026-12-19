#!/usr/bin/env julia
# yamlcpp Hub package — integration test
#
# Tests the RepliBuild pipeline for yaml-cpp 0.9.0:
#   build → wrap (thunks compiled ahead of time) → load → one parse
# and asserts what the build is made of: upstream's 32 library sources, the
# recipe's [types] instantiate rows, the ownership facts the compiler gave for
# YAML::Node, and the thunks library.
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only yamlcpp --out <dir>
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/yamlcpp/test.jl
#
# For "does the wrapper work?" reach for test_deep.jl instead. What does not
# wrap is in FINDINGS.md and the GENERATOR-*.md reports beside this file.

using Test
using RepliBuild
using JSON

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "yamlcpp Hub Package" begin

local lib
@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libyamlcpp.so") || endswith(lib, "libyamlcpp.dll")
    @test filesize(lib) > 1_000_000
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    @test basename(wrapper) == "Yamlcpp.jl"
    # `aot_thunks = true`: wrap compiles the thunks into a library of their own.
    @test isfile(joinpath(JULIA_DIR, "libyamlcpp_thunks.so")) ||
          isfile(joinpath(JULIA_DIR, "libyamlcpp_thunks.dll"))
    @test isfile(joinpath(JULIA_DIR, "thunk_manifest.json"))
end

META = JSON.parsefile(joinpath(JULIA_DIR, "compilation_metadata.json"))

@testset "What was compiled" begin
    @test META["language"] == "c++"
    # Upstream's library sources: src/*.cpp and src/contrib/*.cpp, 32 files;
    # everything else is a unit the build generated under .replibuild_cache/.
    own = [s for s in META["source_files"] if !occursin(".replibuild_cache/replibuild_", s)]
    @test length(own) == 32
    @test all(s -> occursin(r"/src/(contrib/)?[a-z_]+\.cpp$", s), own)
    @test count(s -> occursin("/src/contrib/", s), own) == 2
    @test !any(s -> occursin("/util/", s) || occursin("/test/", s), META["source_files"])
    @test any(s -> endswith(s, "replibuild_instantiate.cpp"), META["source_files"])
    # Nothing from util/ or googletest reached the API.
    @test !any(f -> occursin(r"^main$|testing::", String(f["name"])), META["functions"])
    @test "-Dyaml_cpp_EXPORTS" in META["compile_flags"]
    @test "-std=c++17" in META["compile_flags"]
    @test META["function_count"] >= 700
end

@testset "Ownership facts from the compiler" begin
    own = META["ownership"]
    # YAML::Node has to be ended (std::string + shared_ptr<memory_holder>):
    # a Node returned by value is held by Julia and ended by it. Without the
    # recipe's shim_headers line the ownership unit failed to link
    # (GENERATOR-inline-defs-in-other-header.md) and this was not so.
    @test get(own["types"]["Node"], "ends", false) == true
end

@testset "Load and call" begin
    include(joinpath(JULIA_DIR, "Yamlcpp.jl"))
    Y = Yamlcpp
    @test Y.THUNKS_LIBRARY_PATH != "" && isfile(Y.THUNKS_LIBRARY_PATH)
    # One parse, from a Julia String, and a member function template.
    n = Y.YAML_Load("[1, 2.5, true]")
    @test n isa RepliBuild.CxxObjects.Owned{Y.Node}
    @test Y.YAML_Node_Type(n) == Y.YAML_NodeType_value_Sequence
    @test Y.YAML_Node_size(n) == 3
    @test Y.YAML_Node_as_int(Y.YAML_Node_operatorindex_int(n, Ref(Cint(0)))) == 1   # Node::as<int>()
    @test Y.YAML_Dump_abi_cxx11(n) == "[1, 2.5, true]"
    # A parse error is a Julia error carrying yaml-cpp's what().
    @test_throws RepliBuild.JITManager.CxxException Y.YAML_Load("a: [1, 2")
end

end
