#!/usr/bin/env julia
# imath Hub package — deep behaviour test
#
# Assumes the wrapper is already built (test.jl builds and wraps; this only
# verifies). Aimed at the mechanisms Imath was chosen to push:
#
#   * `half`: a class around a uint16_t with conversion operators, arithmetic
#     operators, and a C API (imath_half_to_float / imath_float_to_half,
#     static inline, under [wrap.macros]); by value in and out, inside records
#     (Vec3<half>, Color4<half>), bit patterns against Julia's Float16
#   * class templates over scalars: which specializations have a layout,
#     which members are callable, and the layout of each against C++
#   * operators: member + - ^ (dot) % (cross) [] ==, a free operator* template
#   * exceptions: Matrix44<double>::inverse(true) / gjInverse(true) throw
#     std::invalid_argument on a singular matrix
#   * a T x[4][4] member (Matrix44<double>): layout and indexing
#   * long double by value (Math<long double>::sqrt)
#   * algorithms: extractEulerXYZ, extractSHRT, jacobiEigenSolver, solveCubic,
#     hsv2rgb_d, succf, Rand48, Quat, Box
#
# Reference values come from a C++ program built against the same headers
# (the numbers are quoted in FINDINGS.md). What the wrapper cannot do yet is
# @test_broken with the report beside this file that explains it. A
# @test_broken that starts passing means the engine fixed it: change it to @test.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/imath/test_deep.jl

using Test

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Imath.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    using RepliBuild
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end

include(WRAPPER)
import RepliBuild

const I = Imath
const CxxException = RepliBuild.JITManager.CxxException

V3(x, y, z) = I.Vec3_double(x, y, z)
f16bits(x) = reinterpret(UInt16, Float16(x))
"Raw [i][j] of a Matrix44 as Julia holds it (row-major NTuple{16})."
m44(m::I.Matrix44_double, i, j) = m.x[4i + j + 1]
function identity44()
    r = Ref(I.Matrix44_double())
    I.Imath_3_2_Matrix44_double_Matrix44(r)           # Matrix44() is the identity
    return r
end

@testset "imath deep" begin

# ── half ─────────────────────────────────────────────────────────────────────
@testset "half: the C API agrees with Float16 bit for bit" begin
    for f in (0f0, 1f0, -2.5f0, 65504f0, 1f-7, 3.14159f0, 70000f0, -0f0, 6.1035156f-5)
        @test I.imath_float_to_half(f) == f16bits(f)
    end
    # half -> float: every one of the 65536 patterns, NaNs compared as NaN.
    ok = true
    for b in 0x0000:0xffff
        a = I.imath_half_to_float(b); e = Float32(reinterpret(Float16, b))
        ok &= (isnan(a) && isnan(e)) || a === e
    end
    @test ok
    # The C++ values: half(3.14159f) is 0x4248, back 3.140625.
    @test I.imath_half_to_float(I.imath_float_to_half(3.14159f0)) == 3.140625f0
end

@testset "half: a record of one UInt16, by value in and out" begin
    @test sizeof(I.half) == 2 && fieldtypes(I.half) == (UInt16,)
    # It is a struct, not Julia's Float16: a Float16 is not taken where a half is.
    @test !hasmethod(I.printBits, Tuple{Vector{UInt8}, Float16})
    h = Ref(I.half())
    I.Imath_3_2_half_half(h, 1.5f0)                    # half(float)
    @test h[]._h == f16bits(1.5)
    @test I.Imath_3_2_half_bits(h) == f16bits(1.5)
    @test I.Imath_3_2_half_operator_float(h) == 1.5f0  # operator float() const
    @test I.Imath_3_2_half_operatorminus(h) == I.half(f16bits(-1.5))   # half by value out
    I.Imath_3_2_half_operatorplusassign(h, I.half(f16bits(2.25)))       # half by value in
    @test h[]._h == f16bits(3.75)
    @test I.Imath_3_2_half_posInf()._h == 0x7c00
    @test I.Imath_3_2_half_isNan(Ref(I.Imath_3_2_half_qNan()))
    # printBits(char c[19], half): a fixed array parameter, filled by C++.
    buf = zeros(UInt8, 19)
    I.printBits(buf, I.half(0x3c00))
    @test String(buf[1:18]) == "0 01111 0000000000"
    # A Julia array of half is a Float16 array in memory.
    hs = [I.half(f16bits(x)) for x in (1, 2, 3)]
    @test reinterpret(Float16, reinterpret(UInt16, hs)) == Float16[1, 2, 3]
end

@testset "half inside records: Vec3<half>, Color4<half>" begin
    @test sizeof(I.Vec3_Imath_3_2_half) == 6               # C++: sizeof(V3h) == 6
    @test sizeof(I.Color4_Imath_3_2_half) == 8             # C++: sizeof(C4h) == 8
    a = Ref(I.Vec3_Imath_3_2_half(I.half(f16bits(1)), I.half(f16bits(2)), I.half(f16bits(3))))
    s = I.Imath_3_2_Vec3_Imath_3_2_half_operatorplus(a, a)
    @test (s.x._h, s.y._h, s.z._h) == (f16bits(2), f16bits(4), f16bits(6))
    @test I.Imath_3_2_Vec3_Imath_3_2_half_operatorxor(a, a)._h == f16bits(14)   # dot, a half by value
end

@testset "default arguments: half(FromBitsTag, uint16_t) has none" begin
    # half.h declares `constexpr half(FromBitsTag, uint16_t bits)` with no
    # default. At 445401be the wrapper also offered a (this, tag) form that ran
    # half(float(tag)) (GENERATOR-default-arg-conversion.md); fixed in
    # RepliBuild.jl ee825331 (a shorter row is kept only when it calls its own
    # member). C++ has no half(FromBitsTag), so neither does the wrapper:
    h = Ref(I.half())
    @test_throws MethodError I.Imath_3_2_half_half(h, 3)
    @test !hasmethod(I.Imath_3_2_half_half, Tuple{Base.RefValue{I.half}, I.FromBitsTag})
    # The two-argument form takes the bits as they are: half(FromBits, 0x3c00)
    # is 1.0 in C++.
    I.Imath_3_2_half_half(h, I.FromBits, 0x3c00)
    @test h[]._h == 0x3c00
end

# ── layouts against C++ (sizeof / offsetof from the reference program) ──────
@testset "class template layouts" begin
    for (T, sz) in ((I.Vec2_short, 4), (I.Vec2_int, 8), (I.Vec2_long, 16), (I.Vec2_float, 8),
                    (I.Vec2_double, 16), (I.Vec3_float, 12), (I.Vec3_double, 24), (I.Vec4_float, 16),
                    (I.Vec4_double, 32), (I.Matrix33_float, 36), (I.Matrix33_double, 72),
                    (I.Matrix44_float, 64), (I.Matrix44_double, 128), (I.Quat_float, 16),
                    (I.Quat_double, 32), (I.Box_Imath_3_2_Vec3_float, 24), (I.Box_Imath_3_2_Vec3_double, 48),
                    (I.Color3_float, 12), (I.Color4_float, 16), (I.Line3_float, 24), (I.Line3_double, 48),
                    (I.Plane3_float, 16), (I.Plane3_double, 32), (I.Frustum_float, 40), (I.Frustum_double, 64),
                    (I.Rand32, 8))
        @test sizeof(T) == sz
    end
    @test fieldoffset(I.Quat_double, 2) == 8                 # offsetof(Quatd, v)
    @test fieldoffset(I.Box_Imath_3_2_Vec3_double, 2) == 24  # offsetof(Box3d, max)
    @test fieldoffset(I.Line3_double, 2) == 24               # offsetof(Line3d, dir)
    @test fieldoffset(I.Plane3_double, 2) == 24              # offsetof(Plane3d, distance)
end

@testset "T x[4][4]: Matrix44<double>" begin
    # A two-dimensional member array is one flat NTuple, row-major as C++ has it.
    @test fieldtypes(I.Matrix44_double) == (NTuple{16, Float64},)
    @test fieldoffset(I.Matrix44_double, 1) + 8 * (2 * 4 + 3) == 88   # &m.x[2][3]: 88 in C++
    m = identity44()
    @test m[].x == ntuple(i -> i in (1, 6, 11, 16) ? 1.0 : 0.0, 16)
    I.Imath_3_2_Matrix44_double_translate_double(m, Ref(V3(1, 2, 3)))
    @test (m44(m[], 3, 0), m44(m[], 3, 1), m44(m[], 3, 2)) == (1.0, 2.0, 3.0)
    # operator[](int) returns T*, the row.
    row = I.Imath_3_2_Matrix44_double_operatorindex(m, 3)
    @test row isa Ptr{Cdouble}
    @test unsafe_load(row, 2) == 2.0
    unsafe_store!(row, 7.0, 1)                         # writes through to the matrix
    @test m44(m[], 3, 0) == 7.0
end

# ── class template members ───────────────────────────────────────────────────
@testset "members a [types] templates entry instantiated" begin
    # Constructors of specializations the library uses are bound (forced unit).
    v = Ref(I.Vec3_double())
    I.Imath_3_2_Vec3_double_Vec3(v, 1.0, 2.0, 3.0)
    @test v[] == V3(1, 2, 3)
    # Everything else [types] templates instantiated was hidden under
    # `visibility = "hidden"` at 445401be (GENERATOR-template-members-hidden.md);
    # fixed in RepliBuild.jl 2cba1214 (the members are exported).
    @test isdefined(I, :Imath_3_2_Vec3_double_length2)
    @test isdefined(I, :Imath_3_2_Matrix44_double_transpose)
    @test isdefined(I, :Imath_3_2_Quat_double_Quat)       # Quat<double>() itself
    @test isdefined(I, :Imath_3_2_Line3_double_distanceTo)
end

@testset "operators (instantiated members and a free template)" begin
    u = Ref(V3(1, 2, 3)); w = Ref(V3(4, 5, 6))
    @test I.Imath_3_2_Vec3_double_operatorxor(u, w) == 32.0                  # dot: C++ 32
    @test I.Imath_3_2_Vec3_double_operatormod(u, w) == V3(-3, 6, -3)         # cross
    @test I.Imath_3_2_Vec3_double_operatorplus(u, w) == V3(5, 7, 9)
    @test I.Imath_3_2_Vec3_double_operatorminus(u) == V3(-1, -2, -3)        # unary minus
    @test I.Imath_3_2_Vec3_double_operatorassignassign_double(u, Ref(V3(1, 2, 3)))  # operator==<double>
    @test !I.Imath_3_2_Vec3_double_operatorassignassign_double(u, w)
    p = I.Imath_3_2_Vec3_double_operatorindex(u, 1)                           # T& -> Ptr{Cdouble}
    @test unsafe_load(p) == 2.0
    unsafe_store!(p, 20.0)
    @test u[].y == 20.0
    @test I.Imath_3_2_operatormul_double(2.0, Ref(V3(1, 2, 3))) == V3(2, 4, 6)  # free operator*
    m = identity44(); I.Imath_3_2_Matrix44_double_setEulerAngles_double(m, Ref(V3(0.1, 0.2, 0.3)))
    p2 = Ref(I.Imath_3_2_Matrix44_double_operatormul(m, Ref(I.Imath_3_2_Matrix44_double_inverse(m))))
    @test all(isapprox(m44(p2[], i, j), i == j ? 1.0 : 0.0; atol = 1e-12) for i in 0:3, j in 0:3)
end

@testset "member function templates with enable_if (Tn mangling)" begin
    # length<double>() and normalized<double>() are instantiated and callable.
    # At 445401be they were named by their mangled symbols
    # (GENERATOR-tn-mangled-template-name.md); fixed in RepliBuild.jl 14073c23:
    # named as C++ spells them, `length<double, 0>`.
    @test isdefined(I, :Imath_3_2_Vec3_double_length_double_0)
    @test !isdefined(I, Symbol("_ZNK9Imath_3_24Vec3IdE6lengthIdTnNSt9enable_ifIXsr13is_float_likeIT_EE5valueEiE4typeELi0EEEdv"))
    len = I.Imath_3_2_Vec3_double_length_double_0
    @test len(Ref(V3(1, 2, 3))) == 3.7416573867739413                          # C++ value
    nrm = I.Imath_3_2_Vec3_double_normalized_double_0
    @test nrm(Ref(V3(1, 2, 3))) == V3(0.2672612419124244, 0.53452248382484879, 0.80178372573727319)
end

# ── exceptions ───────────────────────────────────────────────────────────────
@testset "exceptions: singular Matrix44" begin
    z = Ref(I.Matrix44_double()); I.Imath_3_2_Matrix44_double_Matrix44(z, 0.0)   # all zeros
    e = try I.Imath_3_2_Matrix44_double_inverse(z, true); nothing catch err; err end
    @test e isa CxxException
    @test occursin("Cannot invert singular matrix.", sprint(showerror, e))
    @test_throws CxxException I.Imath_3_2_Matrix44_double_gjInverse(z, true)
    # singExc = false: no throw, the identity comes back (C++: [0][0] == 1).
    @test m44(I.Imath_3_2_Matrix44_double_inverse(z, false), 0, 0) == 1.0
    # The next call is fine.
    @test I.Imath_3_2_Matrix44_double_determinant(identity44()) == 1.0
end

# ── long double ──────────────────────────────────────────────────────────────
@testset "long double by value is refused" begin
    e = try I.Imath_3_2_Math_long_double_sqrt(2.0); nothing catch err; err end
    @test e isa ErrorException && occursin("ABI Safety Trap", e.msg) && occursin("long double", e.msg)
    # At 445401be the refusal blamed a missing record layout and advised
    # -fstandalone-debug, which this recipe already sets
    # (GENERATOR-long-double-trap-text.md); fixed in RepliBuild.jl ad464f47.
    @test !occursin("fstandalone-debug", e.msg)
end

# ── algorithms ───────────────────────────────────────────────────────────────
@testset "algorithms against C++" begin
    m = identity44()
    I.Imath_3_2_Matrix44_double_setEulerAngles_double(m, Ref(V3(0.1, 0.2, 0.3)))
    I.Imath_3_2_Matrix44_double_translate_double(m, Ref(V3(1, 2, 3)))
    rot = Ref(V3(0, 0, 0))
    I.Imath_3_2_extractEulerXYZ_double(m, rot)
    @test rot[] == V3(0.099999999999999992, 0.20000000000000001, 0.29999999999999999)   # C++
    @test I.Imath_3_2_Matrix44_double_determinant(m) == 1.0000000000000002              # C++
    S, H, R, T = (Ref(V3(0, 0, 0)) for _ in 1:4)
    @test I.Imath_3_2_extractSHRT_double(m, S, H, R, T, false)
    @test all(isapprox.((S[].x, S[].y, S[].z), 1.0; atol = 1e-12))
    @test isapprox(R[].x, 0.1; atol = 1e-12) && isapprox(R[].z, 0.3; atol = 1e-12)
    @test (T[].x, T[].y, T[].z) == (m44(m[], 3, 0), m44(m[], 3, 1), m44(m[], 3, 2))
    # jacobiEigenSolver<double>(Matrix33&, Vec3&, Matrix33&, double): exported by the library itself.
    A = Ref(I.Matrix33_double((4.0, 1.0, 0.0, 1.0, 3.0, 1.0, 0.0, 1.0, 2.0)))
    ev = Ref(V3(0, 0, 0)); Vm = Ref(I.Matrix33_double())
    I.Imath_3_2_jacobiEigenSolver_double(A, ev, Vm, 1e-12)
    @test isapprox(sort([ev[].x, ev[].y, ev[].z]), [1.26794919243112, 3.0, 4.73205080756888]; atol = 1e-12)
    # solveCubic<double>(a, b, c, d, T x[3]): x^3 - 6x^2 + 11x - 6.
    x = zeros(3)
    @test I.Imath_3_2_solveCubic_double(1.0, -6.0, 11.0, -6.0, x) == 3
    @test isapprox(sort(x), [1.0, 2.0, 3.0]; atol = 1e-12)
    @test I.Imath_3_2_hsv2rgb_d(Ref(V3(0.5, 1.0, 1.0))) == V3(0, 1, 1)   # Color3<double>, by value
    @test I.Imath_3_2_succf(1.0f0) == 1.00000012f0
    @test I.Imath_3_2_predd(1.0) == 0.99999999999999989
    q = Ref(I.Quat_double(1.0, V3(0, 0, 0)))
    I.Imath_3_2_Quat_double_setAxisAngle(q, Ref(V3(0, 0, 1)), 0.5)
    @test q[].r == 0.968912421710645 || isapprox(q[].r, 0.968912421710645; atol = 1e-15)
    @test isapprox(m44(I.Imath_3_2_Quat_double_toMatrix44(q), 0, 1), 0.479425538604203; atol = 1e-15)
    b = Ref(I.Box_Imath_3_2_Vec3_double(V3(0, 0, 0), V3(1, 2, 3)))
    I.Imath_3_2_Box_Imath_3_2_Vec3_double_extendBy(b, Ref(V3(-1, 5, 0)))
    @test b[].min == V3(-1, 0, 0) && b[].max == V3(1, 5, 3)
end

@testset "compiled callers" begin
    dot(a, b) = I.Imath_3_2_Vec3_double_operatorxor(Ref(a), Ref(b))
    @test dot(V3(1, 2, 3), V3(4, 5, 6)) == 32.0
    tohalf(x) = I.imath_float_to_half(x)
    @test tohalf(1.0f0) == 0x3c00
end

end
