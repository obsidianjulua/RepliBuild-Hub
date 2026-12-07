#!/usr/bin/env julia
# rustsemver Hub package — deep integration test
#
# semver (the Rust crate) used from Julia through its generated module. Builds
# and wraps the crate if that has not been done (cargo decides what is
# recompiled; the first run clones the pinned upstream commit). Nothing in the
# crate is `extern "C"`.
#
#   - versions parse into objects that own Rust memory, and read back
#   - precedence and requirement matching agree with the semver rules
#   - a string that is not a version is a thrown `RustError`
#   - every object is dropped by Rust exactly once: by hand, or by Julia's
#     collector, over thousands of them
#   - what is not wrapped says why
#
# Usage:  julia --project=/path/to/RepliBuild.jl packages/rustsemver/test_deep.jl

using Test
using RepliBuild

const PKG_DIR = @__DIR__
const TOML_PATH = joinpath(PKG_DIR, "replibuild.toml")
const WRAPPER = joinpath(PKG_DIR, "julia", "Rustsemver.jl")

if !isfile(WRAPPER)
    @info "Wrapper missing — building first"
    RepliBuild.build(TOML_PATH)
    RepliBuild.wrap(TOML_PATH)
end
const S = include(WRAPPER)
const RT = RepliBuild.RustRuntime
const MD = RepliBuild._read_json(joinpath(PKG_DIR, "julia", "compilation_metadata.json"))

raised(f) = try
    f()
    nothing
catch e
    e
end
parts(v) = (Int(v.major), Int(v.minor), Int(v.patch))

@testset "semver (Rust), through its generated module" begin
    @testset "the module" begin
        @test MD["language"] == "rust" && MD["crate"]["name"] == "semver"
        @test length(S.FUNCTIONS) + length(S.UNSUPPORTED) == length(MD["functions"])
        @test length(S.FUNCTIONS) >= 40
        # A `Version` owns heap memory (its pre-release and build parts), and the compiler says so.
        @test MD["glue"]["semver::Version"]["owns"] === true
        @test haskey(S.OWNED, :Version) && haskey(S.OWNED, :VersionReq) && haskey(S.OWNED, :Prerelease)
        # What is not wrapped returns a type that is private to the crate, which
        # nothing outside it can name or get, and so nothing can be written that
        # frees it; and one destructor, which Rust lets nothing call by name.
        @test all(reason -> occursin("no path names", reason) || occursin("destructor", reason), values(S.UNSUPPORTED))
        @test length(S.UNSUPPORTED) <= 4
        # The crate's `#[inline]` functions are in the module too: the build found them.
        @test MD["instances"]["inline"] >= 10 && haskey(S.FUNCTIONS, :Version_PartialEq_eq)
        # No function was left typed as another: the optimizer merges functions with the same code.
        @test all(f -> get(f, "own_debug_info", true), MD["functions"])
        # The pinned checkout was built as it is: nothing was written into it.
        clone = joinpath(PKG_DIR, ".replibuild_cache", "deps", "semver")
        @test isdir(clone) && isempty(read(`git -C $clone status --porcelain`, String))
    end

    @testset "parsing" begin
        v = S.Version_parse("1.4.0-beta.2+build.7")
        @test v isa S.Version && parts(v) == (1, 4, 0) && RT.isowned(v)
        @test parts(S.Version_parse("0.0.0")) == (0, 0, 0)
        # A field is the width Rust gives it: `u64`, to its last value.
        big = S.Version_parse("18446744073709551615.2.3")
        @test (big.major, big.minor, big.patch) == (typemax(UInt64), UInt64(2), UInt64(3))
        @test parts(S.Version_new(7, 8, 9)) == (7, 8, 9)
        @test parts(S.Version_FromStr_from_str("3.2.1")) == (3, 2, 1)
        # A SubString and a non-ASCII string are passed as they are.
        @test parts(S.Version_parse(SubString("xx2.5.9yy", 3, 7))) == (2, 5, 9)
        # Not a version: Rust returned `Err`, which arrives as an exception holding the error.
        for bad in ("", "1", "1.2", "1.2.x", "01.2.3", "1.2.3-", "not a version", "１.２.３")
            e = raised(() -> S.Version_parse(bad))
            @test e isa RT.RustError
        end
        # The error is the crate's own `semver::Error` (defined in its private module `parse`).
        @test raised(() -> S.Version_parse("bad")).value isa S.parse_Error
        # The library goes on working after an error.
        @test parts(S.Version_parse("9.9.9")) == (9, 9, 9)
    end

    @testset "precedence" begin
        cmp(a, b) = S.Version_cmp_precedence(S.Version_parse(a), S.Version_parse(b))
        @test cmp("1.2.3", "1.2.3") == S.Ordering_Equal
        @test cmp("1.2.3", "1.10.0") == S.Ordering_Less && cmp("2.0.0", "1.99.99") == S.Ordering_Greater
        # A pre-release comes before its release, and build metadata does not count.
        @test cmp("1.0.0-alpha", "1.0.0") == S.Ordering_Less
        @test cmp("1.0.0-alpha", "1.0.0-alpha.1") == S.Ordering_Less
        @test cmp("1.0.0-alpha.1", "1.0.0-beta") == S.Ordering_Less
        @test cmp("1.0.0+a", "1.0.0+b") == S.Ordering_Equal
        @test Int(S.Ordering_Less) == -1 && Int(S.Ordering_Greater) == 1
        # Sorting 200 versions by the crate's own order.
        vs = [S.Version_new(i % 5, (i * 7) % 11, (i * 13) % 17) for i in 1:200]
        sorted = sort(vs; lt = (a, b) -> S.Version_cmp_precedence(a, b) == S.Ordering_Less)
        @test issorted([parts(v) for v in sorted]) && length(sorted) == 200
    end

    @testset "requirements" begin
        matches(req, v) = S.VersionReq_matches(S.VersionReq_parse(req), S.Version_parse(v))
        @test matches(">=1.2, <2", "1.9.3") && !matches(">=1.2, <2", "2.0.0") && !matches(">=1.2, <2", "1.1.9")
        @test matches("^1.2.3", "1.4.0") && !matches("^1.2.3", "2.0.0") && !matches("^0.2.3", "0.3.0")
        @test matches("~1.2.3", "1.2.9") && !matches("~1.2.3", "1.3.0")
        @test matches("*", "0.0.1") && matches("1.*", "1.77.0") && !matches("1.*", "2.0.0")
        @test matches("=1.2.3", "1.2.3") && !matches("=1.2.3", "1.2.4")
        # A pre-release matches only a requirement that names one.
        @test !matches(">=1.0.0", "1.1.0-rc.1") && matches(">=1.1.0-rc.0", "1.1.0-rc.1")
        @test raised(() -> S.VersionReq_parse(">>1")) isa RT.RustError
        # One requirement, used against many versions: it is borrowed, not moved.
        req = S.VersionReq_parse(">=1.5")
        @test count(v -> S.VersionReq_matches(req, S.Version_new(1, v, 0)), 0:9) == 5 && RT.isowned(req)
        c = S.Comparator_parse("<0.9")
        @test S.Comparator_matches(c, S.Version_parse("0.8.99")) && !S.Comparator_matches(c, S.Version_parse("0.9.0"))
        @test S.VersionReq_matches(S.VersionReq_Default_default(), S.Version_parse("3.1.4"))     # the default is `*`
    end

    @testset "what the crate derives" begin
        # `==`, ordering and `clone` are `#[inline]` impls: no symbol in the library.
        a = S.Version_parse("1.2.3-rc.1"); b = S.Version_parse("1.2.3-rc.1"); c = S.Version_parse("1.2.4")
        @test S.Version_PartialEq_eq(a, b) && !S.Version_PartialEq_eq(a, c)
        @test S.Version_Ord_cmp(a, c) == S.Ordering_Less && S.Version_Ord_cmp(c, a) == S.Ordering_Greater
        d = S.Version_Clone_clone(a)
        @test d isa S.Version && parts(d) == (1, 2, 3) && S.Version_PartialEq_eq(a, d) && RT.isowned(a) && RT.isowned(d)
        RT.drop!(a)                                # the clone is a value of its own
        @test parts(d) == (1, 2, 3)
    end

    @testset "pre-release and build metadata" begin
        p = S.Prerelease_new("alpha.1")
        @test S.Prerelease_as_str(p) == "alpha.1" && !S.Prerelease_is_empty(p)
        @test S.Prerelease_is_empty(S.Prerelease_new(""))
        # Long enough to live on the heap, which a short one does not.
        long = "x" ^ 200
        @test S.Prerelease_as_str(S.Prerelease_new(long)) == long
        @test S.BuildMetadata_as_str(S.BuildMetadata_new("20260101.abcdef")) == "20260101.abcdef"
        @test raised(() -> S.Prerelease_new("not valid!")) isa RT.RustError
        less(a, b) = S.Prerelease_Ord_cmp(S.Prerelease_new(a), S.Prerelease_new(b)) == S.Ordering_Less
        @test less("alpha", "beta") && less("alpha.2", "alpha.10") && !less("rc.1", "beta.9")
    end

    @testset "each value is dropped once, by Rust" begin
        v = S.Version_parse("1.2.3-" * "p" ^ 100)
        @test RT.isowned(v)
        RT.drop!(v)
        @test !RT.isowned(v)
        RT.drop!(v)                                            # nothing left to drop
        # What was dropped or moved is not used again: an error, not a read of freed memory.
        @test raised(() -> S.Version_cmp_precedence(v, v)) isa ErrorException
        # Thousands, each owning heap memory, left to Julia's collector.
        total = 0
        for round in 1:5
            for i in 1:4000
                w = S.Version_parse("$(i).$(round).0-" * "long-prerelease-identifier-$(i)" * "+" * "b" ^ 64)
                total += Int(w.major)
            end
            GC.gc()
        end
        @test total == 5 * sum(1:4000)
        @test parts(S.Version_parse("4.5.6")) == (4, 5, 6)     # and the library is as it was
    end
end
