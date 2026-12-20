#!/usr/bin/env julia
# daqhats Hub package — deep test, no hardware: every exported name examined
#
# Assumes the wrapper is built (test.jl builds and wraps; this only verifies).
#
# The last testset fails if any name the module exports was not examined by
# a check above it: every function called, every global read through both
# accessors, every type built, every enumerator compared. A name the wrapper
# gains later fails it until a check covers it.
#
# The ground truth comes from outside RepliBuild where it can:
# - a C probe, compiled with the system compiler against the public headers,
#   gives every public struct's size and member offsets, every enumerator,
#   and the value of every #define the recipe wraps;
# - `nm -S` on the built library gives every global's size;
# - the C source gives the constants and tables.
# Types internal to the library (no public header) are checked against the
# build's own DWARF reading, member by member.
#
# Nothing here opens a board. Every call that would reach SPI or GPIO is made
# at an address the library refuses first (`_check_addr`: in range, and
# opened). The GPIO-only calls (hat_interrupt_*, *_bl_ready) are made only
# where this process cannot open a GPIO chip, which leaves the library with
# no lines to touch; elsewhere they are skipped and the coverage check says
# so. The library's own constructor tries the GPIO chip at load; where
# /dev/gpiochip0 is root-only it prints "gpio_init: could not open gpiochip".
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/daqhats/test_deep.jl

using Test
using RepliBuild   # the wrapper names RepliBuild.OpenEnums
import JSON
import TOML

const PKG_DIR = @__DIR__
const WRAPPER = joinpath(PKG_DIR, "julia", "Daqhats.jl")
const CHECKOUT = joinpath(PKG_DIR, ".replibuild_cache", "deps", "daqhats")
const HEADERS = joinpath(CHECKOUT, "include")
const LIBDIR = joinpath(CHECKOUT, "lib")

if !isfile(WRAPPER)
    RepliBuild.build(joinpath(PKG_DIR, "replibuild.toml"))
    RepliBuild.wrap(joinpath(PKG_DIR, "replibuild.toml"))
end
include(WRAPPER)
using .Daqhats

const BAD = Integer(RESULT_BAD_PARAMETER)
const META = JSON.parsefile(joinpath(PKG_DIR, "julia", "compilation_metadata.json"))
const SIGS = Dict(String(f["name"]) => f for f in META["functions"])
const RECORDS = META["struct_definitions"]
const GLOBALS = META["globals"]
const MACROS = TOML.parsefile(joinpath(PKG_DIR, "replibuild.toml"))["wrap"]["macros"]
num(x) = x isa Integer ? Int(x) : parse(Int, String(x))

# Every name a check examined; the last testset compares it with the exports.
const SEEN = Set{Symbol}()
const SKIPPED = Set{Symbol}()
seen!(names...) = foreach(n -> push!(SEEN, Symbol(n)), names)
api(name) = getfield(Daqhats, Symbol(name))

# A header's declarations, comment lines dropped (mcc172.h has `//int mcc172_test`).
declarations(path) = join(filter(l -> !startswith(lstrip(l), "//"), readlines(path)), "\n")

function address_functions(dir, pattern)
    names = String[]
    for h in sort(readdir(dir))
        occursin(pattern, h) || continue
        for m in eachmatch(r"\bint\s+(mcc\d+_\w+)\s*\(\s*uint8_t\s+address\b", declarations(joinpath(dir, h)))
            push!(names, m.captures[1])
        end
    end
    sort!(unique!(names))
end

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
    T === nothing ? 0 : zero(T)          # nothing: an enum, which takes an integer
end

function call_with_zeros(name, address)
    params = SIGS[name]["parameters"]
    keep = Any[]
    args = Any[address]
    for p in params[2:end]
        push!(args, argument(p, keep))
    end
    GC.@preserve keep api(name)(args...)
end

const OPENERS = r"_(open|open_for_update|is_open)$"
const COUNTS = r"_a_in_scan_channel_count$"   # return a count: 0 with no scan

# Can this process open a GPIO chip? If not, the library has no lines, and its
# GPIO calls return errors without touching anything.
function gpio_chip_openable()
    for p in ("/dev/gpiochip4", "/dev/gpiochip0")
        ispath(p) || continue
        try
            close(open(p, "r+"))
            return true
        catch
        end
    end
    false
end

# ---------------------------------------------------------------------------
# The C probe: what the system compiler says about the public headers.
# ---------------------------------------------------------------------------

const PUBLIC_STRUCTS = ["HatInfo", "MCC118DeviceInfo", "MCC128DeviceInfo",
                        "MCC134DeviceInfo", "MCC152DeviceInfo", "MCC172DeviceInfo"]

function public_struct_members(name)
    for h in sort(readdir(HEADERS; join = true))
        m = match(Regex("struct\\s+$name\\s*\\{(.*?)\\};", "s"), declarations(h))
        m === nothing && continue
        return [mm.captures[1] for mm in eachmatch(r"(\w+)\s*(?:\[\s*\w+\s*\])?\s*;", m.captures[1])]
    end
    error("no struct $name in the public headers")
end

function public_enums()
    out = Pair{String, Vector{String}}[]
    for h in sort(readdir(HEADERS; join = true))
        for m in eachmatch(r"enum\s+(\w+)\s*\{(.*?)\}"s, declarations(h))
            body = replace(m.captures[2], r"/\*.*?\*/"s => "")
            members = String[]
            for item in split(body, ',')
                id = strip(first(split(item, '=')))
                isempty(id) || push!(members, id)
            end
            push!(out, m.captures[1] => members)
        end
    end
    out
end

const ENUMS = public_enums()

function c_probe()
    cc = something(Sys.which("cc"), Sys.which("clang"), Sys.which("gcc"), Some(nothing))
    cc === nothing && return nothing
    io = IOBuffer()
    println(io, "#include <stdio.h>\n#include <stddef.h>\n#include \"daqhats.h\"\nint main(void) {")
    for s in PUBLIC_STRUCTS
        println(io, "  printf(\"size $s %zu\\n\", sizeof(struct $s));")
        for m in public_struct_members(s)
            println(io, "  printf(\"off $s.$m %zu\\n\", offsetof(struct $s, $m));")
        end
    end
    for (_, members) in ENUMS, x in members
        println(io, "  printf(\"enum $x %lld\\n\", (long long)$x);")
    end
    for x in sort(collect(keys(MACROS)))
        println(io, "  printf(\"macro $x %.17g\\n\", (double)($x));")
    end
    println(io, "  return 0;\n}")
    dir = mktempdir()
    src = joinpath(dir, "probe.c")
    write(src, take!(io))
    exe = joinpath(dir, "probe")
    run(`$cc -I$HEADERS $src -o $exe`)
    facts = Dict{String, Float64}()
    for line in eachline(`$exe`)
        kind, key, val = split(line)
        facts["$kind $key"] = parse(Float64, val)
    end
    facts
end

const C = c_probe()
fact(k) = C[k]

# Zero, for whatever a zeroed record's member reads as.
isnull(v::Ptr) = v == C_NULL
isnull(v::Tuple) = all(isnull, v)
isnull(v::Number) = iszero(v)
isnull(v) = isbitstype(typeof(v)) && all(iszero, reinterpret(UInt8, [v]))

# A member named like a Julia keyword is a field named with a trailing `_`.
function field_index(T, name)
    for n in (Symbol(name), Symbol(name, "_"))
        i = findfirst(==(n), fieldnames(T))
        i === nothing || return i
    end
    nothing
end

# Members of a byte blob the generator gave no accessor, as the wrapper says
# ("# Left out, no accessor: a, b" above the struct).
const LEFT_OUT = let d = Dict{String, Vector{String}}(), text = read(WRAPPER, String)
    for m in eachmatch(r"# Left out, no accessor: ([^\n]+)\n(?:#[^\n]*\n)*struct (\w+)", text)
        d[m.captures[2]] = strip.(split(m.captures[1], ','))
    end
    d
end

# ---------------------------------------------------------------------------

@testset "daqhats deep" begin

    @testset "the C probe ran" begin
        @test C !== nothing
        @test length(ENUMS) == 8
        @test length(MACROS) == 24
    end

    @testset "public structs: size and every member's offset, against the compiler" begin
        for s in PUBLIC_STRUCTS
            T = api(s)
            @test sizeof(T) == fact("size $s")
            members = public_struct_members(s)
            @test !isempty(members)
            for m in members
                i = findfirst(==(Symbol(m)), fieldnames(T))
                @test i !== nothing
                i === nothing || @test fieldoffset(T, i) == fact("off $s.$m")
            end
            @test all(iszero, reinterpret(UInt8, [T()]))
            seen!(s)
        end
    end

    @testset "public enums: every enumerator, against the compiler" begin
        for (E, members) in ENUMS
            T = api(E)
            @test T <: RepliBuild.OpenEnums.OpenEnum
            table = Dict(String(k) => v for (k, v) in RepliBuild.OpenEnums.enumerators(T))
            @test Set(replace(k, "$(E)_" => "") for k in keys(table)) == Set(members)
            for x in members
                v = fact("enum $x")
                key = haskey(table, x) ? x : "$(E)_$(x)"
                @test table[key] == v
                # Bound under its own name, or `<Enum>_<name>` where another enum has it.
                bound = isdefined(Daqhats, Symbol(x)) && api(x) isa T ? x : "$(E)_$(x)"
                @test api(bound) isa T && Integer(api(bound)) == v
                @test T(Integer(v)) === api(bound)
                seen!(bound)
            end
            seen!(E)
        end
        # Open: a value no header names is still a value of the enum.
        @test Integer(ResultCode(-42)) == -42
    end

    @testset "the other enums: every enumerator, against the build" begin
        public = Set(first.(ENUMS))
        checked = 0
        for (key, rec) in RECORDS
            startswith(key, "__enum__") || continue
            E = key[9:end]
            E in public && continue
            isdefined(Daqhats, Symbol(E)) || continue
            T = api(E)
            for e in rec["enumerators"]
                x, v = String(e["name"]), e["value"]
                bound = isdefined(Daqhats, Symbol(x)) && Integer(api(x)) == v ? x : "$(E)_$(x)"
                @test Integer(api(bound)) == v
                T isa DataType && T <: Base.Enum && @test api(bound) isa T
                seen!(bound)
            end
            seen!(E)
            checked += 1
        end
        @test checked == 12
    end

    @testset "the #define constants, against the compiler" begin
        types = Dict("int" => Cint, "uint32_t" => UInt32, "uint16_t" => UInt16,
                     "uint8_t" => UInt8, "double" => Cdouble)
        for (x, spec) in MACROS
            v = api(x)()
            @test v isa types[spec["ret"]]
            @test Float64(v) == fact("macro $x")
            seen!(x)
        end
        @test OPTS_CONTINUOUS() | OPTS_EXTTRIGGER() == 0x0018
        @test STATUS_RUNNING() == 0x0008
        @test MAX_NUMBER_HATS() == 8
    end

    @testset "every other struct: size and every member's offset, against the build" begin
        checked = 0
        for n in names(Daqhats)
            T = getfield(Daqhats, n)
            T isa DataType && isstructtype(T) && !(T <: Base.Enum) || continue
            String(n) in PUBLIC_STRUCTS && continue
            rec = get(RECORDS, String(n), nothing)
            @test rec !== nothing
            rec === nothing && continue
            @test sizeof(T) == num(rec["byte_size"])
            x = T()
            @test all(iszero, reinterpret(UInt8, [x]))
            blob = fieldnames(T) == (:_data,)
            for m in rec["members"]
                haskey(m, "offset") || continue
                s = Symbol(m["name"])
                if blob && String(s) in get(LEFT_OUT, String(n), String[])
                    # No accessor, and the wrapper says so: refused, never garbage.
                    @test_throws ErrorException getproperty(x, s)
                elseif blob
                    # A union or a record held as bytes: each member reads, as zero.
                    @test isnull(getproperty(x, s))
                else
                    i = field_index(T, m["name"])
                    @test i !== nothing
                    i === nothing || @test fieldoffset(T, i) == num(m["offset"])
                end
            end
            seen!(n)
            checked += 1
        end
        # 54 records: the 6 public structs above, these 47, and cJSON's
        # `struct error`, which the wrapper keeps out of the exports because it
        # would shadow `Base.error`.
        @test checked == 47
    end

    @testset "setproperty and setproperties on bytes" begin
        u = setproperty(gpio_v2_line_attribute_anon1(), :flags, 0x0102030405060708)
        @test u.flags == 0x0102030405060708
        @test u.values == 0x0102030405060708              # a union: the same bytes
        @test u.debounce_period_us == 0x05060708          # its low four bytes
        w = setproperties(gpio_v2_line_attribute_anon1(); values = 0x00000000000000ff)
        @test w.flags == 0xff
        d = setproperty(mcc118Device(), :handle_count, 3)
        @test d.handle_count == 3
        @test_throws ErrorException setproperty(mcc118Device(), :no_such_member, 1)
        seen!(:setproperty, :setproperties)
    end

    @testset "every global: both accessors, and its size in the library" begin
        sizes = Dict{String, Int}()
        nm = Sys.which("nm")
        @test nm !== nothing
        if nm !== nothing
            for line in eachline(`$nm -S -D --defined-only $(Daqhats.LIBRARY_PATH)`)
                f = split(line)
                length(f) == 4 && (sizes[f[4]] = parse(Int, f[2]; base = 16))
            end
        end
        for (name, g) in GLOBALS
            v = api(name)()
            p = api("$(name)_ptr")()
            @test v == unsafe_load(p)
            @test sizeof(v) == sizes[String(g["symbol"])]
            seen!(name, "$(name)_ptr")
        end
        @test length(GLOBALS) == 64
    end

    @testset "global values, from the C source" begin
        @test TC_CHAN_HI() == (7, 5, 3, 1)
        @test TC_CHAN_LO() == (6, 4, 2, 0)
        @test CJC_CHAN_HI() == (8, 8, 8)
        @test CJC_CHAN_LO() == (9, 10, 11)
        @test CJC_MAP() == (0, 1, 1, 2)
        @test RANGE_GAINS() == (1.0, 2.0, 5.0, 10.0)
        @test RANGE_OFFSETS() == (10.0, 5.0, 2.0, 1.0)
        @test LSB_SIZES() == ntuple(i -> 20.0 / (RANGE_GAINS()[i] * 65536), 4)
        @test unsafe_string(app_name()) == "daqhats"
        @test all(d -> d == dio_device(), dio_devices())   # nothing opened
        @test mcc118_device_info() == unsafe_load(mcc118_info())
        @test mcc128_device_info_ptr() == mcc128_info()
        @test mcc134_device_info() == unsafe_load(mcc134_info())
        @test mcc152_device_info_ptr() == mcc152_info()
        @test mcc172_device_info() == unsafe_load(mcc172_info())
    end

    @testset "the NIST tables point at each other where C says" begin
        # ThermocoupleData[type] -> its reverse table and its tables; each
        # table -> its coefficient array. Every pointer must be the address of
        # the global it names, and every count the length of that global.
        for (i, t) in enumerate(("J", "K", "T", "E", "R", "S", "B", "N"))
            td = ThermocoupleData()[i]
            tables = api("Type$(t)Tables")()
            @test td.Tables == Ptr{NIST_Table_type}(api("Type$(t)Tables_ptr")())
            @test td.ReverseTable == Ptr{NIST_Reverse_type}(api("Type$(t)ReverseTable_ptr")())
            @test td.nTables == length(tables)
            for (j, tab) in enumerate(tables)
                coeffs = "Type$(t)Table$(j - 1)"
                @test tab.Coefficients == Ptr{Cdouble}(api("$(coeffs)_ptr")())
                @test tab.nCoefficients == length(api(coeffs)())
            end
            rev = api("Type$(t)ReverseTable")()
            @test rev.Coefficients == Ptr{Cdouble}(api("Type$(t)Reverse_ptr")())
            @test rev.nCoefficients == length(api("Type$(t)Reverse")())
        end
    end

    @testset "every board function refuses an address it cannot use" begin
        public = address_functions(HEADERS, r"^mcc\d+\.h$")
        @test length(public) == 103
        called = 0
        for n in public
            occursin(OPENERS, n) && continue
            @test String(SIGS[n]["return_type"]["julia_type"]) == "Cint"
            want = occursin(COUNTS, n) ? 0 : BAD
            for address in (0, 8)
                r = call_with_zeros(n, address)
                r == want || @info "unexpected" n address r
                @test r == want
            end
            seen!(n)
            called += 1
        end
        @test called == 93
    end

    @testset "the firmware-update functions refuse an unopened board" begin
        # lib/*_update.h: not in the public headers, exported by the library.
        # Address 0 only: mcc128_bl_transfer and mcc172_bl_transfer read
        # _devices[address] before they check the address, which for 8 is past
        # the array.
        update = address_functions(LIBDIR, r"_update\.h$")
        @test length(update) == 14
        for n in update
            occursin(OPENERS, n) && continue
            @test call_with_zeros(n, 0) == BAD
            seen!(n)
        end
    end

    @testset "the two functions no header declares refuse a bad address" begin
        # The library defines and exports mcc128_reset and mcc172_reset; no
        # header, public or internal, declares them. The wrapper has them from
        # the debug information.
        for n in ("mcc128_reset", "mcc172_reset")
            @test SIGS[n]["parameters"][1]["name"] == "address"
            @test api(n)(0) == BAD
            @test api(n)(8) == BAD
            seen!(n)
        end
    end

    @testset "open and is_open refuse address 8 without touching a device" begin
        for b in ("mcc118", "mcc128", "mcc134", "mcc152", "mcc172")
            @test api("$(b)_open")(8) == BAD
            @test api("$(b)_is_open")(8) == 0
            @test api("$(b)_is_open")(0) == 0
            seen!("$(b)_open", "$(b)_is_open")
        end
        @test mcc128_open_for_update(8) == BAD
        @test mcc172_open_for_update(8) == BAD
        seen!(:mcc128_open_for_update, :mcc172_open_for_update)
    end

    @testset "scan rates" begin
        r = Ref(-1.0)
        @test mcc118_a_in_scan_actual_rate(1, 1000.0, r) == Integer(RESULT_SUCCESS)
        @test r[] == 1000.0
        @test mcc118_a_in_scan_actual_rate(1, 3000.0, r) == Integer(RESULT_SUCCESS)
        @test r[] == 16e6 / 5333
        @test mcc118_a_in_scan_actual_rate(8, 20000.0, r) == BAD      # 160 kS/s > 100
        @test r[] == 0.0
        @test mcc118_a_in_scan_actual_rate(0, 1000.0, r) == BAD
        @test mcc128_a_in_scan_actual_rate(4, 1000.0, r) == Integer(RESULT_SUCCESS)
        @test isapprox(r[], 1000.0; rtol = 1e-3)
        @test mcc128_a_in_scan_actual_rate(9, 1000.0, r) == BAD
        seen!(:mcc118_a_in_scan_actual_rate, :mcc128_a_in_scan_actual_rate)
    end

    @testset "GPIO-only calls, where no GPIO chip can be opened" begin
        gpio = (:hat_interrupt_state, :hat_wait_for_interrupt,
                :hat_interrupt_callback_enable, :hat_interrupt_callback_disable,
                :mcc128_bl_ready, :mcc172_bl_ready)
        if gpio_chip_openable()
            @info "a GPIO chip is open to this process: the GPIO-only calls are skipped"
            foreach(n -> push!(SKIPPED, n), gpio)
            @test_skip "GPIO-only calls"
        else
            @test hat_interrupt_state() == 0
            @test hat_wait_for_interrupt(0) == Integer(RESULT_UNDEFINED)
            noop = @cfunction(p -> nothing, Cvoid, (Ptr{Cvoid},))
            @test hat_interrupt_callback_enable(noop, C_NULL) == Integer(RESULT_UNDEFINED)
            @test hat_interrupt_callback_disable() == Integer(RESULT_UNDEFINED)
            @test mcc128_bl_ready() == 1
            @test mcc172_bl_ready() == 1
            seen!(gpio...)
        end
    end

    @testset "info, lists, messages" begin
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
        seen!(:mcc118_info, :mcc128_info, :mcc134_info, :mcc152_info, :mcc172_info)

        n = hat_list(HAT_ID_ANY, C_NULL)
        @test n >= 0
        @test hat_list(HAT_ID_ANY, Vector{HatInfo}(undef, max(n, 1))) == n
        seen!(:hat_list)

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
        @test hat_error_message(-999) == "An unknown error occurred."
        seen!(:hat_error_message, :hat_error_message_ptr)
    end

    @testset "NIST ITS-90 thermocouple tables" begin
        # mV at 100 °C, NIST ITS-90; types in mcc134.h order J K T E R S B N.
        at100 = (5.269, 4.096, 4.279, 6.319, 0.647, 0.646, 0.033, 2.774)
        for (type, mv) in zip(0:7, at100)
            @test NISTCalcVoltage(type, 100.0) ≈ mv atol = 0.002
        end
        @test NISTCalcVoltage(1, 500.0) ≈ 20.644 atol = 0.002   # K
        @test NISTCalcVoltage(0, 500.0) ≈ 27.393 atol = 0.002   # J
        for t in 0.0:50.0:1350.0
            @test NISTCalcTemperature(1, NISTCalcVoltage(1, t)) ≈ t atol = 0.06
        end
        # Below 0 °C daqhats' own nist.c tables drift (−3.586 mV at −100 °C
        # where NIST's table has −3.554; the round trip is 1.07 °C off there).
        # The same file compiled into a plain C program gives these numbers to
        # the last digit, so they are the library's, and are pinned as such.
        @test NISTCalcVoltage(1, -100.0) ≈ -3.586367 atol = 1e-6
        @test NISTCalcTemperature(1, NISTCalcVoltage(1, -100.0)) ≈ -101.0673 atol = 1e-4
        seen!(:NISTCalcVoltage, :NISTCalcTemperature)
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
    end

    @testset "every exported name was examined" begin
        exported = Set(filter(!=(:Daqhats), names(Daqhats)))
        missing_ = sort(collect(setdiff(exported, SEEN, SKIPPED)))
        isempty(missing_) || @info "exported but never examined" missing_
        @test isempty(missing_)
        @test length(exported) == length(intersect(exported, SEEN)) + length(intersect(exported, SKIPPED))
        @info "examined" exported = length(exported) seen = length(intersect(exported, SEEN)) skipped = length(SKIPPED)
    end
end
