# Generator bug: when the name screen generates a wrapper twice, a failed AOT thunk stage is not reported, and `wrap` quietly writes a JIT wrapper

> **STATUS:** FIXED in RepliBuild.jl `f06d448f` "Report a failed AOT thunk
> stage once, whichever generation ran it" (in `main` at `f08cb03e`).
> Verified 2026-12-13 only as far as the repro still reaches: its AOT stage no
> longer fails, because the trigger it used (a duplicate destructor thunk,
> packages/concurrencpp/GENERATOR-template-destructor-thunk-twice.md) was
> fixed in `aabc55ff`. Rerun on a scratch copy, both the control and the
> repro now dispatch AOT, so the two `@test` lines that expected a JIT
> fallback fail and the `@test_broken` is not reached as a failure: the
> reporting path itself was not exercised here. The engine's own test
> (`test/test_thunk_manifest.jl`, a stand-in stage that fails, one and two
> generations) covers it; read, not run. yamlcpp with
> `templates = ["YAML::detail::iterator_base<…>"]` restored now writes
> `aot: libyamlcpp_thunks.so (648.8 KB)`.
> **PACKAGE:** yamlcpp 0.9.0 (`56e3bb55`)
> **STAGE:** wrap (`_screened_generations` holding each generation's log,
> with the AOT stage run in the first generation only)
> **BLOCKS:** nothing by itself. It hides another failure: with
> `aot_thunks = true`, a package whose AOT stage fails gets a JIT wrapper and
> no word of it in the wrap's output. On yaml-cpp the hidden failure
> (`packages/concurrencpp/GENERATOR-template-destructor-thunk-twice.md`)
> also kills the JIT module, so the first sign was every Tier 2 call failing
> at load, with the wrap having reported success.
> **HUB PIN:** none.
> **ENGINE AT:** RepliBuild.jl `445401be` (read only)

## Triggered by

Two things in one wrap:

1. the AOT stage fails (any reason; here a `[types] templates` class whose
   destructor is also a wrapped function, concurrencpp's report), and
2. the name screen generates the wrapper a second time, which it does when a
   library name collides with a Julia binding (a record named `Exception`:
   "names: generating again: 1 library name(s) the wrapper's own text does
   not use keep their spelling (Exception)").

yaml-cpp has `class YAML::Exception`, so every yaml-cpp wrap generates twice.

## Symptom

`repro/aot-failure-silent/run.jl` (`expected-output.txt`) wraps the same
failing fixture twice, without and with a `struct Exception`:

```
control (screen runs once): dispatch JIT; warned: true; second generation: false
repro (screen runs twice): dispatch JIT; warned: false; second generation: true
```

The control's wrap logs

```
┌ Warning: AOT MLIR compilation failed.
│   exception = ErrorException("Failed to parse MLIR module (87 lines). ... redefinition of symbol named ...")
└ @ RepliBuild.ThunkBuilder .../src/Builder/ThunkBuilder.jl:193
┌ Warning: AOT thunks were not compiled, so libaotloud_thunks.so is absent; emitting JIT dispatch
└ @ RepliBuild.Wrapper .../src/Wrapper/Generator.jl:1831
```

and the repro's logs neither; its only line about AOT is
`aot: Generating MLIR thunks...`.

On yaml-cpp (this recipe with `[types] templates` of the two
`iterator_base` specializations, tried and then left out, see the recipe's
comment): the wrap printed `aot: Generating MLIR thunks...`, no
`aot: libyamlcpp_thunks.so (… KB)` line and no warning, ended
`wrap: Yamlcpp.jl`, and `julia/` had no `libyamlcpp_thunks.so`. Loading the
wrapper then:

```
┌ Error: Failed to initialize JIT for libyamlcpp.so
│    Failed to parse MLIR module (8294 lines).
│    error: loc(".../packages/yamlcpp/.debug/mlir/jlcs_f3877b977059f85f.mlir":8282:1): redefinition of symbol named '_ZN4YAML6detail13iterator_baseINS0_14iterator_valueEED2Ev'
ERROR: LoadError: JIT not initialized. Root cause: libyamlcpp.so: Failed to parse MLIR module (8294 lines).
```

## Pipeline stage (read only)

- `src/Wrapper/NameScreen.jl:1401-1420` (`_screened_generations`): "What a
  generation logs is held and released only for the one that stood". The
  first generation's held logs are dropped when it does not stand.
- `src/Wrapper/Generator.jl:1800-1804`: the AOT stage is memoized per thunk
  set (`staged`), and `:1826-1838`: on `AOTStageFailed` the generator sets
  `aot_stage = nothing` and regenerates as JIT. Both the stage's own
  warning (`ThunkBuilder.jl:193`) and the fallback warning
  (`Generator.jl:1831`) are logged inside the first generation, so they are
  among the logs dropped; the second generation runs with no AOT stage and
  has nothing to say.

## What would settle it (not done; engine is read-only from the Hub)

Log the AOT outcome outside the held block (it is a property of the wrap,
not of one generation's text), or carry a failed stage's messages into the
generation that stands. Test: the two fixtures above; both must warn.

## Checked here

- yamlcpp 0.9.0 (`YAML::Exception`), with the `templates` lines; the recipe
  as delivered has no AOT failure (`aot: libyamlcpp_thunks.so (579.7 KB)`).
- Not checked: which other Hub packages both generate twice and set
  `aot_thunks` (any package with a record named like a Base binding).
- 2026-12-13, yamlcpp at `f08cb03e`: the templates line is back in the recipe
  and the AOT stage succeeds, so nothing is left to report; see STATUS for
  what the repro can and cannot show now.
