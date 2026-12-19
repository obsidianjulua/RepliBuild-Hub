#!/usr/bin/env julia
# daqhats Hub package — deep test, no hardware
#
# Assumes the wrapper is built (test.jl builds and wraps; this only verifies).
#
# Nothing here opens a board: every call that would reach SPI or GPIO is made
# at an address the library refuses first. Each public mccNNN_ function that
# takes an address checks it before any I/O (`_check_addr`: in range, and
# opened), so every one of them is called here, through the wrapper, with
# buffers of the types its compiled signature names: once at address 0 with
# nothing open, once at address 8 (MAX_NUMBER_HATS). That runs the argument
# conversion of the whole board API. The list comes from the public headers
# in the checkout, not from the wrapper, so a function the wrapper lost is a
# failure.
#
# The library's own constructor tries the GPIO chip at load; where
# /dev/gpiochip0 is root-only it prints "gpio_init: could not open gpiochip".
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/daqhats/test_deep.jl

using Test
using RepliBuild   # the wrapper names RepliBuild.OpenEnums
import JSON

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Daqhats.jl")
const HEADERS = joinpath(PKG_DIR, ".replibuild_cache", "deps", "daqhats", "include")

if !isfile(WRAPPER)
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end
include(WRAPPER)
using .Daqhats

const BAD = Integer(RESULT_BAD_PARAMETER)

# Public functions whose first parameter is `uint8_t address`, from the headers.
function header_address_functions()
    names = String[]
    for h in sort(readdir(HEADERS))
        occursin(r"^mcc\d+\.h$", h) || continue
        # Declarations only: mcc172.h keeps `//int mcc172_test(...)` commented out.
        text = join(filter(l -> !startswith(lstrip(l), "//"), readlines(joinpath(HEADERS, h))), "\n")
        for m in eachmatch(r"\bint\s+(mcc\d+_\w+)\s*\(\s*uint8_t\s+address\b", text)
            push!(names, m.captures[1])
        end
    end
    sort!(unique!(names))
end

# The compiled signature of each, from the build's metadata.
const META = JSON.parsefile(joinpath(PKG_DIR, "julia", "compilation_metadata.json"))
const SIGS = Dict(String(f["name"]) => f for f in META["functions"])

const SCALARS = Dict(
    "UInt8" => UInt8, "UInt16" => UInt16, "UInt32" => UInt32, "UInt64" => UInt64,
    "Int8" => Int8, "Int16" => Int16, "Int32" => Int32, "Int64" => Int64,
    "Cint" => Cint, "Cuint" => Cuint, "Cchar" => Cchar, "Csize_t" => Csize_t,
    "Cdouble" => Cdouble, "Float64" => Float64, "Cfloat" => Cfloat, "Float32" => Float32,
    "Bool" => Bool,
)

# One argument of the declared type: a zeroed buffer for a pointer, zero for
# a number or an enum. Buffers are large enough for any of these calls.
function argument(p, keep)
    jt = String(p["julia_type"])
    if startswith(jt, "Ptr{")
        T = get(SCALARS, jt[5:end-1], UInt8)
        buf = zeros(T, 4096 ÷ sizeof(T))
        push!(keep, buf)
        return buf
    end
    T = get(SCALARS, jt, nothing)
    T === nothing && return 0          # an enum: the wrapper takes an integer
    T <: AbstractFloat ? zero(T) : zero(T)
end

const OPENERS = r"_(open|open_for_update|is_open)$"
# These return a channel count, which is 0 with no scan, not a result code.
const COUNTS = r"_a_in_scan_channel_count$"

@testset "daqhats deep" begin
    names = header_address_functions()

    @testset "every board function is wrapped" begin
        @test length(names) == 103
        for b in ("mcc118", "mcc128", "mcc134", "mcc152", "mcc172")
            @test count(startswith(b * "_"), names) >= 10
        end
        missing_ = [n for n in names if !isdefined(Daqhats, Symbol(n)) || !haskey(SIGS, n)]
        @test isempty(missing_)
    end

    @testset "every board function refuses an address it cannot use" begin
        called = 0
        for n in names
            occursin(OPENERS, n) && continue
            f = getfield(Daqhats, Symbol(n))
            sig = SIGS[n]
            params = sig["parameters"]
            @test String(params[1]["name"]) == "address"
            @test String(sig["return_type"]["julia_type"]) == "Cint"
            for address in (0, 8)
                keep = Any[]
                args = Any[address]
                for p in params[2:end]
                    push!(args, argument(p, keep))
                end
                r = GC.@preserve keep f(args...)
                want = occursin(COUNTS, n) ? 0 : BAD
                r == want || @info "unexpected" n address r
                @test r == want
            end
            called += 1
        end
        @test called == length(names) - count(n -> occursin(OPENERS, n), names)
        @test called == 93
    end

    @testset "open and is_open refuse address 8 without touching a device" begin
        for b in ("mcc118", "mcc128", "mcc134", "mcc152", "mcc172")
            @test getfield(Daqhats, Symbol(b * "_open"))(8) == BAD
            @test getfield(Daqhats, Symbol(b * "_is_open"))(8) == 0
            @test getfield(Daqhats, Symbol(b * "_is_open"))(0) == 0
        end
        @test mcc128_open_for_update(8) == BAD
        @test mcc172_open_for_update(8) == BAD
    end

    @testset "device info tables" begin
        a = unsafe_load(mcc118_info())
        @test (a.NUM_AI_CHANNELS, a.AI_MIN_CODE, a.AI_MAX_CODE) == (8, 0, 4095)
        @test (a.AI_MIN_RANGE, a.AI_MAX_RANGE) == (-10.0, 10.0)
        @test a.AI_MAX_VOLTAGE == 10.0 - 20.0 / 4096

        b = unsafe_load(mcc128_info())
        @test b.NUM_AI_MODES == 2 && b.NUM_AI_CHANNELS == (8, 4)
        @test (b.AI_MIN_CODE, b.AI_MAX_CODE, b.NUM_AI_RANGES) == (0, 65535, 4)
        gains = (1, 2, 5, 10)
        @test b.AI_MIN_RANGE == ntuple(i -> -10.0 / gains[i], 4)
        @test b.AI_MAX_RANGE == ntuple(i -> 10.0 / gains[i], 4)
        @test b.AI_MAX_VOLTAGE == ntuple(i -> (10.0 - 20.0 / (gains[i] * 65536)) / gains[i], 4)

        c = unsafe_load(mcc134_info())
        @test (c.NUM_AI_CHANNELS, c.AI_MIN_CODE, c.AI_MAX_CODE) == (4, -8388608, 8388607)
        @test (c.AI_MIN_RANGE, c.AI_MAX_RANGE) == (-0.078125, 0.078125)

        d = unsafe_load(mcc152_info())
        @test (d.NUM_DIO_CHANNELS, d.NUM_AO_CHANNELS, d.AO_MIN_CODE, d.AO_MAX_CODE) == (8, 2, 0, 4095)
        @test (d.AO_MIN_RANGE, d.AO_MAX_RANGE, d.AO_MIN_VOLTAGE) == (0.0, 5.0, 0.0)

        e = unsafe_load(mcc172_info())
        @test (e.NUM_AI_CHANNELS, e.AI_MIN_CODE, e.AI_MAX_CODE) == (2, -8388608, 8388607)
        @test (e.AI_MIN_RANGE, e.AI_MAX_RANGE) == (-5.0, 5.0)
        @test e.AI_MAX_VOLTAGE == 5.0 - 10.0 / 2^24

        # The pointer is the library's one table, not a copy.
        @test mcc172_info() == mcc172_info()
    end

    @testset "every result code has its message" begin
        msgs = Dict(
            RESULT_SUCCESS => "Success.",
            RESULT_BAD_PARAMETER => "An incorrect parameter was passed to the function.",
            RESULT_BUSY => "The device is busy.",
            RESULT_TIMEOUT => "There was a timeout accessing a resource.",
            RESULT_LOCK_TIMEOUT => "There was a timeout while obtaining a resource lock.",
            RESULT_INVALID_DEVICE => "The device at the specified address is not the correct type.",
            RESULT_RESOURCE_UNAVAIL => "A needed resource was not available.",
            RESULT_COMMS_FAILURE => "Could not communicate with the device.",
            RESULT_UNDEFINED => "An unknown error occurred.",
        )
        for (code, text) in msgs
            @test hat_error_message(code) == text
            @test unsafe_string(hat_error_message_ptr(code)) == text
        end
        @test Integer(RESULT_UNDEFINED) == -10
    end

    @testset "enums match the headers" begin
        @test Integer.((TRIG_RISING_EDGE, TRIG_FALLING_EDGE, TRIG_ACTIVE_HIGH, TRIG_ACTIVE_LOW)) == (0, 1, 2, 3)
        @test Integer.((SOURCE_LOCAL, SOURCE_MASTER, SOURCE_SLAVE)) == (0, 1, 2)
        @test Integer.((A_IN_MODE_SE, A_IN_MODE_DIFF)) == (0, 1)
        @test Integer.((A_IN_RANGE_BIP_10V, A_IN_RANGE_BIP_5V, A_IN_RANGE_BIP_2V, A_IN_RANGE_BIP_1V)) == (0, 1, 2, 3)
        @test Integer.((HAT_ID_ANY, HAT_ID_MCC_118, HAT_ID_MCC_118_BOOTLOADER,
                        HAT_ID_MCC_128, HAT_ID_MCC_134, HAT_ID_MCC_152, HAT_ID_MCC_172)) ==
              (0, 0x0142, 0x8142, 0x0146, 0x0143, 0x0144, 0x0145)
        @test Integer(TC_DISABLED) == 0xFF
        @test Integer.((DIO_DIRECTION, DIO_INT_MASK)) == (0, 6)
        # An open enum takes a value the header does not name.
        @test Integer(ResultCode(-42)) == -42
    end

    @testset "NIST ITS-90 thermocouple tables" begin
        # mV at 100 °C, NIST ITS-90; types in mcc134.h order J K T E R S B N.
        at100 = (5.269, 4.096, 4.279, 6.319, 0.647, 0.646, 0.033, 2.774)
        for (type, mv) in zip(0:7, at100)
            @test NISTCalcVoltage(type, 100.0) ≈ mv atol = 0.002
        end
        @test NISTCalcVoltage(1, 500.0) ≈ 20.644 atol = 0.002   # K
        @test NISTCalcVoltage(0, 500.0) ≈ 27.393 atol = 0.002   # J
        # Round trip through the inverse tables, type K, 0 to 1350 °C.
        for t in 0.0:50.0:1350.0
            @test NISTCalcTemperature(1, NISTCalcVoltage(1, t)) ≈ t atol = 0.06
        end
        # Below 0 °C daqhats' own nist.c tables drift (−3.586 mV at −100 °C
        # where NIST's table has −3.554; the round trip is 1.07 °C off there).
        # The same file compiled into a plain C program gives these numbers to
        # the last digit, so they are the library's, and are pinned as such.
        @test NISTCalcVoltage(1, -100.0) ≈ -3.586367 atol = 1e-6
        @test NISTCalcTemperature(1, NISTCalcVoltage(1, -100.0)) ≈ -101.0673 atol = 1e-4
    end

    @testset "many calls under collection" begin
        status = Ref{UInt16}(0)
        n = Ref{UInt32}(0)
        buf = zeros(Float64, 64)
        bad = 0
        for i in 1:20_000
            r = mcc172_a_in_scan_read(i % 9, status, -1, 0.0, buf, 64, n)
            bad += r == BAD
            i % 2000 == 0 && GC.gc(false)
        end
        @test bad == 20_000
        @test hat_list(HAT_ID_ANY, Vector{HatInfo}(undef, 8)) >= 0
    end
end
