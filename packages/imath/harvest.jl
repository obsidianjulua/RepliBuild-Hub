#!/usr/bin/env julia
# imath — regenerate the checked-in cmake configure output.
#
# Imath cannot be compiled from a bare checkout: every header includes
# ImathExport.h, which includes ImathConfig.h, and ImathConfig.h is written by
# cmake's configure step from config/ImathConfig.h.in (configure_file). It
# carries the namespace (Imath_3_2), the version, IMATH_USE_NOEXCEPT,
# IMATH_HALF_USE_LOOKUP_TABLE and IMATH_ENABLE_API_VISIBILITY, which turns
# IMATH_EXPORT into visibility("default").
#
# RepliBuild compiles all-sources-minus-excludes under one flag set and never
# runs a configure step, so the header has to already be on disk. This script
# produces it by running cmake's *configure* phase only and copies it into
# config/.
#
# Run after any version bump, then diff config/.
#
#   julia --project=/path/to/RepliBuild.jl packages/imath/harvest.jl

using RepliBuild
using RepliBuild.SysConfigGen

const TAG     = "v3.2.3"
const COMMIT  = "5f27ba266d3ea1565e912570c30b5eafc89959f1"   # peeled: the tag object is 4188e70c79…
const URL     = "https://github.com/AcademySoftwareFoundation/Imath.git"
const PKG_DIR = @__DIR__

checkout = mktempdir(; prefix="imath_harvest_")
try
    run(`git clone --depth 1 --branch $TAG -q $URL $checkout`)
    head = strip(read(`git -C $checkout rev-parse HEAD`, String))
    head == COMMIT || error("imath harvest: $TAG resolved to $head, expected $COMMIT")

    # Lean: no tests, no python bindings (boost or pybind11), no website, no
    # install rules. Everything else is upstream's default: the half lookup
    # table on, noexcept on, hidden-by-default visibility with IMATH_EXPORT
    # marking the API.
    probe = cmake_probe(checkout;
                        name      = "imath",
                        clone_rel = ".replibuild_cache/deps/imath",
                        args      = ["-DBUILD_TESTING=OFF",
                                     "-DPYTHON=OFF",
                                     "-DPYBIND11=OFF",
                                     "-DBUILD_WEBSITE=OFF",
                                     "-DIMATH_INSTALL=OFF",
                                     "-DIMATH_INSTALL_PKG_CONFIG=OFF"])
    display(probe)
    println("\n")

    uniform(probe) || error("imath harvest: chosen target is no longer uniform — " *
                            "the manifest's single flag set cannot reproduce it")

    written = capture_config(probe, joinpath(PKG_DIR, "config"))
    println("harvested:")
    foreach(w -> println("  ", w), written)

    println("\n── proposal (for reference; replibuild.toml is hand-maintained) ──")
    println(toml_fragment(probe; language="cpp"))
finally
    rm(checkout; recursive=true, force=true)
end
