# RepliBuild Hub

Community-maintained registry of `replibuild.toml` configs for popular C/C++ libraries. Search, fetch, and build wrappers directly from Julia — no manual setup required.

**Repository:** [github.com/obsidianjulua/RepliBuild-Hub](https://github.com/obsidianjulua/RepliBuild-Hub)

## Usage

```julia
using RepliBuild

# Search available packages
RepliBuild.search("lua")

# Install and use — one call does everything
Lua = RepliBuild.use("lua")
Lua.luaL_newstate()
```

`use()` checks your local registry first. On a miss, it fetches the TOML from the hub, registers it locally, then runs the full pipeline: dependency resolution → compile → link → DWARF introspect → wrap → load.

Subsequent calls are cached — rebuild only happens when the TOML or source content changes.

## Hub Repository Structure

```
RepliBuild-Hub/
  index.toml                    # package listing (used by search())
  packages/
    lua/
      replibuild.toml
    sqlite/
      replibuild.toml
    cjson/
      replibuild.toml
```

### index.toml

Flat listing of every package with metadata for search and display:

```toml
[lua]
description = "Lua 5.4 scripting language"
version = "5.4.7"
language = "c"
tags = ["scripting", "embedded"]

[sqlite]
description = "SQLite embedded database engine"
version = "3.46"
language = "c"
tags = ["database", "embedded"]

[cjson]
description = "Ultralightweight JSON parser in C"
version = "1.7.18"
language = "c"
tags = ["json", "parser"]
```

### Package TOMLs

Each `packages/<name>/replibuild.toml` is a standard RepliBuild config. The key difference from local configs: source code is declared as a git dependency rather than local paths.

```toml
[project]
name = "lua"
uuid = "..."
root = "."

[dependencies]
lua = { type = "git", url = "https://github.com/lua/lua.git", tag = "v5.4.7" }

[compile]
flags = ["-std=c99", "-fPIC", "-DLUA_USE_LINUX"]
source_files = []    # populated from dependency after fetch
include_dirs = []

[link]
enable_lto = true
optimization_level = "2"

[binary]
type = "shared"

[wrap]
style = "clang"
language = "c"

[types]
strictness = "warn"

[cache]
enabled = true
```

When `use()` fetches this TOML, RepliBuild's `DependencyResolver` clones the git repo, injects the source files and include paths, then the standard pipeline takes over.

## Packages with a `config/` directory

Some libraries cannot be compiled from a bare checkout: the headers they need are
produced by a configure step and are **not in git**. `curl` and `pcre2` are the current
examples. Those packages carry a `config/` directory of **checked-in build artifacts**,
plus a `harvest.jl` that regenerates them.

This is deliberate, not vendored sloppiness. RepliBuild compiles
all-sources-minus-excludes under one uniform flag set and never runs a configure step, so
the generated files have to already exist. cmake's *configure* phase is not its build
phase — it is a self-contained feature-detection pass that emits those files in seconds
without a compiler touching a real source file — so it is run once, at authoring time,
and its output travels with the package.

```bash
# Regenerate after a version bump, then diff config/
julia --project=/path/to/RepliBuildTooling.jl packages/pcre2/harvest.jl
```

**If you bump such a package's version, you must re-run its `harvest.jl`.** A stale
`config.h` does not fail the build — it produces a library that is self-consistently
*not* the library (no Unicode support, a wrong-width integer type), which compiles,
links and wraps cleanly. Diff the result: a changed `SIZEOF_*` or a vanished `SUPPORT_*`
is real news. For the same reason, these packages' `test.jl` asserts behaviour that
*depends on* the feature probes rather than just checking that functions exist.

Each `config/` directory carries a generated `HARVEST.md` recording the exact cmake
arguments used, the upstream commit, and the toolchain — read it before regenerating.
The mechanics live in `RepliBuildTooling` (`cmake_probe`, `harvest_config`,
`propose_toml`); see the CMake section of its `docs/src/introspect.md`.

Libraries that generate at **build** time rather than configure time (libpng's
`pnglibconf.h` comes out of an awk pipeline wired as a custom command) are *not* covered
by this and need a shipped fallback or `RepliBuild.ingest()`.

## A Rust package

`rustlibm` is a Rust crate: [`libm`](https://github.com/rust-lang/libm), the Rust port
of MUSL's math library, built from its pinned source like every other package and with
nothing in it changed. It has no `extern "C"` API; its functions are ordinary `pub fn`s.

```julia
Rustlibm = RepliBuild.use("rustlibm")
Rustlibm.sin(1.0)        # 0.8414709848078965
Rustlibm.frexp(8.0)      # (0.5, 4): two values back, as a tuple
```

`rustsemver` is the Rust package for values Rust owns: a parsed version holds heap memory,
so in Julia it is an object that frees it through Rust's own drop code.

```julia
S = RepliBuild.use("rustsemver")
v = S.Version_parse("1.4.0-beta.2")
(v.major, v.minor, v.patch)                                                       # (1, 4, 0)
S.VersionReq_matches(S.VersionReq_parse(">=1.2, <2"), S.Version_parse("1.9.3"))    # true
S.Version_parse("not a version")                                                  # throws RustError
```

RepliBuild's Rust support is in progress: it wraps a crate's public functions, `#[inline]`
ones included, with plain data (numbers, strings, slices, records, tuples, enums) and with
values Rust owns (a `String` is a Julia `String`, a `Vec` a `Vector`, anything else an
object Julia frees through Rust). A generic function is wrapped for the types the recipe
names (`[rust] instantiate`). Trait objects are not wrapped yet. It needs `cargo` and `rustc` on `PATH`, and a RepliBuild that has the Rust
front end. A Rust package's recipe is a `[rust]` section instead of `[compile]`:

```toml
[dependencies.libm]
type = "git"
url = "https://github.com/rust-lang/libm.git"
tag = "libm-v0.2.8"
commit = "721a5edc1be6b0412e4b1704590aed76f9a55899"

[rust]
dependency = "libm"
opt_level = 3
```

## Environment Variable

Override the hub URL for private registries or mirrors:

```bash
export REPLIBUILD_HUB_URL="https://raw.githubusercontent.com/your-org/your-hub/main"
```

## Contributing a Package

1. Fork [RepliBuild-Hub](https://github.com/obsidianjulua/RepliBuild-Hub)
2. Create `packages/<name>/replibuild.toml` with a git dependency pointing to upstream source
3. Add an entry to `index.toml` with description, version, language, and tags
4. Test locally: `RepliBuild.register("packages/<name>/replibuild.toml"); RepliBuild.use("<name>")`
5. Open a PR

### Guidelines

- Package names are lowercase, no underscores (e.g., `cjson` not `c_json`)
- Point dependencies at stable tags, not branches
- Include only the minimal flags needed — RepliBuild handles debug metadata and LTO automatically
- Test that `use("<name>")` succeeds on a clean machine before submitting
- If the library needs a generated `config.h`, don't hand-write it and don't give up —
  see [Packages with a `config/` directory](#packages-with-a-config-directory)
