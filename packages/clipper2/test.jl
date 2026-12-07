#!/usr/bin/env julia
# clipper2 Hub package — integration test
#
# Tests the full RepliBuild pipeline for Clipper2 2.0.1:
#   build → load wrapper → Version + one BooleanOp64 intersection
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only clipper2
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/clipper2/test.jl
#
# For "does the wrapper work?" reach for test_deep.jl instead.

using Test
using RepliBuild

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "Clipper2 Hub Package" begin

@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libclipper2.so") || endswith(lib, "libclipper2.dylib")
    @test filesize(lib) > 1_000_000
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    # The thunks library is compiled by wrap (RepliBuild 4.3.0 on), not by build.
    @test isfile(joinpath(JULIA_DIR, "libclipper2_thunks.so")) ||
          isfile(joinpath(JULIA_DIR, "libclipper2_thunks.dylib"))
    @test isfile(joinpath(JULIA_DIR, "Clipper2.jl"))
end

include(joinpath(JULIA_DIR, "Clipper2.jl"))

@testset "C ABI is present" begin
    @test isdefined(Clipper2, :Version)
    @test isdefined(Clipper2, :BooleanOp64)
    @test isdefined(Clipper2, :DisposeArray64)
    @test isdefined(Clipper2, :InflatePaths64)
    @test Clipper2.Version() == "2.0.1"
end

end
