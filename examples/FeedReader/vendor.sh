#!/usr/bin/env bash
#
# Copy the curl, expat, sqlite, imgui and glfw wrappers from the Hub's packages
# into lib/, where FeedReader loads them from. Re-run after rebuilding any of them:
#
#   examples/FeedReader/vendor.sh              # from anywhere
#   HUB=/path/to/RepliBuild-Hub vendor.sh      # take packages/ from another checkout
#
# Each wrapper gets its own directory: every one ships a compilation_metadata.json,
# and the generated module resolves its .so sibling-first, so wrapper and library
# travel together. sqlite also has Tier-1 IR slices (slices/*.ll) that its wrapper
# loads from next to itself; without them it falls back to ccall, so they travel
# too.
#
# imgui and glfw MUST share one directory. Glfw.jl dlopens the libglfw.so next to
# itself, and libimgui.so's RUNPATH starts with $ORIGIN, so imgui's own DT_NEEDED
# libglfw.so resolves to the same file. GLFW state is process-global: with two
# copies mapped, glfwInit on one does not initialise the other, and the window
# FeedReader creates would mean nothing to imgui's GLFW backend.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hub="${HUB:-$(cd "$here/../.." && pwd)}"

gen() { sed -n 's/^const BUILD_GENERATOR = "\(.*\)"/\1/p' "$1"; }

vendor() {   # vendor <package> <dest dir> <Wrapper.jl> <lib.so>
    local src="$hub/packages/$1/julia" dst="$here/lib/$2"
    for f in "$src/$3" "$src/$4" "$src/compilation_metadata.json"; do
        [[ -f "$f" ]] || { echo "missing $f — build and wrap packages/$1 first" >&2; exit 1; }
    done
    mkdir -p "$dst"
    cp -f "$src/$3" "$src/$4" "$dst/"
    # imgui and glfw share lib/gui/: keep glfw's metadata under its own name.
    if [[ "$1" == "glfw" ]]; then
        cp -f "$src/compilation_metadata.json" "$dst/glfw_compilation_metadata.json"
    else
        cp -f "$src/compilation_metadata.json" "$dst/"
        if [[ -f "$src/thunk_manifest.json" ]]; then cp -f "$src/thunk_manifest.json" "$dst/"; fi
    fi
    # Ahead-of-time thunks travel with the wrapper; a stale copy from an earlier
    # AOT build would be loaded against a new library, so drop it if upstream has none.
    local thunks="${4%.so}_thunks.so"
    if [[ -f "$src/$thunks" ]]; then
        cp -f "$src/$thunks" "$dst/"
    else
        rm -f "$dst/$thunks"
    fi
    if [[ -d "$src/slices" ]]; then
        rm -rf "$dst/slices"
        cp -r "$src/slices" "$dst/slices"
    fi
    echo "  $3  RepliBuild $(gen "$dst/$3")  -> lib/$2/"
}

echo "vendoring into $here/lib"
vendor curl   curl   Curl.jl   libcurl.so
vendor expat  expat  Expat.jl  libexpat.so
vendor sqlite sqlite Sqlite.jl libsqlite.so
vendor imgui  gui    Imgui.jl  libimgui.so
vendor glfw   gui    Glfw.jl   libglfw.so

# The check that matters: imgui's libglfw must be the vendored one.
resolved="$(ldd "$here/lib/gui/libimgui.so" | awk '/libglfw/ {print $3}')"
if [[ -z "$resolved" || "$(realpath "$resolved")" != "$(realpath "$here/lib/gui/libglfw.so")" ]]; then
    echo "libimgui.so resolves libglfw to '$resolved', not lib/gui/libglfw.so" >&2
    exit 1
fi
echo "  libimgui.so -> $resolved"
echo "Restart Julia (and let FeedReader precompile again) to pick them up."
