#!/usr/bin/env julia
# eigen Hub package — deep behaviour test
#
# Assumes the wrapper is already built (test.jl builds and wraps; this only
# verifies). Eigen was chosen to break the pipeline, so this file is organised
# by the mechanisms it pushes on, and compares every value with what the same
# C++ computes (values from a C++ program against the pinned headers, built
# with the recipe's flags; quoted beside each check):
#
#   * layouts: sizeof of every type the API crosses, as C++ gives it
#   * dynamic matrices: construct in caller memory, resize, coeffRef,
#     operator(), data(), setZero/setIdentity/setRandom, and a MatrixXd
#     returned by value, held and ended by Julia (glibc's mallinfo2)
#   * expression templates: A + B, A * B and B' are lazy objects; eval()
#     makes a matrix; operator= from a Product
#   * Block returns: block(), col(), row(), and writes through a block
#   * Map: a zero-copy view of a Julia Array, read and written in place
#   * Ref<const MatrixXd> / Ref<MatrixXd>
#   * decompositions: LLT, PartialPivLU, HouseholderQR solve; SelfAdjoint
#     eigenvalues; JacobiSVD singular values; EigenSolver's complex eigenvalues
#     and a std::complex<double> returned by value
#   * fixed size: Vector3d(x, y, z), cross, Matrix3d inverse by value
#   * 32-byte alignment (Matrix4f, Vector4d under -mavx)
#   * CRTP: members of PlainObjectBase / DenseBase / MatrixBase /
#     DenseCoeffsBase called on the matrix; base-class reference parameters
#
# What the wrapper cannot do is @test_broken, with the report beside this
# file that explains it. A @test_broken that starts passing means the engine
# fixed it: change it to @test.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/eigen/test_deep.jl

using Test

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Eigen.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    using RepliBuild
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end

include(WRAPPER)
import RepliBuild

const E = Eigen

# ── Types ────────────────────────────────────────────────────────────────────
const MXd = E.Matrix_double_minus_1_minus_1_0_minus_1_minus_1      # MatrixXd
const VXd = E.Matrix_double_minus_1_1_0_minus_1_1                  # VectorXd
const M3d = E.Matrix_double_3_3_0_3_3
const V3d = E.Matrix_double_3_1_0_3_1
const V4d = E.Matrix_double_4_1_0_4_1
const M4f = E.Matrix_float_4_4_0_4_4
const MB_MXd = E.MatrixBase_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const EB_MXd = E.EigenBase_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const MB_VXd = E.MatrixBase_Eigen_Matrix_double_minus_1_1_0_minus_1_1
const MB_V3d = E.MatrixBase_Eigen_Matrix_double_3_1_0_3_1
const MB_V4d = E.MatrixBase_Eigen_Matrix_double_4_1_0_4_1
const MB_M4f = E.MatrixBase_Eigen_Matrix_float_4_4_0_4_4
const LLTd   = E.LLT_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_1
const LUd    = E.PartialPivLU_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_int
const QRd    = E.HouseholderQR_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const SAESd  = E.SelfAdjointEigenSolver_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const SVDd   = E.JacobiSVD_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0
const ESd    = E.EigenSolver_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const MapXd  = E.Map_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0_Eigen_Stride_0_0
const CMapVd = E.Map_const_Eigen_Matrix_double_minus_1_1_0_minus_1_1_0_Eigen_Stride_0_0
const RefC   = E.Ref_const_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0_Eigen_OuterStride_minus_1
const RefM   = E.Ref_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0_Eigen_OuterStride_minus_1
const SumXpr = E.CwiseBinaryOp_Eigen_internal_scalar_sum_op_double_double_const_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_const_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const ProdXpr = E.Product_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0
const TrXpr  = E.Transpose_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1
const BlockXd = E.Block_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_minus_1_minus_1_false

# ── Functions (the wrapper's names, shortened) ───────────────────────────────
const mxd_ctor     = E.Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_Matrix
const mxd_resize   = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_resize
const mxd_coeffref = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_coeffRef
const mxd_coeff    = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_coeff
const mxd_call     = E.Eigen_DenseCoeffsBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_operatorcall
const mxd_rows     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_rows
const mxd_cols     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_cols
const mxd_data     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_data
const mxd_dtor     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_destroy_PlainObjectBase
const mxd_setzero  = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_setZero
const mxd_setrand  = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_setRandom
const mxd_setid    = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_setIdentity
const mxd_sum      = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_sum
const mxd_trace    = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_trace
const mxd_det      = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_determinant
const mxd_norm     = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_norm
const mxd_plus     = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_operatorplus_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1
const mxd_times    = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_operatormul_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1
const mxd_transpose = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_transpose
const mxd_adjoint  = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_adjoint
const sum_eval     = E.Eigen_DenseBase_Eigen_CwiseBinaryOp_Eigen_internal_scalar_sum_op_double_double_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_const_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_const_eval
const prod_eval    = E.Eigen_DenseBase_Eigen_Product_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_eval
const tr_eval      = E.Eigen_DenseBase_Eigen_Transpose_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_eval
const assign_prod  = E.Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_operatorassign_Eigen_Product_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0
const mxd_block    = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_block_long_long
const mxd_col      = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_col
const mxd_row      = E.Eigen_DenseBase_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_row
const block_sum    = E.Eigen_DenseBase_Eigen_Block_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_minus1_minus1_false_sum
const block_zero   = E.Eigen_DenseBase_Eigen_Block_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_minus1_minus1_false_setZero
const col_sum      = E.Eigen_DenseBase_Eigen_Block_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_minus1_1_true_sum
const row_sum      = E.Eigen_DenseBase_Eigen_Block_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_minus1_false_sum
const vxd_ctor     = E.Eigen_Matrix_double_minus1_1_0_minus1_1_Matrix
const vxd_resize   = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_1_0_minus1_1_resize
const vxd_coeffref = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_1_0_minus1_1_coeffRef
const vxd_rows     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_1_0_minus1_1_rows
const vxd_data     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_1_0_minus1_1_data
const vxd_dtor     = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_1_0_minus1_1_destroy_PlainObjectBase
const vxd_dot      = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_1_0_minus1_1_dot_Eigen_Matrix_double_minus1_1_0_minus1_1
const vxd_norm     = E.Eigen_MatrixBase_Eigen_Matrix_double_minus1_1_0_minus1_1_norm

# ── Helpers ──────────────────────────────────────────────────────────────────
# A matrix built from Julia lives in memory the caller provides (constructor
# wrappers are placement constructors) and is ended with PlainObjectBase's
# destructor: Matrix's own is implicit and inline, so the library has no symbol
# for it.
function new_mat(vals::AbstractMatrix)
    p = Ptr{MXd}(Libc.malloc(sizeof(MXd)))
    mxd_ctor(p)
    mxd_resize(p, size(vals)...)
    for i in axes(vals, 1), j in axes(vals, 2)
        unsafe_store!(mxd_coeffref(p, i - 1, j - 1), vals[i, j])
    end
    return p
end
free_mat(p::Ptr{MXd}) = (mxd_dtor(p); Libc.free(p); nothing)
function new_vec(vals::AbstractVector)
    p = Ptr{VXd}(Libc.malloc(sizeof(VXd)))
    vxd_ctor(p)
    vxd_resize(p, length(vals))
    for i in eachindex(vals); unsafe_store!(vxd_coeffref(p, i - 1), vals[i]); end
    return p
end
free_vec(p::Ptr{VXd}) = (vxd_dtor(p); Libc.free(p); nothing)
# Column-major read of a MatrixXd (a Ptr or the Owned object a wrapper returned).
read_mat(m) = copy(unsafe_wrap(Array, mxd_data(m), (mxd_rows(m), mxd_cols(m))))
read_vec(v) = copy(unsafe_wrap(Array, vxd_data(v), vxd_rows(v)))
# A pointer to a matrix, as one of its CRTP bases (offset 0).
as(::Type{B}, p::Ptr) where {B} = Ptr{B}(p)
# Placement-construct a decomposition with its default constructor.
function new_obj(::Type{T}, ctor) where {T}
    p = Ptr{T}(Libc.malloc(sizeof(T)))
    ctor(p)
    return p
end
aligned32(n) = ccall(:aligned_alloc, Ptr{Cvoid}, (Csize_t, Csize_t), 32, n)

struct MallInfo2
    arena::Csize_t; ordblks::Csize_t; smblks::Csize_t; hblks::Csize_t; hblkhd::Csize_t
    usmblks::Csize_t; fsmblks::Csize_t; uordblks::Csize_t; fordblks::Csize_t; keepcost::Csize_t
end
function allocated()
    Sys.islinux() || return nothing
    GC.gc(); GC.gc()
    mi = ccall(:mallinfo2, MallInfo2, ())
    return Int(mi.uordblks) + Int(mi.hblkhd)
end

const A = new_mat([4.0 1.0; 1.0 3.0])      # symmetric positive definite
const B = new_mat([1.0 2.0; 3.0 4.0])
const b = new_vec([1.0, 2.0])

@testset "eigen deep" begin

@testset "Layouts match C++ (sizeof, -mavx)" begin
    # C++: MatrixXd 24, VectorXd 16, Matrix3d 72, Vector3d 24, Vector4d 32,
    # Matrix4f 64, LLT 40, PartialPivLU 72, HouseholderQR 64,
    # SelfAdjointEigenSolver 96, JacobiSVD 496, Map<MatrixXd> 32,
    # Ref<const MatrixXd> 64, Ref<MatrixXd> 40, Block<MatrixXd> 56,
    # Transpose<MatrixXd> 8, CwiseBinaryOp<sum, …> 24, Product<…> 16
    for (T, n) in ((MXd, 24), (VXd, 16), (M3d, 72), (V3d, 24), (V4d, 32), (M4f, 64),
                   (LLTd, 40), (LUd, 72), (QRd, 64), (SAESd, 96), (SVDd, 496),
                   (MapXd, 32), (RefC, 64), (RefM, 40), (BlockXd, 56),
                   (TrXpr, 8), (SumXpr, 24), (ProdXpr, 16))
        @test sizeof(T) == n
        @test E.struct_size(nameof(T)) == n
    end
end

@testset "Dynamic matrices (MatrixXd)" begin
    @test read_mat(A) == [4.0 1.0; 1.0 3.0]
    @test (mxd_rows(A), mxd_cols(A)) == (2, 2)
    @test unsafe_load(mxd_coeff(A, 1, 0)) == 1.0
    @test unsafe_load(mxd_call(B, 1, 0)) == 3.0              # B(1,0), DenseCoeffsBase<_, 1>
    @test mxd_sum(A) == 9.0
    @test mxd_trace(A) == 7.0
    @test mxd_det(A) ≈ 11.0                                    # C++: 11
    @test mxd_norm(A) ≈ sqrt(27.0)
    m = new_mat(zeros(1, 1))
    mxd_resize(m, 3, 4)
    @test (mxd_rows(m), mxd_cols(m)) == (3, 4)
    mxd_setid(m)
    @test read_mat(m) == [1.0 0 0 0; 0 1 0 0; 0 0 1 0]
    mxd_setrand(m)
    r = read_mat(m)
    @test all(x -> -1 <= x <= 1, r) && any(!=(0), r)
    mxd_setzero(m)
    @test all(==(0), read_mat(m))
    # data() is the matrix's own heap buffer: a write through it is a write to the matrix.
    unsafe_store!(mxd_data(m), 42.0, 1)
    @test unsafe_load(mxd_coeff(m, 0, 0)) == 42.0
    free_mat(m)
end

@testset "Expression templates" begin
    # A + B is a lazy CwiseBinaryOp holding references to A and B, not a matrix.
    xs = mxd_plus(A, as(MB_MXd, B))
    @test xs isa SumXpr
    @test reinterpret(UInt, collect(xs.m_lhs))[1] == UInt(A)
    @test reinterpret(UInt, collect(xs.m_rhs))[1] == UInt(B)
    S = sum_eval(Ref(xs))                                      # (A + B).eval()
    @test S isa RepliBuild.CxxObjects.Owned{MXd}
    @test read_mat(S) == [5.0 3.0; 4.0 7.0]                    # C++: 5 3 4 7
    # A * B is a Product: eval() runs the GEMM.
    xp = mxd_times(A, as(MB_MXd, B))
    @test xp isa ProdXpr
    P = prod_eval(Ref(xp))
    @test read_mat(P) == [7.0 12.0; 10.0 14.0]                 # C++: 7 12 10 14
    # C = A * B through Matrix::operator=(const DenseBase<Product>&).
    C = new_mat(zeros(1, 1))
    rp = Ref(xp)
    GC.@preserve rp assign_prod(C, Ptr{E.DenseBase_Eigen_Product_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0}(
        Base.unsafe_convert(Ptr{ProdXpr}, rp)))
    @test read_mat(C) == [7.0 12.0; 10.0 14.0]
    free_mat(C)
    # B' is a Transpose view; eval() makes a row-major matrix, as C++ does.
    xt = mxd_transpose(B)
    @test xt isa TrXpr
    T = tr_eval(Ref(xt))
    @test T isa RepliBuild.CxxObjects.Owned{E.Matrix_double_minus_1_minus_1_1_minus_1_minus_1}
    rT = E.Eigen_PlainObjectBase_Eigen_Matrix_double_minus1_minus1_1_minus1_minus1_data(T)
    @test permutedims(unsafe_wrap(Array, rT, (2, 2))) == [1.0 3.0; 2.0 4.0]   # C++: B^T = 1 3 2 4
    # From a compiled function, 1,000 times.
    f(n) = (s = 0.0; for _ in 1:n; s += read_mat(sum_eval(Ref(mxd_plus(A, as(MB_MXd, B)))))[2, 2]; end; s)
    @test f(1000) == 7000.0
    # The other operand passed as the matrix pointer itself: refused, the
    # parameter is `Ref{MatrixBase<…>}` (CRTP base reference).
    # packages/jsoncpp/GENERATOR-wrapper-audit-4.6.1.md, Finding 3.
    # 2026-12-13: fixed in RepliBuild.jl 58330163. C++: A + B = 5 3 4 7.
    @test applicable(mxd_plus, A, B)
    @test read_mat(sum_eval(Ref(mxd_plus(A, B)))) == [5.0 3.0; 4.0 7.0]
    # adjoint() returns Transpose<const MatrixXd>: an ABI trap.
    # GENERATOR-const-template-arg-record-by-value.md
    # 2026-12-13: fixed in RepliBuild.jl 925c499a. The Transpose holds a
    # reference to A, as in C++ (`&A.adjoint().nestedExpression() == &A`).
    @test try mxd_adjoint(A); true catch e; occursin("ABI Safety Trap", sprint(showerror, e)) ? false : rethrow() end
    @test reinterpret(UInt64, collect(getfield(mxd_adjoint(A), 1)))[1] == UInt64(A)
    # Julia's own operators are not defined for these types (by design: an
    # operator is a function named with a word).
    @test !applicable(+, A, B)
end

@testset "A MatrixXd returned by value is held and ended by Julia" begin
    S = sum_eval(Ref(mxd_plus(A, as(MB_MXd, B))))
    @test RepliBuild.isalive(S)
    RepliBuild.release!(S)
    @test !RepliBuild.isalive(S)
    @test_throws ArgumentError read_mat(S)
    if Sys.islinux()
        N = 100
        Ab = new_mat(rand(N, N)); Bb = new_mat(rand(N, N))
        rx = Ref(mxd_plus(Ab, as(MB_MXd, Bb)))
        ev() = sum_eval(rx)
        ev()
        a0 = allocated()
        held = [ev() for _ in 1:500]                            # 500 × 80 KB
        grown = allocated() - a0
        foreach(RepliBuild.release!, held)
        released = allocated() - a0
        held = nothing
        dropped() = (for _ in 1:500; ev(); end; nothing)
        dropped()
        collected = allocated() - a0
        @test grown > 30_000_000
        @test abs(released) < 1_000_000
        @test abs(collected) < 1_000_000
        free_mat(Ab); free_mat(Bb)
    end
end

@testset "Block returns" begin
    Bc = new_mat([1.0 2.0; 3.0 4.0])
    blk = mxd_block(Bc, 0, 1, 2, 1)                              # B.block(0,1,2,1)
    @test blk isa BlockXd
    @test block_sum(Ref(blk)) == 6.0
    @test col_sum(Ref(mxd_col(Bc, 1))) == 6.0                    # B.col(1)
    @test row_sum(Ref(mxd_row(Bc, 1))) == 7.0                    # B.row(1)
    block_zero(Ref(blk))                                         # writes into Bc
    @test read_mat(Bc) == [1.0 0.0; 3.0 0.0]
    free_mat(Bc)
end

@testset "Map: zero-copy view of a Julia Array" begin
    map_ctor = E.Eigen_Map_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_Eigen_Stride_0_0_Map
    mp = Ptr{MapXd}(Libc.malloc(sizeof(MapXd)))
    J = [1.0 2.0; 3.0 4.0]
    GC.@preserve J begin
        map_ctor(mp, J, 2, 2, Ref(E.Stride_0_0()))               # Map<MatrixXd>(J.data, 2, 2)
        @test E.Eigen_DenseBase_Eigen_Map_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_Eigen_Stride_0_0_sum(mp) == 10.0
        E.Eigen_DenseBase_Eigen_Map_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_Eigen_Stride_0_0_transposeInPlace(mp)
    end
    @test J == [1.0 3.0; 2.0 4.0]                                # changed in place
    JS = [4.0 1.0; 1.0 3.0]
    L = new_obj(LLTd, E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_LLT)
    GC.@preserve JS begin
        map_ctor(mp, JS, 2, 2, Ref(E.Stride_0_0()))
        E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_compute_Eigen_Map_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_Eigen_Stride_0_0(
            L, as(E.EigenBase_Eigen_Map_Eigen_Matrix_double_minus_1_minus_1_0_minus_1_minus_1_0_Eigen_Stride_0_0, mp))
        @test E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_info(L) == E.Success
        E.Eigen_DenseBase_Eigen_Map_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_Eigen_Stride_0_0_setZero(mp)
    end
    @test all(==(0), JS)
    v = [1.0, 2.0, 3.0]
    cm = Ptr{CMapVd}(Libc.malloc(sizeof(CMapVd)))
    GC.@preserve v begin
        E.Eigen_Map_Eigen_Matrix_double_minus1_1_0_minus1_1_const_0_Eigen_Stride_0_0_Map(cm, v, 3, Ref(E.Stride_0_0()))
        @test E.Eigen_DenseBase_Eigen_Map_Eigen_Matrix_double_minus1_1_0_minus1_1_const_0_Eigen_Stride_0_0_sum(cm) == 6.0
    end
    Libc.free(mp); Libc.free(cm)
end

@testset "Ref<const MatrixXd> / Ref<MatrixXd>" begin
    # The types are laid out (sizes above), but nothing makes one from a
    # MatrixXd: Ref's converting constructors are constructor templates.
    # GENERATOR-constructor-template-unreachable.md
    refc_from_matrix = Symbol("Eigen_Ref_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_const_0_Eigen_OuterStride_minus1_Ref_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1")
    @test_broken isdefined(E, refc_from_matrix)
    # Only the copy constructor is there for Ref<const MatrixXd>.
    @test length(methods(E.Eigen_Ref_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_const_0_Eigen_OuterStride_minus1_Ref)) == 1
end

@testset "Decompositions" begin
    # C++: x = 0.090909090909090912, 0.63636363636363635 for A x = b, by all three.
    want = [0.09090909090909091, 0.6363636363636364]
    L = new_obj(LLTd, E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_LLT)
    E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(L, as(EB_MXd, A))
    @test E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_info(L) == E.Success
    sl = E.Eigen_SolverBase_Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_solve_Eigen_Matrix_double_minus1_1_0_minus1_1(L, as(MB_VXd, b))
    x = E.Eigen_DenseBase_Eigen_Solve_Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_Eigen_Matrix_double_minus1_1_0_minus1_1_eval(Ref(sl))
    @test read_vec(x) ≈ want
    # matrixL() returns TriangularView<const MatrixXd, Lower>: an ABI trap.
    # GENERATOR-const-template-arg-record-by-value.md
    # 2026-12-13: fixed in RepliBuild.jl 925c499a. The view holds a reference
    # to the LLT's own m_matrix (its first member), as in C++.
    @test try E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_matrixL(L); true catch e; occursin("ABI Safety Trap", sprint(showerror, e)) ? false : rethrow() end
    @test reinterpret(UInt64, collect(getfield(E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_matrixL(L), 1)))[1] == UInt64(L)

    U = new_obj(LUd, E.Eigen_PartialPivLU_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_int_PartialPivLU)
    E.Eigen_PartialPivLU_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_int_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(U, as(EB_MXd, A))
    @test E.Eigen_PartialPivLU_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_int_determinant(U) ≈ 11.0
    su = E.Eigen_SolverBase_Eigen_PartialPivLU_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_int_solve_Eigen_Matrix_double_minus1_1_0_minus1_1(U, as(MB_VXd, b))
    @test read_vec(E.Eigen_DenseBase_Eigen_Solve_Eigen_PartialPivLU_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_int_Eigen_Matrix_double_minus1_1_0_minus1_1_eval(Ref(su))) ≈ want

    Q = new_obj(QRd, E.Eigen_HouseholderQR_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_HouseholderQR)
    E.Eigen_HouseholderQR_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(Q, as(EB_MXd, A))
    sq = E.Eigen_SolverBase_Eigen_HouseholderQR_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_solve_Eigen_Matrix_double_minus1_1_0_minus1_1(Q, as(MB_VXd, b))
    @test read_vec(E.Eigen_DenseBase_Eigen_Solve_Eigen_HouseholderQR_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_Eigen_Matrix_double_minus1_1_0_minus1_1_eval(Ref(sq))) ≈ want

    # Self-adjoint eigenvalues, C++: 2.3819660112501047 4.6180339887498931
    SA = new_obj(SAESd, E.Eigen_SelfAdjointEigenSolver_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_SelfAdjointEigenSolver)
    E.Eigen_SelfAdjointEigenSolver_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(SA, as(EB_MXd, A), 0x40)  # ComputeEigenvectors
    @test read_vec(E.Eigen_SelfAdjointEigenSolver_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_eigenvalues(SA)) ≈ [2.3819660112501047, 4.6180339887498931]

    # Singular values of B, C++: 5.4649857042190426 0.3659661906262579
    SV = new_obj(SVDd, E.Eigen_JacobiSVD_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_JacobiSVD)
    E.Eigen_JacobiSVD_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(SV, as(MB_MXd, B))
    @test read_vec(E.Eigen_SVDBase_Eigen_JacobiSVD_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_0_singularValues(SV)) ≈ [5.4649857042190426, 0.3659661906262579]

    # A rotation's eigenvalues are ±i. C++: (0,1) (0,-1), sum (0,0).
    R = new_mat([0.0 -1.0; 1.0 0.0])
    ES = new_obj(ESd, E.Eigen_EigenSolver_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_EigenSolver)
    E.Eigen_EigenSolver_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1(ES, as(EB_MXd, R), false)
    lam = E.Eigen_EigenSolver_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_eigenvalues(ES)
    @test E.Eigen_PlainObjectBase_Eigen_Matrix_std_complex_double_minus1_1_0_minus1_1_rows(lam) == 2
    l0 = unsafe_load(E.Eigen_PlainObjectBase_Eigen_Matrix_std_complex_double_minus1_1_0_minus1_1_coeff(lam, 0))
    l1 = unsafe_load(E.Eigen_PlainObjectBase_Eigen_Matrix_std_complex_double_minus1_1_0_minus1_1_coeff(lam, 1))
    @test (l0._M_value, l1._M_value) == (0.0 + 1.0im, 0.0 - 1.0im)
    s = E.Eigen_DenseBase_Eigen_Matrix_std_complex_double_minus1_1_0_minus1_1_sum(lam)   # std::complex<double> by value
    @test s isa E.complex_double && s._M_value == 0.0 + 0.0im
    free_mat(R)
end

@testset "Fixed size (Vector3d, Matrix3d)" begin
    u = Ptr{V3d}(Libc.malloc(sizeof(V3d))); w = Ptr{V3d}(Libc.malloc(sizeof(V3d)))
    E.Eigen_Matrix_double_3_1_0_3_1_Matrix(u, Ref(1.0), Ref(0.0), Ref(0.0))   # Vector3d(x, y, z), forced unit
    E.Eigen_Matrix_double_3_1_0_3_1_Matrix(w, Ref(0.0), Ref(1.0), Ref(0.0))
    @test unsafe_wrap(Array, E.Eigen_PlainObjectBase_Eigen_Matrix_double_3_1_0_3_1_data(u), 3) == [1.0, 0.0, 0.0]
    c = E.Eigen_MatrixBase_Eigen_Matrix_double_3_1_0_3_1_cross_Eigen_Matrix_double_3_1_0_3_1(u, as(MB_V3d, w))
    @test c isa V3d && collect(c.m_storage.m_data.array) == [0.0, 0.0, 1.0]     # C++: 0 0 1
    @test E.Eigen_MatrixBase_Eigen_Matrix_double_3_1_0_3_1_dot_Eigen_Matrix_double_3_1_0_3_1(u, as(MB_V3d, w)) == 0.0
    @test E.Eigen_MatrixBase_Eigen_Matrix_double_3_1_0_3_1_norm(u) == 1.0
    M = Ref(M3d())
    GC.@preserve M begin
        for (i, d) in enumerate((2.0, 3.0, 4.0))
            unsafe_store!(E.Eigen_PlainObjectBase_Eigen_Matrix_double_3_3_0_3_3_coeffRef(M, i - 1, i - 1), d)
        end
        @test E.Eigen_MatrixBase_Eigen_Matrix_double_3_3_0_3_3_determinant(M) == 24.0           # C++: 24
        inv = E.Eigen_DenseBase_Eigen_Inverse_Eigen_Matrix_double_3_3_0_3_3_eval(Ref(E.Eigen_MatrixBase_Eigen_Matrix_double_3_3_0_3_3_inverse(M)))
        @test inv isa M3d && inv.m_storage.m_data.array[9] == 0.25                          # C++: inv(2,2) = 0.25
    end
    Libc.free(u); Libc.free(w)
end

@testset "32-byte aligned fixed size (Matrix4f, Vector4d, -mavx)" begin
    # C++ alignof(Matrix4f) = alignof(Vector4d) = 32 under -mavx; the Julia
    # structs are aligned as their fields (4 and 8).
    # GENERATOR-overaligned-record-in-julia-memory.md
    # 2026-12-13: fixed in RepliBuild.jl ec434890 (with 6d5c6b96, 77ea5983).
    # Julia still cannot align a struct type above 16 (4 and 8 here), so the
    # wrapper declares both `@over_aligned ... 32`: `Ref(x)` is storage at 32,
    # and an address that is not a multiple of 32 is an ArgumentError before
    # the library runs. The old checks (`datatype_alignment >= 32`) asked for
    # what Julia cannot give, not for what C++ requires; replaced by those two.
    @test Ref(unsafe_load(Ptr{M4f}(aligned32(64)))) isa RepliBuild.AlignedRecords.AlignedRef{M4f}
    @test Ref(unsafe_load(Ptr{V4d}(aligned32(32)))) isa RepliBuild.AlignedRecords.AlignedRef{V4d}
    # On memory aligned the C++ way, everything works.
    F = Ptr{M4f}(aligned32(64))
    ccall(:memset, Ptr{Cvoid}, (Ptr{Cvoid}, Cint, Csize_t), F, 0, 64)
    E.Eigen_MatrixBase_Eigen_Matrix_float_4_4_0_4_4_setIdentity(F)
    unsafe_store!(E.Eigen_PlainObjectBase_Eigen_Matrix_float_4_4_0_4_4_coeffRef(F, 0, 3), 5f0)
    @test E.Eigen_DenseBase_Eigen_Matrix_float_4_4_0_4_4_sum(F) == 9f0
    # (F*F).eval() returns a Matrix4f by value through an aligned return slot.
    G = E.Eigen_DenseBase_Eigen_Product_Eigen_Matrix_float_4_4_0_4_4_Eigen_Matrix_float_4_4_0_4_4_0_eval(
        Ref(E.Eigen_MatrixBase_Eigen_Matrix_float_4_4_0_4_4_operatormul_Eigen_Matrix_float_4_4_0_4_4(F, as(MB_M4f, F))))
    @test G isa M4f
    @test G.m_storage.m_data.array[13] == 10f0                  # C++: (F*F)(0,3) = 10
    @test sum(G.m_storage.m_data.array) == 14f0                 # C++: sum = 14
    V = Ptr{V4d}(aligned32(32))
    for i in 0:3; unsafe_store!(E.Eigen_PlainObjectBase_Eigen_Matrix_double_4_1_0_4_1_coeffRef(V, i), Float64(i + 1)); end
    @test E.Eigen_DenseBase_Eigen_Matrix_double_4_1_0_4_1_sum(V) == 10.0                         # C++: 10
    @test E.Eigen_MatrixBase_Eigen_Matrix_double_4_1_0_4_1_dot_Eigen_Matrix_double_4_1_0_4_1(V, as(MB_V4d, V)) == 30.0   # C++: 30
    # A Julia Ref of one was 16-aligned only: about half of them were 16 mod
    # 32. Since 2026-12-13 (ec434890) every one is at 32, as C++ places one …
    mods = Set{Int}()
    junk = Any[]
    for _ in 1:400
        push!(junk, zeros(UInt8, rand(1:48)))
        r = Ref(G); push!(junk, r)
        push!(mods, Int(UInt(Base.unsafe_convert(Ptr{M4f}, r)) % 32))
    end
    @test mods == Set([0])
    # … and the wrapper passes such an address on unchanged,
    r = Ref(G)
    @test RepliBuild.JITManager.pointer_arg(Ptr{E.DenseBase_Eigen_Matrix_float_4_4_0_4_4}, r).ptr ==
          Ptr{Cvoid}(Base.unsafe_convert(Ptr{M4f}, r))
    @test E.Eigen_DenseBase_Eigen_Matrix_float_4_4_0_4_4_sum(r) == 14f0      # C++: sum of (F*F) = 14
    # while one at 16 mod 32 is refused before the library runs.
    p16 = aligned32(128)
    @test_throws ArgumentError E.Eigen_DenseBase_Eigen_Matrix_float_4_4_0_4_4_sum(Ptr{M4f}(p16 + 16))
    Libc.free(p16)
    # Called directly (no wrapper) at 16 mod 32, the library's aligned 256-bit
    # load faults, as the same call does in C++: the address breaks the
    # library's own requirement. Checked in a child process, calling the
    # library's own DenseBase<Matrix4f>::sum() on a Matrix4f at 16 mod 32.
    # (Until 2026-12-13 this was a @test_broken for the wrapper's sake; the
    # wrapper now refuses the address, above.)
    if Sys.islinux()
        code = """
            p = ccall(:aligned_alloc, Ptr{Cvoid}, (Csize_t, Csize_t), 32, 128) + 16
            ccall(:memset, Ptr{Cvoid}, (Ptr{Cvoid}, Cint, Csize_t), p, 0, 64)
            s = ccall((:_ZNK5Eigen9DenseBaseINS_6MatrixIfLi4ELi4ELi0ELi4ELi4EEEE3sumEv, $(repr(E.LIBRARY_PATH))), Cfloat, (Ptr{Cvoid},), p)
            println(s)
            """
        child = run(pipeline(ignorestatus(`$(Base.julia_cmd()) --startup-file=no -e $code`), stdout = devnull, stderr = devnull))
        @test !success(child)
    end
    # Matrix4f::operator=(const Matrix4f&), beside operator= templates: the
    # recipe has it again since 2026-12-13 (GENERATOR-instantiate-overload-with-template.md,
    # fixed in RepliBuild.jl 94cb5a33). C++: `Matrix4f H; H = G;` gives sum 14
    # and H(0,3) = 10.
    H = Ptr{M4f}(aligned32(64))
    ccall(:memset, Ptr{Cvoid}, (Ptr{Cvoid}, Cint, Csize_t), H, 0, 64)
    @test E.Eigen_Matrix_float_4_4_0_4_4_operatorassign(H, Ref(G)) == H        # Matrix4f& back
    @test E.Eigen_DenseBase_Eigen_Matrix_float_4_4_0_4_4_sum(H) == 14f0
    @test unsafe_load(H).m_storage.m_data.array[13] == 10f0
    Libc.free(H)
    Libc.free(F); Libc.free(V)
end

@testset "CRTP bases" begin
    # A member of PlainObjectBase / DenseBase / MatrixBase / DenseCoeffsBase
    # takes the matrix itself as its object (`this::Any`): every call above.
    @test mxd_sum(A) == 9.0                       # DenseBase<MatrixXd>::sum
    @test mxd_trace(A) == 7.0                     # MatrixBase<MatrixXd>::trace
    @test mxd_rows(A) == 2                        # PlainObjectBase<MatrixXd>::rows
    # So does a MatrixXd the wrapper returned (Owned).
    S = sum_eval(Ref(mxd_plus(A, as(MB_MXd, B))))
    @test mxd_sum(S) == 19.0
    # A base-class REFERENCE parameter (const MatrixBase<Other>&,
    # const EigenBase<Input>&) refuses the matrix and needs a pointer cast by
    # hand. packages/jsoncpp/GENERATOR-wrapper-audit-4.6.1.md, Finding 3.
    # 2026-12-13: fixed in RepliBuild.jl 58330163. C++: llt.compute(A) is
    # Success; A + S = 9 4 5 10 (S = A + B).
    L = new_obj(LLTd, E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_LLT)
    llt_compute = E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_compute_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1
    @test applicable(llt_compute, L, A)
    @test applicable(mxd_plus, A, S)
    @test applicable(llt_compute, L, as(EB_MXd, A))
    llt_compute(L, A)
    @test E.Eigen_LLT_Eigen_Matrix_double_minus1_minus1_0_minus1_minus1_1_info(L) == E.Success
    @test read_mat(sum_eval(Ref(mxd_plus(A, S)))) == [9.0 4.0; 5.0 10.0]
end

end

free_mat(A); free_mat(B); free_vec(b)
