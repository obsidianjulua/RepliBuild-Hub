# RepliBuild-Hub

John's library of C, C++ and Rust libraries wrapped for Julia by RepliBuild.
Each package is `packages/<name>/` (a `replibuild.toml` recipe pinned to an
upstream commit, its tests, and the generated `julia/` wrapper) and is listed in
`index.toml`. The engine that builds them is RepliBuild.jl, checked out beside
this repo at `../RepliBuild.jl`.

## Classify first: library-specific or engine

Before anything else, every bug, gap or unknown found here gets one of three
labels. Decide the label before you change anything, and say it in the report.

**The test:** would another library with the same C, C++ or Rust feature hit
this? If yes, it is an engine problem, even if this is the only package that
shows it today. Name the feature that triggers it, not the library.

### Library-specific

The cause is this library's own code or this package's own files: its recipe,
its tests, its upstream source, or how the library must be used.

- Where it goes: the package's `replibuild.toml`, its tests, or a note in the
  package. Recipe and test changes are made only when John asks. Otherwise
  record them.
- Examples from the 4.6.1 audits:
  - lua's recipe asks for `["Any"]` as a variadic type for `%p`;
  - cjson's recipe wraps none of `cJSON.h`'s macros;
  - libvterm's recipe says its color macros cannot be wrapped;
  - libvterm segfaults if `vterm_keyboard_key` runs before
    `vterm_obtain_state`. That is libvterm's own precondition, not a binding
    bug.

### Engine

The cause is a mechanism in RepliBuild that any library with the same shape
would hit.

- Where it goes: a report at `packages/<pkg>/GENERATOR-<short-issue>.md` in
  the package that exposed it. It is never an edit to RepliBuild.jl.
- Proof: a minimal hand-written repro with the library removed reproduces it.
- Examples from the 4.6.1 audits:

  | Finding | Triggered by |
  |:--|:--|
  | `member_offset` keys disagree with a renamed field | a member named after a Julia keyword (`type`, `end`, …) |
  | bitflag-enum parameters refuse a plain `0` | a flag enum used as a parameter type |
  | anonymous enums are dropped | `enum { A, B };` |
  | `"Any"` is accepted as a variadic slot type | any `[wrap.varargs]` entry that uses it |
  | `__init__` indentation, empty forward-declaration banner | every C wrapper (seen in lua, cjson and libvterm) |

- One mechanism is one report. When a later package shows a mechanism that is
  already reported, cross-reference that report and add the new package to its
  **Checked here** list. Do not file it again.

### Unclassified

You cannot tell yet. Label it unclassified, say what would settle it (a repro
without the library, a C program against the header, reading the engine
stage), and change nothing on either side until it is settled.

### No workarounds

An engine gap is not pinned around in a recipe or a test, and an engine
problem is not reworded as a recipe fix. Report it and leave the package as it
is, unless John says otherwise.

The `hub-wrap` skill's buckets fit under these labels:

- **Bucket A** (library residue: macros, varargs, excludes) is library-specific.
- **Buckets B, C and D** (toolchain, structural gap, unbuilt feature) are engine.
  From the Hub they are reported, not fixed.

## Working rules

- **RepliBuild.jl is read-only from here.** Read its files and use read-only
  git (`log`, `show`, `diff`, `status`). Do not edit, fetch, pull, branch or
  commit there, and do not write output into that checkout.
- **A clean rebuild of one package** uses the engine's sweep tool. It cleans
  without deleting the source checkout, then builds, wraps, runs
  `test_deep*.jl` and `test.jl`, and puts the old `julia/` back if the rebuild
  fails:

  ```bash
  julia --project=../RepliBuild.jl ../RepliBuild.jl/test/tools/hub_sweep.jl . --only <pkg> --out <scratch dir>
  ```

  Always pass `--out`. Its default is inside the RepliBuild.jl checkout. A
  package's tests never call `clean` themselves.
- **Ask John before building freshly cloned upstream code** for a new package.
- **Commit only when asked.**

## Auditing a wrapper

An audit reads the generated source, on purpose without relying on the tests.

1. **Mechanical checks:**
   - `Meta.parseall` (no `:error` or `:incomplete` nodes);
   - `Meta.lower` on every top-level form;
   - `include` under `--warn-overwrite=yes`;
   - every exported name is defined;
   - docstring signatures match their definitions;
   - `llvm-as` on any `slices/*.ll`, and every slice file is referenced.
2. **Read the file** by section: header and `__init__`, enums, structs, layout
   tables, functions.
3. **Prove any doubt by running it.** Compare against what C does: write a small
   C program against the library's header for layouts and bitfields, and run
   the wrapper call that seems wrong. A doubt you have not run is not a finding.
4. **Classify each finding** (above), trace engine ones to the engine
   `file:line` (read only), and file
   `packages/<pkg>/GENERATOR-wrapper-audit-<version>.md`. Say what was checked
   and found clean, as well as what was found.
