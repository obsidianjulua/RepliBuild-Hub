# Captured cmake configure output — checked in on purpose

`imath` cannot be compiled from a bare checkout: these files are
produced by cmake's configure step (`configure_file` over a template), and
RepliBuild compiles all-sources-minus-excludes under one flag set without
ever running a configure. So they have to already exist.

Captured by `RepliBuild.SysConfigGen.cmake_probe` + `capture_config`.

## Files

Paths are relative to this directory, which is the one `include_dirs`
points at. Under `layout=:auto` they keep the include form upstream
compiles with, so `-I` on this directory resolves them unchanged.

- `ImathConfig.h`

## Regenerating (required on any version bump)

```julia
using RepliBuild, RepliBuild.SysConfigGen
p = cmake_probe("<checkout>";
                name="imath",
                args=["-DBUILD_TESTING=OFF",
                      "-DPYTHON=OFF",
                      "-DPYBIND11=OFF",
                      "-DBUILD_WEBSITE=OFF",
                      "-DIMATH_INSTALL=OFF",
                      "-DIMATH_INSTALL_PKG_CONFIG=OFF"])
capture_config(p, "config")
```

Full cmake argument set used:

```
-DCMAKE_BUILD_TYPE=Release
-DCMAKE_EXPORT_COMPILE_COMMANDS=ON
-DBUILD_SHARED_LIBS=ON
-DCMAKE_POLICY_VERSION_MINIMUM=3.5
-DBUILD_TESTING=OFF
-DPYTHON=OFF
-DPYBIND11=OFF
-DBUILD_WEBSITE=OFF
-DIMATH_INSTALL=OFF
-DIMATH_INSTALL_PKG_CONFIG=OFF
```

## The pin this implies

A snapshot of **this machine's** feature detection at the pinned commit.
It travels with the package, so the build is reproducible — but it is a
single-target pin, which matches the Hub. Regenerate on a version bump and
diff: a changed `SIZEOF_*` or a vanished `USE_*` is real news.

Captured from `<tmp>/imath_harvest_y7bDz8` on 2026-12-11, cmake 4.5.0-dirty, x86_64-linux-gnu.
