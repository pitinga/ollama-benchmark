# Ollama Benchmark — Roadmap

## V3.8 — Consolidated Plan (2026-12-21)

- **Active branch:** `develop` (`main` stays on stable V3.7 `f6b2d35` until RC1 physical Windows 10 validation).
- **Performance & Pruning (`FRONTIER_POLICY_V2`):** `8K/64K` context frontier with **`10 t/s` branch cutoff** in Phase A (`Q2_K / q4_0`), precision/cache refinement in Phase B, and unified `1 GiB` reserve / `0.5 GiB` emergency RAM floor ([docs/V3.8-PLAN.md](docs/V3.8-PLAN.md), [docs/V3.8-FRONTIER-METHODOLOGY.md](docs/V3.8-FRONTIER-METHODOLOGY.md)).
- **Functional Quality Scope:** Retain all **22 cohorts (330 tasks) + 14 heuristics = 344 cases** ([docs/V3.8-QUALITY-PLAN.md](docs/V3.8-QUALITY-PLAN.md)); implementation/execution strategy under review.
- **Alpine VM Image Strategy:** Pending analysis of image size and whether to retain the Alpine VM image approach ([docs/adr/adr-0002-alpine-functional-vm.md](docs/adr/adr-0002-alpine-functional-vm.md)).
- **Superseded Docs:** Archived in [docs/archive/](docs/archive/) (`V3.8-NATIVE-SANDBOX-POC.md`, `V3.8-PHASE-C-ARCHITECTURE.md`, `V3.8-ROCKETMQ-1636-CONTROL.md`, `V3.8-PLAN-legacy-2k-64k-2026-12-06.md`, `HANDOFF-v3.4-v3.8-history-2026-12-21.md`).

For the current resumption checkpoint, see [HANDOFF.md](HANDOFF.md).

## Future ideas — alternative inference engines and ternary models

**Status:** Deferred / investigation only.

| Technology or topic | Objective |
| --- | --- |
| openset-llm | Evaluate CPU-oriented inference on memory-constrained hardware. |
| xOllama | Evaluate support for ternary quantization. |
| llama.cpp | Use as a reference inference runtime. |
| PrismML Bonsai-2-27B | Investigate larger models on modest hardware. |
| Multiple inference engines | Explore optional benchmark backends. |
| Energy efficiency | Investigate energy consumption per generated token and workload. |
| Ternary quantization | Track support in official Ollama. |
| Windows compatibility | Evaluate native execution and WSL 2/Docker overhead. |

### Scope and evaluation criteria

Recorded 2026-12-05. Exploratory backlog only, not an approved implementation milestone. Evaluate only after V3.8 PowerShell delivery and both notebook evaluations are completed. Keep official Ollama as the baseline; track ternary GGUF support ([upstream issue #18521](https://github.com/ollama/ollama/issues/18521)); defer native Go / upstream work until after both PowerShell evaluations.

## V3.9 — separate benchmark execution from model catalog generation

**Status:** Owner-approved roadmap direction (2026-12-11); implementation deferred until V3.8 is completed and reviewed.

**Decision:** Move discovery, collection, classification, source/license audit, and hardware-independent GGUF metadata preparation into [pitinga/ollama-model-catalog](https://github.com/pitinga/ollama-model-catalog).

| Project | Responsibility |
| --- | --- |
| ollama-model-catalog | Discover models, collect and audit metadata, identify families/variants, deduplicate manifests/aliases, maintain provenance, and publish a compact hierarchical versioned JSON catalog (`Family -> Generation -> Variant -> Size -> Quantization`). |
| ollama-benchmark (V3.9) | Consume the published catalog, provide family selection, screen local hardware, navigate branches, run performance/quality benchmarks with adaptive pruning, and consolidate reproducible results. |

### V3.9 research backlog — Magnitude (2026-12-25)

[Research and microbenchmark notes](docs/V3.9-MAGNITUDE-RESEARCH.md): investigate Seismic-style hardware profiling, calibrated pre-download decode estimates and advisory candidate ordering; optional Magnitude backend comparison. Owner approved recording research only. Preserve V3.8 scope and existing V3.9 catalog separation; implementation deferred until V3.8 acceptance.

### V3.9 research backlog — external tooling (2026-12-25)

[Comparative tooling research](docs/V3.9-TOOLING-RESEARCH.md): GGUF Parser, LLMFit, Magnitude, RooflineDiag, inference-calc, llama.cpp, LLM-Viewer, Vidur, llmspeed and other candidates. Investigate direct reuse, hardware microbenchmarks, predictive screening and calibration before implementing new components. Research only; no V3.8 scope changes.

### V3.9 research backlog — autonomous catalog and community evidence (2026-12-25)

[Catalog automation comparison](docs/V3.9-TOOLING-RESEARCH.md#catalog-wide-automation--follow-up) and [community benchmark research](docs/V3.9-COMMUNITY-BENCHMARK-RESEARCH.md): prioritize automatic discovery and adaptive real qualification without requiring model selection; investigate Local-Bench and LLMFit's GitHub PR/JSON corpus, offline distribution and calibration. Research only, no implementation or V3.8 scope change.

## Architecture and Clean Code review backlog (2026-12-14)

**Status:** Analysis and prioritization only; no blanket refactoring authorized.

- **A1:** Inventory dot-sourcing dependency graph, declare public/internal APIs, isolate callback/logger state before any `.psm1` extraction.
- **A2:** Unify `OLLAMA_MODELS` precedence and executable identity at boundaries; preserve protected-store path and live resource rechecks.
- **A3:** Extract focused platform adapters and hash-verified repository readers; keep acquisition/recovery and ownership transactions intact.
- **A4:** Separate cohesive responsibilities incrementally; coordinate catalog classification boundaries with V3.9.
