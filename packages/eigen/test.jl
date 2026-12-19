#!/usr/bin/env julia
# eigen Hub package — integration test
#
# Tests the RepliBuild pipeline for Eigen 5.0.1, a header-only C++ template
# library whose whole library is what replibuild.toml instantiates:
#   build → wrap (thunks compiled ahead of time) → load → one A + B
# and asserts what the build is made of: only units RepliBuild generated (no
# upstream .cpp), the instantiate entries in the library, the ownership facts
# for MatrixXd, and the thunks library. Two engine gaps that shaped the recipe
# are checked directly against the compiler, without a build, and marked
# @test_broken (GENERATOR-class-template-member-static-assert.md; the
# instantiate one, GENERATOR-instantiate-overload-with-template.md, is fixed
# since 2026-12-13).
#
# Never cleans and never pulls: `build` compiles only what is missing or has
# changed, and sources are fetched only when the recipe's pin is new. To
# rebuild from cold, keeping the sources, run RepliBuild's sweep tool:
#   julia --project=<RepliBuild.jl> test/tools/hub_sweep.jl <hub> --only eigen --out <dir>
#
# A cold build takes about 25 minutes and 6 GB here; loading the wrapper ~60 s.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/eigen/test.jl
#
# For "does the wrapper work?" reach for test_deep.jl instead.

using Test
using RepliBuild
using JSON

const PKG_DIR   = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const JULIA_DIR = joinpath(PKG_DIR, "julia")

@testset "eigen Hub Package" begin

@testset "Build pipeline" begin
    lib = RepliBuild.build(TOML_PATH)
    @test isfile(lib)
    @test endswith(lib, "libeigen.so") || endswith(lib, "libeigen.dll")
    @test filesize(lib) > 10_000_000
    @test isfile(joinpath(JULIA_DIR, "compilation_metadata.json"))
    wrapper = RepliBuild.wrap(TOML_PATH)
    @test isfile(wrapper)
    @test basename(wrapper) == "Eigen.jl"
    @test isfile(joinpath(JULIA_DIR, "libeigen_thunks.so")) ||
          isfile(joinpath(JULIA_DIR, "libeigen_thunks.dll"))
    @test isfile(joinpath(JULIA_DIR, "thunk_manifest.json"))
end

META = JSON.parsefile(joinpath(JULIA_DIR, "compilation_metadata.json"))

@testset "What was compiled" begin
    @test META["language"] == "c++"
    # Header-only: every unit is one RepliBuild generated. No test, benchmark,
    # BLAS/LAPACK front end or unsupported/ module was compiled.
    @test all(s -> occursin(".replibuild_cache/replibuild_", s), META["source_files"])
    units = sort(basename.(META["source_files"]))
    @test "replibuild_templates.cpp" in units
    @test "replibuild_records.cpp" in units
    @test "replibuild_instantiate.cpp" in units
    @test "-mavx" in META["compile_flags"]
    @test "-DNDEBUG" in META["compile_flags"]
    mangled = Set(String(f["mangled"]) for f in META["functions"])
    # [types] instantiate: a CRTP-base member, an expression operator, an eval.
    @test "_ZN5Eigen15PlainObjectBaseINS_6MatrixIdLin1ELin1ELi0ELin1ELin1EEEE6resizeEll" in mangled
    @test "_ZNK5Eigen10MatrixBaseINS_6MatrixIdLin1ELin1ELi0ELin1ELin1EEEEplIS2_EEKNS_13CwiseBinaryOpINS_8internal13scalar_sum_opIdNS6_6traitsIT_E6ScalarEEEKS2_KS9_EERKNS0_IS9_EE" in mangled
    @test "_ZNK5Eigen9DenseBaseINS_13CwiseBinaryOpINS_8internal13scalar_sum_opIddEEKNS_6MatrixIdLin1ELin1ELi0ELin1ELin1EEES7_EEE4evalEv" in mangled
    # [types] templates: LLT<MatrixXd>'s own constructor.
    @test "_ZN5Eigen3LLTINS_6MatrixIdLin1ELin1ELi0ELin1ELin1EEELi1EEC2Ev" in mangled ||
          "_ZN5Eigen3LLTINS_6MatrixIdLin1ELin1ELi0ELin1ELin1EEELi1EEC1Ev" in mangled
    @test META["function_count"] > 5_000
end

@testset "Ownership facts from the compiler" begin
    # Found only with the umbrella header in [wrap] shim_headers: MatrixXd owns
    # heap memory and has to be ended.
    t = META["ownership"]["types"]
    @test get(get(t, "Matrix<double, -1, -1, 0, -1, -1>", Dict()), "ends", false) == true
end

@testset "Recipe shape forced by the engine (checked against the compiler)" begin
    C = RepliBuild.Compiler
    # The build's own configuration, the dependency's include folders merged in
    # (the checkout is already at the pin after "Build pipeline": nothing is fetched).
    cfg = cd(PKG_DIR) do
        RepliBuild.DependencyResolver.resolve_dependencies(RepliBuild.ConfigurationManager.load_config(TOML_PATH))
    end
    dir = mktempdir()
    # `[types] templates = ["Eigen::Matrix<double,-1,-1>"]` writes
    # `template class Eigen::Matrix<double,-1,-1>;`, which instantiates the
    # static_assert-guarded Matrix(x, y, z). GENERATOR-class-template-member-static-assert.md
    tu = joinpath(dir, "replibuild_templates.cpp")
    C._write_template_tu(tu, ["Eigen/Dense"], ["Eigen::Matrix<double,-1,-1>"], false)
    @test_broken first(C._template_tu_compiles(cfg, tu))
    # `[types] instantiate` cannot pick Matrix4f's copy assignment out of an
    # overload set that also holds operator= templates.
    # GENERATOR-instantiate-overload-with-template.md
    # 2026-12-13: fixed in RepliBuild.jl 94cb5a33, and the entry is back in the
    # recipe. The engine writes a row that fails this way again through a call
    # (`_pick_definition`) after the first compile, so the unit text alone
    # still does not compile (the old `@test_broken` here, now `@test !`); what
    # matters is that the build bound it: the copy assignment's symbol is a
    # function of the metadata.
    e = "Eigen::Matrix4f::operator=(const Eigen::Matrix4f&)"
    unit = joinpath(dir, "replibuild_instantiate.cpp")
    write(unit, C._instantiate_unit_text(["Eigen/Dense"], [(e, C._parse_instance_entry(e))]))
    @test !first(C._template_tu_compiles(cfg, unit))
    @test e in RepliBuild.TOML.parsefile(TOML_PATH)["types"]["instantiate"]
    @test any(f -> get(f, "mangled", "") == "_ZN5Eigen6MatrixIfLi4ELi4ELi0ELi4ELi4EEaSERKS1_", META["functions"])
    # The same unit with a member that has no template twin compiles.
    e2 = "Eigen::DenseBase<Eigen::Matrix4f>::sum() const"
    write(unit, C._instantiate_unit_text(["Eigen/Dense"], [(e2, C._parse_instance_entry(e2))]))
    @test first(C._template_tu_compiles(cfg, unit))
end

@testset "Load and call" begin
    include(joinpath(JULIA_DIR, "Eigen.jl"))
    E = Eigen
    @test E.THUNKS_LIBRARY_PATH != "" && isfile(E.THUNKS_LIBRARY_PATH)
    MXd = E.Matrix_double_minus_1_minus_1_0_minus_1_minus_1
    @test sizeof(MXd) == 24                       # data pointer, rows, cols
    function mat(vals)
        p = Ptr{MXd}(Libc.malloc(sizeof(MXd)))
        E.Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_Matrix(p)
        E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_resize(p, size(vals)...)
        for i in axes(vals, 1), j in axes(vals, 2)
            unsafe_store!(E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_coeffRef(p, i - 1, j - 1), vals[i, j])
        end
        p
    end
    A = mat([4.0 1; 1 3]); B = mat([1.0 2; 3 4])
    # A + B: a lazy CwiseBinaryOp, then eval() into a MatrixXd Julia owns.
    xpr = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_operatorplus_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(
        A, Ptr{E.MatrixBase_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1}(B))
    S = E.Eigen_DenseBase_Eigen_CwiseBinaryOp_Eigen_internal_scalar_sum_op_double_double_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_const_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_const_eval(Ref(xpr))
    @test S isa RepliBuild.CxxObjects.Owned
    d = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_data(S)
    @test unsafe_wrap(Array, d, (2, 2)) == [5.0 3.0; 4.0 7.0]
    RepliBuild.release!(S)
    @test !RepliBuild.isalive(S)
    for p in (A, B)
        E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_destroy_PlainObjectBase(p)
        Libc.free(p)
    end
end

end
