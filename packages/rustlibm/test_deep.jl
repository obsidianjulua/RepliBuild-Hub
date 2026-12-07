#!/usr/bin/env julia
# rustlibm Hub package — deep integration test
#
# libm (the Rust crate) used from Julia through its generated module, and
# checked against Julia's own math. Builds and wraps the crate if that has not
# been done (cargo decides what is recompiled; the first run clones the pinned
# upstream commit). Nothing in the crate is `extern "C"`.
#
#   - all 114 exported functions are in the module, none refused, and beside
#     them the inline methods of the crate's `Libm<f32>` and `Libm<f64>` helpers
#   - every `f64` and `f32` function with a Julia equivalent, over a grid of
#     arguments, to a few units in the last place (the two are different
#     implementations of the same functions)
#   - the ten functions that return two values come back as Julia tuples:
#     rustc returns the pair in two registers, which plain `ccall` cannot
#     receive, so those ten go through generated thunks and the other 104 are
#     plain calls
#   - Bessel, gamma and error functions at known values
#   - the pinned checkout is unchanged by the build
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/rustlibm/test_deep.jl

using Test
using RepliBuild

const PKG_DIR = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const WRAPPER = joinpath(PKG_DIR, "julia", "Rustlibm.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    RepliBuild.build(TOML_PATH)
    RepliBuild.wrap(TOML_PATH)
end
const M = include(WRAPPER)
const MD = RepliBuild._read_json(joinpath(PKG_DIR, "julia", "compilation_metadata.json"))
# The 114 functions the library exports, and the ones it has no symbol for: the
# crate's `Libm<f32>` and `Libm<f64>` helper methods are `#[inline]`, so the
# build found them in the crate and had them compiled in.
const EXPORTED = [f for f in MD["functions"] if !haskey(f, "address")]
const INLINE = [f for f in MD["functions"] if haskey(f, "address")]
# `libm::math::sin::sin` is the function `sin`: the last segment is its name.
const FN = Dict(String(f["name"]) => f for f in EXPORTED)
tier(f) = M.FUNCTIONS[Symbol(f["name"])]

"Call `name` in the module."
call(name, args...) = getfield(M, Symbol(name))(args...)

"`a` and `b` agree to `ulps` units in the last place, or are the same special value."
function close_enough(a::T, b::T; ulps = 4) where {T<:AbstractFloat}
    (isnan(a) || isnan(b)) && return isnan(a) && isnan(b)
    (isinf(a) || isinf(b)) && return a == b
    return abs(a - b) <= ulps * max(eps(a), eps(b), floatmin(T))
end

@testset "libm (Rust), 114 functions through its generated module" begin
    @testset "the module" begin
        @test MD["language"] == "rust" && MD["crate"]["name"] == "libm"
        @test length(EXPORTED) == 114
        # Every function of the library is wrapped: none refused, none left as a stub.
        @test length(M.FUNCTIONS) == length(MD["functions"]) && isempty(M.UNSUPPORTED)
        @test all(name -> isdefined(M, Symbol(name)), keys(FN))
        # Optimized, the compiler proved that none of them can panic, so none needs the catching frame.
        @test MD["build"]["opt_level"] == 3 && all(f -> f["nounwind"], EXPORTED)
        @test !any(f -> tier(f) === :guarded, EXPORTED)
        # Ten return two values, as a pair of scalars in two registers. Those go
        # through generated thunks; the other 104 are plain calls.
        pairs = sort!([String(f["name"]) for f in EXPORTED if f["return"]["pass"] == "pair"])
        @test pairs == ["frexp", "frexpf", "lgamma_r", "lgammaf_r", "modf", "modff", "remquo", "remquof", "sincos", "sincosf"]
        @test FN["frexp"]["ir"]["return"]["type"] == "{ double, i32 }"
        @test FN["sincos"]["ir"]["return"]["type"] == "{ double, double }"
        @test sort!([String(f["name"]) for f in EXPORTED if tier(f) === :thunk]) == pairs
        @test count(f -> tier(f) === :ccall, EXPORTED) == 104
        # The pinned checkout was built as it is: nothing was written into it.
        clone = joinpath(PKG_DIR, ".replibuild_cache", "deps", "libm")
        @test isdir(clone) && isempty(read(`git -C $clone status --porcelain`, String))
    end

    # name => Julia's function, for every `f64` function with one equivalent.
    unary = Dict("acos" => acos, "acosh" => acosh, "asin" => asin, "asinh" => asinh, "atan" => atan, "atanh" => atanh,
                 "cbrt" => cbrt, "ceil" => ceil, "cos" => cos, "cosh" => cosh, "exp" => exp, "exp10" => exp10,
                 "exp2" => exp2, "expm1" => expm1, "fabs" => abs, "floor" => floor, "log" => log, "log10" => log10,
                 "log1p" => log1p, "log2" => log2, "rint" => x -> round(x, RoundNearest),
                 "round" => x -> round(x, RoundNearestTiesAway), "sin" => sin, "sinh" => sinh, "sqrt" => sqrt,
                 "tan" => tan, "tanh" => tanh, "trunc" => trunc)
    binary = Dict("atan2" => atan, "copysign" => copysign, "fdim" => (x, y) -> x > y ? x - y : zero(x),
                  "fmax" => max, "fmin" => min, "fmod" => rem, "hypot" => hypot, "pow" => ^,
                  "remainder" => (x, y) -> rem(x, y, RoundNearest), "nextafter" => (x, y) -> x == y ? y : (y > x ? nextfloat(x) : prevfloat(x)))
    domain(f, x) = try
        f(x)
        true
    catch
        false
    end
    grid = [-7.5, -2.0, -1.0, -0.75, -0.25, 0.0, 1.0e-9, 0.1, 0.5, 0.75, 1.0, 1.5, 2.0, 3.25, 10.0, 37.5]

    @testset "f64, one argument, against Julia" begin
        checked = 0
        for name in sort!(collect(keys(unary))), x in grid
            domain(unary[name], x) || continue           # Julia throws outside the domain; libm returns NaN
            got = call(name, x)
            want = Float64(unary[name](x))
            @test (name, x, got, close_enough(got, want)) == (name, x, got, true)
            checked += 1
        end
        @test checked > 350
        # Outside the domain libm answers NaN where Julia raises.
        @test isnan(call("sqrt", -1.0)) && isnan(call("log", -1.0)) && isnan(call("acos", 2.0))
    end

    @testset "f32, one argument, against Julia" begin
        checked = 0
        for name in sort!(collect(keys(unary))), x in Float32.(grid)
            haskey(FN, name * "f") || continue
            domain(unary[name], x) || continue
            got = call(name * "f", x)
            want = Float32(unary[name](x))
            @test (name * "f", x, got, close_enough(got, want)) == (name * "f", x, got, true)
            checked += 1
        end
        @test checked > 350
    end

    @testset "two arguments, against Julia" begin
        checked = 0
        points = [(3.0, 4.0), (-2.5, 0.75), (7.25, -2.0), (0.5, 0.5), (1.0, 3.0), (10.0, 0.3), (-1.5, -0.25)]
        for name in sort!(collect(keys(binary))), (x, y) in points
            (name == "pow" && x < 0 && !isinteger(y)) && continue
            got = call(name, x, y)
            want = Float64(binary[name](x, y))
            @test (name, x, y, got, close_enough(got, want)) == (name, x, y, got, true)
            got32 = call(name * "f", Float32(x), Float32(y))
            want32 = Float32(binary[name](Float32(x), Float32(y)))
            @test (name * "f", x, y, got32, close_enough(got32, want32)) == (name * "f", x, y, got32, true)
            checked += 2
        end
        @test checked > 100
    end

    @testset "two values back, in two registers" begin
        for x in (8.0, 0.15625, -3.5, 1.0e300, 5.0e-324, 0.0)
            @test call("frexp", x) == frexp(x)
            @test call("modf", x) == modf(x)
        end
        for x in (8.0f0, 0.15625f0, -3.5f0)
            @test call("frexpf", x) == frexp(x)
            @test call("modff", x) == modf(x)
        end
        for x in grid
            (s, c) = call("sincos", x)
            @test close_enough(s, sin(x)) && close_enough(c, cos(x))
            # This release's `sincosf` is less exact than its own `sinf` and
            # `cosf`: 6 and 12 units in the last place at 1.5 and 3.25, where
            # those two agree with Julia to the bit. The thunk returns what
            # the crate computes.
            (sf, cf) = call("sincosf", Float32(x))
            @test close_enough(sf, sin(Float32(x)); ulps = 16) && close_enough(cf, cos(Float32(x)); ulps = 16)
            @test close_enough(call("sinf", Float32(x)), sin(Float32(x))) &&
                  close_enough(call("cosf", Float32(x)), cos(Float32(x)))
        end
        # remquo: the IEEE remainder, and the low bits of the quotient with its sign.
        for (x, y) in ((10.0, 3.0), (-10.0, 3.0), (7.5, 2.0), (1.0, 0.3))
            (r, q) = call("remquo", x, y)
            @test close_enough(r, rem(x, y, RoundNearest))
            @test q == Int32(round(x / y, RoundNearest))
            (rf, qf) = call("remquof", Float32(x), Float32(y))
            @test close_enough(rf, rem(Float32(x), Float32(y), RoundNearest)) && qf == q
        end
        # lgamma_r: log|Γ(x)| and the sign of Γ(x).
        @test call("lgamma_r", 0.5) == (call("lgamma", 0.5), Int32(1))
        @test close_enough(call("lgamma_r", 0.5)[1], log(sqrt(pi)))
        @test call("lgamma_r", -0.5)[2] == -1
        @test close_enough(call("lgamma_r", -0.5)[1], log(2 * sqrt(pi)))
        @test call("lgammaf_r", -0.5f0)[2] == -1
    end

    @testset "the rest, at known values" begin
        @test call("tgamma", 5.0) == 24.0 && call("tgammaf", 5.0f0) == 24.0f0
        @test close_enough(call("erf", 1.0), 0.8427007929497149)
        @test close_enough(call("erfc", 1.0), 0.15729920705028513)
        @test close_enough(call("erff", 1.0f0), 0.8427008f0) && close_enough(call("erfcf", 1.0f0), 0.1572992f0)
        @test call("fma", 2.0, 3.0, 4.0) == 10.0 && call("fmaf", 2.0f0, 3.0f0, 4.0f0) == 10.0f0
        @test call("fma", 0.1, 10.0, -1.0) == fma(0.1, 10.0, -1.0)      # one rounding, not two
        @test call("ilogb", 8.0) == 3 && call("ilogbf", 0.25f0) == -2
        @test call("ldexp", 0.75, Int32(4)) == 12.0 && call("scalbn", 0.75, Int32(-2)) == 0.1875
        @test call("ldexpf", 0.75f0, Int32(4)) == 12.0f0 && call("scalbnf", 0.75f0, Int32(-2)) == 0.1875f0
        # Bessel functions of the first and second kind.
        @test call("j0", 0.0) == 1.0 && call("j1", 0.0) == 0.0
        @test close_enough(call("j0", 1.0), 0.7651976865579666)
        @test close_enough(call("j1", 1.0), 0.44005058574493355)
        @test close_enough(call("jn", Int32(2), 1.0), 0.1149034849319005)
        @test close_enough(call("y0", 1.0), 0.08825696421567697)
        @test close_enough(call("y1", 1.0), -0.7812128213002887)
        @test close_enough(call("yn", Int32(2), 1.0), -1.6506826068162546)
        @test close_enough(call("j0f", 1.0f0), 0.7651977f0) && close_enough(call("jnf", Int32(2), 1.0f0), 0.11490349f0)
        @test call("j1f", 0.0f0) == 0.0f0 && close_enough(call("y0f", 1.0f0), 0.08825696f0)
        @test close_enough(call("y1f", 1.0f0), -0.7812128f0) && close_enough(call("ynf", Int32(2), 1.0f0), -1.6506826f0)
        @test close_enough(call("lgammaf", 0.5f0), Float32(log(sqrt(pi))))
    end

    @testset "every function was called" begin
        called = Set{String}()
        for name in keys(unary)
            push!(called, name)
            haskey(FN, name * "f") && push!(called, name * "f")
        end
        for name in keys(binary)
            push!(called, name, name * "f")
        end
        union!(called, ["frexp", "frexpf", "modf", "modff", "sincos", "sincosf", "remquo", "remquof", "lgamma_r",
                        "lgammaf_r", "lgamma", "lgammaf", "tgamma", "tgammaf", "erf", "erfc", "erff", "erfcf", "fma",
                        "fmaf", "ilogb", "ilogbf", "ldexp", "ldexpf", "scalbn", "scalbnf", "j0", "j1", "jn", "y0",
                        "y1", "yn", "j0f", "j1f", "jnf", "y0f", "y1f", "ynf"])
        @test sort!(collect(setdiff(keys(FN), called))) == String[]
        @test length(FN) == 114
    end

    @testset "Julia values in, Julia values out" begin
        # Any real number goes in; the Rust type decides what it becomes.
        @test M.sin(1) == M.sin(1.0) && M.sinf(1) isa Float32 && M.pow(2, 10) == 1024.0
        @test M.jn(2, 1) == M.jn(Int32(2), 1.0) && M.ldexp(0.75, 4) == 12.0
        # A value the Rust type cannot hold is refused before the call, not truncated.
        @test_throws InexactError M.jn(2^40, 1.0)
        @test_throws MethodError M.sin("1.0")
        # Two values come back as a tuple of the two Rust types.
        @test M.frexp(8.0) isa Tuple{Float64,Int32} && M.sincosf(0.5f0) isa Tuple{Float32,Float32}
    end
    @testset "functions the library has no symbol for" begin
        # `Libm<f32>` and `Libm<f64>` are the crate's helper types: every method
        # is `#[inline]` and has no symbol. The build found them in the crate.
        @test length(INLINE) == MD["instances"]["inline"] >= 100
        @test all(f -> f["instance"] == "inline" && f["refusal"] === nothing, INLINE)
        helper(f) = startswith(f["path"], "<libm::libm_helper::Libm<f32>>::") ||
                    startswith(f["path"], "<libm::libm_helper::Libm<f64>>::")
        @test count(helper, INLINE) == 114
        # ...and two public comparison helpers the crate hides from its documentation.
        @test sort!([f["path"] for f in INLINE if !helper(f)]) == ["libm::_eq", "libm::_eqf"]
        # Each is the same function as the exported one of its name.
        @test M.Libm_f64_sqrt(2.0) == M.sqrt(2.0) && M.Libm_f32_sqrt(2.0f0) == M.sqrtf(2.0f0)
        @test M.Libm_f64_hypot(3.0, 4.0) == 5.0 && M.Libm_f32_hypot(3.0f0, 4.0f0) == 5.0f0
        @test M.Libm_f64_sincos(1.0) == M.sincos(1.0) && M.Libm_f64_frexp(8.0) == M.frexp(8.0)
        for x in (0.1, 1.0, 2.5, 10.0)
            @test M.Libm_f64_exp(x) == M.exp(x) && M.Libm_f64_log(x) == M.log(x) && M.Libm_f64_atan(x) == M.atan(x)
        end
    end
end
