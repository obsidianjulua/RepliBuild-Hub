#!/usr/bin/env julia
# boostmultiprecision Hub package — integration test
#
# Tests the RepliBuild pipeline for Boost.Multiprecision 1.92.0 (standalone,
# header-only, with Boost.Config and Boost.Math beside it):
#   build → wrap (thunks compiled ahead of time) → load → one call per type
# and asserts what the build is made of: no source file of the library, the
# three generated units that instantiate it ([types] records / instantiate
# and the forced constructors), and the thunks library.
#
# This library was chosen to break the pipeline. What does not wrap is
# recorded in FINDINGS.md beside this file and in the GENERATOR-*.md reports;
# a @test_broken here points at the report that explains it. A @test_broken
# that starts passing means the engine fixed it: change it to @test.
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only boostmultiprecision --out <dir>
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/boostmultiprecision/test.jl
#
# For "does the wrapper work?" reach for test_deep.jl instead.

using Test
using RepliBuild
using JSON
using TOML

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "boostmultiprecision Hub Package" begin

@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libboostmultiprecision.so")
    @test filesize(lib) > 1_000_000
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    @test basename(wrapper) == "Boostmultiprecision.jl"
    @test isfile(joinpath(JULIA_DIR, "libboostmultiprecision_thunks.so"))
    @test isfile(joinpath(JULIA_DIR, "thunk_manifest.json"))
end

META = JSON.parsefile(joinpath(JULIA_DIR, "compilation_metadata.json"))

@testset "What was compiled" begin
    @test META["language"] == "c++"
    # Header-only: every unit is one the build generated itself. No .cpp of
    # Multiprecision, Config or Math (tests, benchmarks, b2 probes) got in.
    units = sort(unique(basename.(META["source_files"])))
    @test all(u -> startswith(u, "replibuild_"), units)
    @test "replibuild_instantiate.cpp" in units
    @test "replibuild_records.cpp" in units
    @test !any(f -> String(f["name"]) == "main", META["functions"])
    @test "-DBOOST_MP_STANDALONE" in META["compile_flags"]
    # The instantiate unit's functions all reached the library.
    inst = JSON.parsefile(joinpath(PKG_DIR, ".replibuild_cache", "replibuild_instantiate.json"))
    mangled = Set(String(f["mangled"]) for f in META["functions"])
    @test length(inst) == length(TOML.parsefile(TOML_PATH)["types"]["instantiate"])
    # Every entry is in the library's dynamic table ...
    lib = joinpath(JULIA_DIR, "libboostmultiprecision.so")
    dyn = Set(split(read(`nm -D --defined-only --format=just-symbols $lib`, String)))
    @test all(in(dyn), inst)
    # ... and in the wrapper's metadata, the ten std::numeric_limits<…>::max
    # too (dropped at 445401be:
    # packages/spdlog/GENERATOR-instantiate-std-function-template-dropped.md;
    # fixed in RepliBuild.jl 07b81548).
    @test all(in(mangled), filter(s -> !startswith(s, "_ZNSt"), inst))
    @test count(s -> startswith(s, "_ZNSt"), inst) == 10
    @test all(in(mangled), inst)
    # libquadmath is linked (float128_backend calls sqrtq, quadmath_snprintf ...).
    @test occursin("libquadmath", read(`readelf -d $lib`, String))
end

@testset "Signatures come from DWARF" begin
    byname(d) = [f for f in META["functions"] if occursin(d, String(f["demangled"]))]
    # __int128 and unsigned __int128 are mapped: Int128 / UInt128 returns.
    c = byname("int_backend<256ul, 256ul, (boost::multiprecision::cpp_integer_type)1, (boost::multiprecision::cpp_int_check_type)0, void>, (boost::multiprecision::expression_template_option)0>::convert_to<__int128>() const")
    @test length(c) == 1 && c[1]["return_type"]["julia_type"] == "Int128"
    # __float128 is not: its julia_type is the `Any` sentinel (GENERATOR-float128-by-value.md).
    q = byname("float128_procs::nextafter(__float128, __float128)")
    @test length(q) == 1 && q[1]["return_type"]["julia_type"] == "Any"
    @test all(f -> get(f, "parameters_source", "dwarf") == "dwarf",
              filter(f -> !isempty(f["parameters"]), META["functions"]))
end

@testset "Load and call" begin
    include(joinpath(JULIA_DIR, "Boostmultiprecision.jl"))
    B = Boostmultiprecision
    @test B.THUNKS_LIBRARY_PATH != "" && isfile(B.THUNKS_LIBRARY_PATH)
    # boost::math::factorial<cpp_bin_float_50>(50): a 64-byte record by value.
    f = B.factorial_bin50(UInt32(50))
    todbl = getfield(B, :boost_multiprecision_number_boost_multiprecision_backends_cpp_bin_float_50u_boost_multiprecision_backends_digit_base_type10_void_int_0_0_boost_multiprecision_expression_template_option0_convert_to_double)
    @test todbl(Ref(f)) == Float64(factorial(big(50)))
    # The free functions are methods of one short name per operation, one per
    # number type (et_on and et_off cpp_dec_float_50 both).
    @test length(methods(B.mp_add)) == 10
    @test length(methods(B.mp_sqrt)) == 5     # the five floating types
    # number<> constructors: none at 445401be (GENERATOR-enum-template-arg-ctor.md);
    # bound since RepliBuild.jl c09b2ce5.
    @test any(n -> occursin(r"^boost_multiprecision_number_.*_number$", string(n)) &&
                          !occursin("_destroy_", string(n)), names(B; all = true))
end

end
