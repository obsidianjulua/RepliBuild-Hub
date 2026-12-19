#!/usr/bin/env julia
# imath Hub package — integration test
#
# Tests the RepliBuild pipeline for Imath 3.2.3:
#   build → wrap → load → a few calls
# and asserts what the build is made of: the five library sources, the
# harvested ImathConfig.h, the [types] instantiate entries the recipe names,
# and the static-inline half conversions declared under [wrap.macros].
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only imath --out <dir>
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/imath/test.jl
#
# For the target mechanisms (half, class templates, operators, exceptions,
# T[4][4] members, long double, algorithms) see test_deep.jl.

using Test
using RepliBuild
using JSON

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "imath Hub Package" begin

local lib
@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libimath.so") || endswith(lib, "libimath.dll")
    @test filesize(lib) > 500_000            # the 64K-entry half->float table alone is 256 KB
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    @test basename(wrapper) == "Imath.jl"
end

META = JSON.parsefile(joinpath(JULIA_DIR, "compilation_metadata.json"))

@testset "What was compiled" begin
    @test META["language"] == "c++"
    own = sort([basename(s) for s in META["source_files"] if occursin("/src/Imath/", s)])
    @test own == ["ImathColorAlgo.cpp", "ImathFun.cpp", "ImathMatrixAlgo.cpp", "ImathRandom.cpp", "half.cpp"]
    # Everything else the build compiled is a unit it generated itself.
    @test all(s -> occursin("/src/Imath/", s) || occursin(".replibuild_cache/replibuild_", s),
              META["source_files"])
    # toFloat.cpp (the table generator, a main()) and the tests stayed out.
    @test !any(f -> String(f["name"]) == "main", META["functions"])
    @test "-DIMATH_EXPORTS" in META["compile_flags"]
    @test "-DNDEBUG" in META["compile_flags"]
    # The harvested config is the one compiled against.
    @test isfile(joinpath(PKG_DIR, "config", "ImathConfig.h"))
    @test occursin("#define IMATH_INTERNAL_NAMESPACE Imath_3_2",
                   read(joinpath(PKG_DIR, "config", "ImathConfig.h"), String))
    # Every [types] instantiate entry became a function of the library.
    demangled = Set(String(get(f, "demangled", "")) for f in META["functions"])
    @test "void Imath_3_2::extractEulerXYZ<double>(Imath_3_2::Matrix44<double> const&, Imath_3_2::Vec3<double>&)" in demangled
    @test any(d -> startswith(d, "int Imath_3_2::solveCubic<double>("), demangled)
    @test any(d -> occursin("Matrix44<double>::inverse(bool) const", d), demangled)
end

@testset "Signatures come from DWARF" begin
    byname(n) = [f for f in META["functions"] if f["mangled"] == n]
    # Imath_3_2::succf(float)
    s = byname("_ZN9Imath_3_25succfEf")
    @test length(s) == 1
    @test get(s[1], "parameters_source", "dwarf") != "inferred"
    # hsv2rgb_d(const Vec3<double>&)
    h = byname("_ZN9Imath_3_29hsv2rgb_dERKNS_4Vec3IdEE")
    @test length(h) == 1
    @test [q["name"] for q in h[1]["parameters"]] == ["hsv"]
    @test META["function_count"] >= 250
end

@testset "Load and call" begin
    include(joinpath(JULIA_DIR, "Imath.jl"))
    I = Imath
    # The library is the pinned release (a value macro of the harvested header).
    @test I.IMATH_VERSION_STRING() == "3.2.3"
    # Probe-dependent: IMATH_HALF_USE_LOOKUP_TABLE is on in the harvested
    # config, so half.cpp defines the exported table.
    @test I.imath_half_to_float_table_ptr() != C_NULL
    # The C half API (static inline, [wrap.macros]) agrees with Julia's Float16.
    @test I.imath_float_to_half(1.0f0) == reinterpret(UInt16, Float16(1.0))
    @test I.imath_half_to_float(0xc100) == -2.5f0
    # One compiled function and one instantiated template.
    @test I.Imath_3_2_succf(1.0f0) == nextfloat(1.0f0)
    @test I.Imath_3_2_Vec3_double_operatorxor(Ref(I.Vec3_double(1, 2, 3)), Ref(I.Vec3_double(4, 5, 6))) == 32.0
end

end
