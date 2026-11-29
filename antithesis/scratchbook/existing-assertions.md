---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: 2c09e9234ceec44bece831de657193f472512a5c
updated: 2026-11-04
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Consulted as leads for claimed guarantees.
---

# Existing Antithesis Assertions

No Antithesis SDK instrumentation exists in the codebase at commit `2c09e92` (search repeated 2026-11-04).

Search done: case-insensitive `antithesis` over `lib`, `test`, `config`, `mix.exs`, `deploy`, `examples`. No matches. `mix.exs` has no Antithesis dependency.

## SDK availability

Antithesis publishes SDKs for Go, Java, C, C++, JavaScript, Python, Rust and .NET. It has no Elixir or Erlang SDK. The SDK reference offers a low-level fallback API for languages without an SDK. Options for SUT-side assertions in Elixir:

1. Call the C SDK through a NIF or an `Exile`/`Port` helper.
2. Emit assertion events through the fallback API from a thin Elixir module (`SuperPi.Antithesis`) that becomes a no-op outside Antithesis.
3. Keep all assertions in the workload (Python, Go or Rust) and read state through the database and HTTP. This needs no SUT change.

The catalog marks each property as "workload-only" or "needs SUT-side hook". The topology file recommends option 3 first and option 2 for the hooks that the workload cannot observe.

## Open Questions

- Is the fallback API usable from the BEAM without a NIF? `(partial: SDK index confirms a fallback API exists; its wire format was not read)`
