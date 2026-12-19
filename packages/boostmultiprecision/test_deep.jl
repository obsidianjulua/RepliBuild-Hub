#!/usr/bin/env julia
# boostmultiprecision Hub package — deep behaviour test
#
# Assumes the wrapper is already built (test.jl builds and wraps; this only
# verifies). Boost.Multiprecision was picked to break the pipeline; this file
# pushes each target mechanism and asserts what happens today:
#
#   * making a value: no number<> constructor is callable, so a value is the
#     wrapper's zero form plus assign<double> (see "Making a value")
#   * large inline-storage records by value through thunks: int256_t (48 B,
#     align 16), cpp_bin_float_50 (64 B), cpp_dec_float_50 (56 B)
#   * numeric correctness against Julia BigInt / BigFloat: 2^200, 50!,
#     sqrt(2) to 50 digits, read from the records' own bytes
#   * __int128 / unsigned __int128, by value and by reference
#   * long double: by value (trap: the engine ledger's entry) and by pointer
#   * __float128: by value (trap) and by pointer
#   * expression templates (et_on) against et_off
#   * C++ exceptions thrown through (std::overflow_error, std::range_error)
#   * std::string I/O, comparison, compound assignment: not wrappable today
#
# What the wrapper cannot do is @test_broken, with the report beside this
# file that explains it. A @test_broken that starts passing means the engine
# fixed it: change it to @test.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/boostmultiprecision/test_deep.jl

using Test

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Boostmultiprecision.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    using RepliBuild
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end

include(WRAPPER)
import RepliBuild

const B = Boostmultiprecision
const CxxException = RepliBuild.JITManager.CxxException
const NAMES = String.(filter(n -> !startswith(string(n), "#"), names(B; all = true)))

# ── The number<> types and their member functions ───────────────────────────
# Members keep the wrapper's long names (renaming them collapses them:
# GENERATOR-rename-members-collapse.md), so they are looked up by the type's
# token in the name.
const MP = "boost_multiprecision_"
const TOK = Dict(
    :cpp_int  => "cpp_int_backend_0ul_0ul_$(MP)cpp_integer_type1_$(MP)cpp_int_check_type0_std_allocator_unsigned_long_long_$(MP)expression_template_option1",
    :int128   => "cpp_int_backend_128ul_128ul_$(MP)cpp_integer_type1_$(MP)cpp_int_check_type0_void_$(MP)expression_template_option0",
    :uint128  => "cpp_int_backend_128ul_128ul_$(MP)cpp_integer_type0_$(MP)cpp_int_check_type0_void_$(MP)expression_template_option0",
    :int256   => "cpp_int_backend_256ul_256ul_$(MP)cpp_integer_type1_$(MP)cpp_int_check_type0_void_$(MP)expression_template_option0",
    :checked  => "cpp_int_backend_128ul_128ul_$(MP)cpp_integer_type1_$(MP)cpp_int_check_type1_void_$(MP)expression_template_option0",
    :bin50    => "cpp_bin_float_50u_$(MP)backends_digit_base_type10_void_int_0_0_$(MP)expression_template_option0",
    :quad     => "cpp_bin_float_113u_$(MP)backends_digit_base_type2_void_short_shortminus16382_short16383_$(MP)expression_template_option0",
    :dec50_on => "cpp_dec_float_50u_int_void_$(MP)expression_template_option1",
    :dec50    => "cpp_dec_float_50u_int_void_$(MP)expression_template_option0",
    :f128     => "float128_backend_$(MP)expression_template_option0",
)
member(k::Symbol, what::String) = getfield(B, Symbol("$(MP)number_$(MP)backends_$(TOK[k])_$(what)"))

# The Julia struct of each type: the `Ref{…}` the renamed free functions take.
# Since number<> has constructors (RepliBuild.jl c09b2ce5) a parameter is a
# Union of that `Ref{…}` and the type's Managed (and, for cpp_int, Owned)
# forms; the struct is the one in `Ref{…}` itself.
function wtype(k::Symbol)
    for m in methods(B.mp_add)
        refs = [U for U in Base.uniontypes(m.sig.parameters[2]) if U isa DataType && U.name.wrapper === Ref]
        isempty(refs) && continue
        E = only(refs).parameters[1]
        s = lowercase(replace(string(nameof(E)), "_" => ""))
        occursin(lowercase(replace(TOK[k], "_" => "")), s) && return E
    end
    error("no struct for $k")
end

# ── Making a value ───────────────────────────────────────────────────────────
# At 445401be every number<> constructor was skipped by the build
# (GENERATOR-enum-template-arg-ctor.md, fixed in c09b2ce5) and
# numeric_limits<T>::max() was dropped (fixed in 07b81548). number<>'s
# constructors from a value are constructor templates no key names, so a value
# is still made as the struct's zero form and `assign<V>`, which overwrites every field of these
# fixed-storage backends (checked against C++'s own bytes, FINDINGS.md).
# cpp_int (heap limbs, an allocator) is not made this way: its zero form is
# a null limb pointer flagged as heap storage.
function make(k::Symbol, x::Float64)
    r = Ref(wtype(k)())
    member(k, "assign_double")(r, Ref(x))
    return r
end
todouble(k, r) = member(k, "convert_to_double")(r)

# ── Reading the records' own bytes (layouts read off C++, FINDINGS.md) ───────
# At f08cb03e this fails for every record the wrapper declares
# `@over_aligned … 16` (int256_t, the cpp_bin_float_50 mantissa): Base's
# reinterpret of an array of one hits the runtime's `cconvert` method and finds
# no `unsafe_convert(Ptr{UInt8}, ::Checked)`. GENERATOR-overaligned-array-cconvert.md.
# The assertions that read such bytes are @test_broken; the same values are
# checked through the library's own str() (restored 2026-12-13).
bytes(x) = collect(reinterpret(UInt8, [x]))
u64(b, off) = reinterpret(UInt64, b[off+1:off+8])[1]
u16(b, off) = reinterpret(UInt16, b[off+1:off+2])[1]
# cpp_int_backend with inline limbs: limbs from 0, limb count (uint16) at
# `cnt`, sign (bool) at cnt + 2.
function limbs_int(b, cnt)
    n = Int(u16(b, cnt))
    v = sum(big(u64(b, 8i)) << (64i) for i in 0:n-1; init = big(0))
    return b[cnt+3] != 0 ? -v : v
end
int256_value(r) = limbs_int(bytes(r[]), 32)
int128_value(r) = (b = bytes(r[]); v = big(reinterpret(UInt128, b[1:16])[1]); b[17] != 0 ? -v : v)
# cpp_bin_float<D>: mantissa (a cpp_int_backend of `bits` bits) × 2^(exponent - bits + 1).
# 168 bits: inline limbs (48 bytes); 113 bits: one unsigned __int128 (16 bytes).
function binfloat_value(r, bits)
    be = r[].m_backend
    mb = bytes(be.m_data)
    mant = length(mb) == 16 ? big(reinterpret(UInt128, mb)[1]) : limbs_int(mb, 32)
    return setprecision(BigFloat, bits + 8) do
        (be.m_sign ? -1 : 1) * BigFloat(mant) * BigFloat(2)^(Int(be.m_exponent) - bits + 1)
    end
end
# cpp_dec_float<50>: base-1e8 digits, data[0] holds the integer part, × 10^exp.
function decfloat_value(r)
    be = r[].m_backend
    d = collect(reinterpret(UInt32, bytes(be.data)))
    return setprecision(BigFloat, 400) do
        v = sum(BigFloat(d[i]) * BigFloat(10)^(-8 * (i - 1)) for i in eachindex(d))
        (be.neg ? -1 : 1) * v * BigFloat(10)^Int(be.exp)
    end
end
# IEEE binary128, from float128_backend's 16 bytes.
function binary128_value(r)
    u = reinterpret(UInt128, bytes(r[].m_backend.m_value))[1]
    s = (u >> 127) % Bool; e = Int((u >> 112) & 0x7fff); f = u & ((UInt128(1) << 112) - 1)
    return setprecision(BigFloat, 120) do
        (s ? -1 : 1) * (BigFloat(1) + BigFloat(f) / BigFloat(2)^112) * BigFloat(2)^(e - 16383)
    end
end
binary128_bytes(x::Float64) = let u = reinterpret(UInt64, x)
    s = UInt128(u >> 63); e = Int((u >> 52) & 0x7ff); f = UInt128(u & ((UInt64(1) << 52) - 1))
    reinterpret(UInt8, [(s << 127) | (UInt128(e - 1023 + 16383) << 112) | (f << 60)])
end
# x87 80-bit extended in a 16-byte slot (what `long double` is here).
x87_bytes(x::Float64) = let u = reinterpret(UInt64, x)
    s = UInt16(u >> 63); e = Int((u >> 52) & 0x7ff); f = u & ((UInt64(1) << 52) - 1)
    m = (UInt64(1) << 63) | (f << 11)
    vcat(reinterpret(UInt8, [m]), reinterpret(UInt8, [(s << 15) | UInt16(e - 1023 + 16383)]), zeros(UInt8, 6))
end

const SQRT2_50 = "1.4142135623730950488016887242096980785696718753769"
digits50(x::BigFloat) = (s = string(x); s[1:min(end, 51)])
trap_text(f, args...) = try f(args...); "" catch e; sprint(showerror, e) end

@testset "boostmultiprecision deep" begin

@testset "Records: sizes as C++ has them" begin
    # sizeof/alignof from a C++ program against the same headers (FINDINGS.md).
    for (k, sz) in ((:int128, 32), (:uint128, 16), (:int256, 48), (:checked, 32),
                    (:bin50, 64), (:quad, 32), (:dec50_on, 56), (:dec50, 56), (:f128, 16))
        @test sizeof(wtype(k)) == sz
    end
    # C++ aligns all but cpp_dec_float to 16 (an unsigned __int128 in the
    # limb union); the Julia structs are byte blobs of alignment 1. Every
    # call goes through a thunk, which copies, so no call here depends on it.
    @test Base.datatype_alignment(wtype(:int256)) < 16
end

@testset "Making a value" begin
    # No constructor at 445401be (GENERATOR-enum-template-arg-ctor.md); bound
    # since RepliBuild.jl c09b2ce5.
    ctor = filter(n -> startswith(n, "$(MP)number_") && endswith(n, "_number") &&
                       !occursin("_destroy_number", n), NAMES)   # cpp_int's destructor is there
    @test !isempty(ctor)
    # number() by new, held by its Managed type: zero, as C++'s number() is.
    for k in (:int256, :bin50, :dec50)
        m = getfield(B, Symbol("Managed", nameof(wtype(k))))()
        @test member(k, "is_zero")(m) == true
    end
    # numeric_limits<T>::max(): dropped at 445401be
    # (packages/spdlog/GENERATOR-instantiate-std-function-template-dropped.md),
    # bound since RepliBuild.jl 07b81548.
    @test any(n -> startswith(n, "std_numeric_limits"), NAMES)
    for (k, x) in ((:int128, -7.0), (:uint128, 9.0), (:int256, -5.0), (:bin50, 0.5),
                   (:quad, 1.5), (:dec50, 2.25), (:dec50_on, 2.25), (:f128, -3.0))
        @test todouble(k, make(k, x)) == x
    end
    # The bytes match C++'s for the same value (dumped by a C++ program).
    @test_broken bytes(make(:int256, -5.0)[])[1:35] ==
          vcat(0x05, zeros(UInt8, 31), 0x01, 0x00, 0x01)
    @test bytes(make(:int128, -7.0)[])[1:17] == vcat(0x07, zeros(UInt8, 15), 0x01)
    @test member(:int256, "sign")(make(:int256, -5.0)) == -1
    @test member(:bin50, "is_zero")(make(:bin50, 0.0)) == true
end

@testset "Numeric correctness (int256_t, cpp_bin_float_50, cpp_dec_float_50)" begin
    two = make(:int256, 2.0)
    p = B.mp_pow(two, Ref(UInt32(200)))                 # number<…256…> by value, 48 bytes
    @test p isa wtype(:int256)
    @test_broken int256_value(Ref(p)) == big(2)^200
    @test todouble(:int256, Ref(p)) == 2.0^200
    f = make(:int256, 1.0)
    for i in 2:50
        f = Ref(B.mp_mul(f, make(:int256, Float64(i))))
    end
    @test_broken int256_value(f) == factorial(big(50))
    @test_broken int256_value(Ref(B.mp_sub(Ref(p), two))) == big(2)^200 - 2
    @test_broken int256_value(Ref(B.mp_div(Ref(p), make(:int256, 3.0)))) == div(big(2)^200, 3)

    s = B.mp_sqrt(make(:bin50, 2.0))
    @test_broken digits50(binfloat_value(Ref(s), 168)) == SQRT2_50
    @test_broken abs(binfloat_value(Ref(s), 168) - setprecision(() -> sqrt(BigFloat(2)), BigFloat, 168)) <
          BigFloat(2)^-160
    fb = B.factorial_bin50(UInt32(50))
    @test_broken abs(binfloat_value(Ref(fb), 168) / factorial(big(50)) - 1) < BigFloat(10)^-49
    @test todouble(:bin50, Ref(B.mp_exp(make(:bin50, 1.0)))) == exp(1.0)
    @test todouble(:bin50, Ref(B.mp_log(make(:bin50, 8.0)))) ≈ log(8.0)

    d = B.mp_sqrt(make(:dec50, 2.0))                    # et_off: a number
    @test digits50(decfloat_value(Ref(d))) == SQRT2_50
    fd = B.factorial_dec50(UInt32(50))
    @test abs(decfloat_value(Ref(fd)) / factorial(big(50)) - 1) < BigFloat(10)^-49

    q = B.mp_sqrt(make(:quad, 2.0))                     # 113-bit software quad
    @test abs(binfloat_value(Ref(q), 113) - setprecision(() -> sqrt(BigFloat(2)), BigFloat, 113)) <
          BigFloat(2)^-111
end

@testset "__int128 and unsigned __int128" begin
    # By value out (two registers), through a thunk.
    p = Ref(B.mp_pow(make(:int256, 2.0), Ref(UInt32(200))))
    @test member(:int256, "convert_to_int128")(p) === typemax(Int128)      # C++ saturates
    @test member(:int256, "convert_to_unsigned_int128")(p) === UInt128(0)   # C++ gives 0
    @test member(:int256, "convert_to_long_long")(p) == typemax(Int64)
    # By reference in (`const __int128&` is a Ref{Int128}).
    for v in (Int128(-170141183460469231731687303715884105727), Int128(1) << 100, Int128(-1))
        r = Ref(wtype(:int256)())
        member(:int256, "assign_int128")(r, Ref(v))
        @test member(:int256, "convert_to_int128")(r) === v
        @test_broken int256_value(r) == v
    end
    u = Ref(wtype(:uint128)())
    member(:uint128, "assign_unsigned_int128")(u, Ref(typemax(UInt128)))
    @test member(:uint128, "convert_to_unsigned_int128")(u) === typemax(UInt128)
    i = Ref(wtype(:int128)())
    member(:int128, "assign_int128")(i, Ref(typemin(Int128) + 1))
    @test int128_value(i) == big(typemin(Int128) + 1)
    @test member(:int128, "convert_to_int128")(i) === typemin(Int128) + 1
end

@testset "long double" begin
    # By value: an ABI trap on every tier (engine CLAUDE.md, Not Yet Built).
    for k in (:int256, :bin50, :quad, :dec50, :f128)
        msg = trap_text(member(k, "convert_to_long_double"), make(k, 2.0))
        @test occursin("ABI Safety Trap", msg) && occursin("long double", msg)
        @test_broken isempty(msg)
    end
    # By pointer it works: `const long double&` is a Ptr{Cvoid} to 16 bytes.
    for k in (:int256, :bin50, :quad, :dec50, :f128)
        buf = x87_bytes(2.5)
        r = make(k, 0.0)
        GC.@preserve buf member(k, "assign_long_double")(r, pointer(buf))
        @test todouble(k, r) == (k == :int256 ? 2.0 : 2.5)
    end
end

@testset "__float128" begin
    # By pointer: assign<__float128>(const __float128&) takes a Ptr{Cvoid}.
    buf = binary128_bytes(1.5)
    r = make(:f128, 0.0)
    GC.@preserve buf member(:f128, "assign_float128")(r, pointer(buf))
    @test todouble(:f128, r) == 1.5
    @test binary128_value(make(:f128, -3.0)) == -3
    # By value: every float128 operation returns number<float128_backend> by
    # value or __float128 itself. GENERATOR-float128-by-value.md.
    for (f, args) in ((B.mp_sqrt, (make(:f128, 2.0),)), (B.mp_add, (make(:f128, 1.0), make(:f128, 2.0))),
                      (member(:f128, "convert_to_float128"), (make(:f128, 2.0),)),
                      (B.boost_multiprecision_float128_procs_ldexp, (nothing, Cint(1))))
        msg = trap_text(f, args...)
        @test occursin("ABI Safety Trap", msg) && occursin("float128", msg)
        @test_broken isempty(msg)
    end
end

@testset "Expression templates: et_on against et_off" begin
    a = make(:dec50_on, 2.0)
    b = make(:dec50_on, 3.0)
    e = B.mp_add(a, b)
    # et_on: operator+ returns detail::expression<add_immediates, number, number>,
    # a record holding two references (the addresses of the Refs passed).
    @test occursin("expression", string(typeof(e)))
    @test sizeof(e) == 16
    eb = bytes(e)
    @test u64(eb, 0) == UInt64(pointer_from_objref(a)) && u64(eb, 8) == UInt64(pointer_from_objref(b))
    # Nothing in the wrapper reads an expression, and nothing converts it to
    # a number: number(const expression&) is a constructor template (no key
    # names one). An instantiated operator= from the expression type evaluates it.
    sq = B.mp_sqrt(a)                                   # expression<function, sqrt_funct, number>
    @test occursin("expression", string(typeof(sq)))
    dst = make(:dec50_on, 0.0)
    asg = getfield(B, Symbol(only(filter(n -> startswith(n, "$(MP)number_$(MP)backends_$(TOK[:dec50_on])_operatorassign_$(MP)detail_function"), NAMES))))
    sqr = Ref(sq)
    GC.@preserve a asg(dst, sqr)
    @test digits50(decfloat_value(dst)) == SQRT2_50
    # et_off: the same operations return the number itself.
    @test B.mp_add(make(:dec50, 2.0), make(:dec50, 3.0)) isa wtype(:dec50)
    @test todouble(:dec50, Ref(B.mp_add(make(:dec50, 2.0), make(:dec50, 3.0)))) == 5.0
    # numeric_limits<cpp_int>::max(): dropped at 445401be
    # (packages/spdlog/GENERATOR-instantiate-std-function-template-dropped.md),
    # bound since RepliBuild.jl 07b81548.
    @test any(n -> startswith(n, "std_numeric_limits") && occursin("cpp_int_backend_0ul", n), NAMES)
end

@testset "C++ exceptions thrown through" begin
    msg = try B.mp_div(make(:int256, 1.0), make(:int256, 0.0)); "" catch e
        @test e isa CxxException; sprint(showerror, e) end
    @test occursin("Integer Division by zero", msg)                  # std::overflow_error in C++
    n = make(:int256, -5.0)
    msg = try member(:int256, "convert_to_unsigned_int128")(n); "" catch e
        @test e isa CxxException; sprint(showerror, e) end
    @test occursin("negative value to an unsigned type", msg)       # std::range_error in C++
    big1 = Ref(wtype(:checked)())
    member(:checked, "assign_int128")(big1, Ref(typemax(Int128)))
    msg = try B.mp_mul(big1, big1); "" catch e
        @test e isa CxxException; sprint(showerror, e) end
    @test occursin("overflow", msg)
    # The library is usable after a throw.
    @test todouble(:int256, Ref(B.mp_add(make(:int256, 1.0), make(:int256, 2.0)))) == 3.0
end

@testset "Restored entries (2026-12-13): str, std::string, compare, compound assignment" begin
    STR = "convert_to_std_cxx11_basic_string_char_std_char_traits_char_std_allocator_char"
    ASTR = "assign_std_cxx11_basic_string_char_std_char_traits_char_std_allocator_char"
    str(k, r, digits = 0) = member(k, "str_abi_cxx11")(r, digits, 0)    # fmtflags 0: C++'s default
    # The numeric checks of "Numeric correctness", read through the library's
    # own str() (C++: number::str()).
    p = Ref(B.mp_pow(make(:int256, 2.0), Ref(UInt32(200))))
    @test str(:int256, p) == string(big(2)^200)
    @test member(:int256, STR)(p) == string(big(2)^200)
    f = make(:int256, 1.0)
    for i in 2:50
        f = Ref(B.mp_mul(f, make(:int256, Float64(i))))
    end
    @test str(:int256, f) == string(factorial(big(50)))
    @test str(:int256, Ref(B.mp_div(p, make(:int256, 3.0)))) == string(div(big(2)^200, 3))
    @test startswith(str(:bin50, Ref(B.mp_sqrt(make(:bin50, 2.0))), 50), SQRT2_50[1:50])
    @test startswith(str(:dec50, Ref(B.mp_sqrt(make(:dec50, 2.0))), 50), SQRT2_50[1:50])
    # assign<std::string>: a Julia String is taken; C++ parses it.
    r = make(:int256, 0.0)
    member(:int256, ASTR)(r, "-123456789012345678901234567890")
    @test str(:int256, r) == "-123456789012345678901234567890"
    @test_throws CxxException member(:int256, ASTR)(make(:int256, 0.0), "12x")     # std::runtime_error in C++
    # compare: -1, 0, 1 as C++ gives.
    @test (member(:int256, "compare")(make(:int256, 3.0), make(:int256, 5.0)),
           member(:int256, "compare")(make(:int256, 5.0), make(:int256, 5.0)),
           member(:int256, "compare")(make(:int256, 7.0), make(:int256, 5.0))) == (-1, 0, 1)
    # operator+= -= *= /= modify the left operand in place.
    a = make(:int256, 10.0)
    member(:int256, "operatorplusassign")(a, make(:int256, 5.0));  @test todouble(:int256, a) == 15.0
    member(:int256, "operatormulassign")(a, make(:int256, 4.0));   @test todouble(:int256, a) == 60.0
    member(:int256, "operatorminusassign")(a, make(:int256, 10.0)); @test todouble(:int256, a) == 50.0
    member(:int256, "operatordivassign")(a, make(:int256, 7.0));   @test todouble(:int256, a) == 7.0     # integer division
    q = make(:bin50, 1.0)
    member(:bin50, "operatordivassign")(q, make(:bin50, 3.0))
    @test startswith(str(:bin50, q, 20), "0.33333333333333333333")
end

@testset "Not wrappable today" begin
    # str(), convert_to<std::string> and assign<std::string> were refused as
    # "virtual" (cxx11 abi_tag) at 445401be
    # (packages/nlohmannjson/GENERATOR-instantiate-abi-tag.md, fixed in
    # ebbfda6b). compare and operator+= etc. were refused beside member
    # templates of the same name
    # (packages/eigen/GENERATOR-instantiate-overload-with-template.md, fixed in
    # 94cb5a33). All are restored to the recipe and tested in "Restored
    # entries" below.
    @test any(n -> occursin(TOK[:int256], n) && endswith(n, "_str_abi_cxx11"), NAMES)
    @test any(n -> occursin(TOK[:int256], n) && endswith(n, "_compare"), NAMES)
    # A void function spelled `enable_if<…, void>::type` was a trap at
    # 445401be ("returns `type` by value": GENERATOR-void-typedef-return.md);
    # fixed in RepliBuild.jl d8fe00b4. eval_convert_to(double*, backend)
    # writes 2.0, as C++ does.
    f = getfield(B, Symbol(only(filter(n -> startswith(n, "$(MP)backends_eval_convert_to_double_256ul"), NAMES))))
    out = Ref(0.0)
    msg = trap_text(f, out, Ref(make(:int256, 2.0)[].m_backend))
    @test isempty(msg)
    @test out[] == 2.0
end

end
