#!/usr/bin/env julia
# daqhats Hub package — test
#
# Builds (nothing to do when built and unchanged), wraps, and calls what the
# library answers without hardware. Every call that opens a HAT reaches for
# /dev/spidev0.* and the GPIO chip, so none is made here: address checks are
# made with an address past the last HAT (MAX_NUMBER_HATS is 8), which the
# library refuses before it touches a device.
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/daqhats/test.jl

using Test
using RepliBuild

const PKG_DIR = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")

RepliBuild.build(TOML_PATH)
RepliBuild.wrap(TOML_PATH)
include(joinpath(PKG_DIR, "julia", "Daqhats.jl"))
using .Daqhats

const NO_HAT = 8   # one past the last address

@testset "daqhats" begin
    @testset "one DIOConfigItem" begin
        # The C header defines it once; the wrapper has one type, and the
        # enumerators are its values.
        @test DIO_DIRECTION isa DIOConfigItem
        @test Integer(DIO_INT_MASK) == 6
        @test DIOConfigItem(3) === DIO_INPUT_INVERT
        @test Integer(HAT_ID_MCC_152) == 0x0144
        @test Integer(HAT_ID_MCC_172) == 0x0145
    end

    @testset "error messages" begin
        @test hat_error_message(RESULT_SUCCESS) == "Success."
        @test hat_error_message(RESULT_INVALID_DEVICE) ==
              "The device at the specified address is not the correct type."
        @test hat_error_message(RESULT_COMMS_FAILURE) ==
              "Could not communicate with the device."
        @test hat_error_message(-999) == "An unknown error occurred."
    end

    @testset "device info tables" begin
        i152 = unsafe_load(mcc152_info())
        @test i152.NUM_DIO_CHANNELS == 8
        @test i152.NUM_AO_CHANNELS == 2
        @test i152.AO_MAX_CODE == 4095
        @test i152.AO_MAX_RANGE == 5.0
        @test i152.AO_MAX_VOLTAGE ≈ 5.0 - 5.0 / 4096

        i172 = unsafe_load(mcc172_info())
        @test i172.NUM_AI_CHANNELS == 2

        i118 = unsafe_load(mcc118_info())
        @test i118.NUM_AI_CHANNELS == 8
    end

    @testset "no HATs on this machine" begin
        # hat_list reads /proc/device-tree/hat and /etc/mcc/hats.
        n = hat_list(HAT_ID_ANY, C_NULL)
        if !isdir("/proc/device-tree/hat") && !isdir("/etc/mcc/hats")
            @test n == 0
        else
            @test n >= 0
        end
        # The C function writes one HatInfo per board it finds and takes no
        # length: the buffer is sized from the count call above.
        buf = Vector{HatInfo}(undef, n)
        @test hat_list(HAT_ID_ANY, buf) == n
        @test sizeof(HatInfo) == 262
    end

    @testset "address checks" begin
        @test mcc152_open(NO_HAT) == Integer(RESULT_BAD_PARAMETER)
        @test mcc172_open(NO_HAT) == Integer(RESULT_BAD_PARAMETER)
        @test mcc152_is_open(NO_HAT) == 0
        @test mcc172_is_open(NO_HAT) == 0
        @test mcc152_dio_config_write_bit(NO_HAT, 0, DIO_DIRECTION, 1) ==
              Integer(RESULT_BAD_PARAMETER)
        @test mcc152_close(NO_HAT) == Integer(RESULT_BAD_PARAMETER)
    end

    @testset "NIST thermocouple tables" begin
        # Type K (1): 100 °C is 4.096 mV, NIST ITS-90.
        @test NISTCalcVoltage(1, 100.0) ≈ 4.096 atol = 1e-3
        @test NISTCalcTemperature(1, 4.096) ≈ 100.0 atol = 0.05
        # Type J (0): 0 °C is 0 mV.
        @test NISTCalcVoltage(0, 0.0) ≈ 0.0 atol = 1e-9
    end
end
