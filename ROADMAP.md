# Ollama Benchmark — Roadmap

## V3.8 — accepted Alpine golden-image direction (2026-12-15 UTC)

[ADR-0002](docs/adr/adr-0002-alpine-functional-vm.md) is the canonical current functional-execution architecture and delivery sequence. One prebuilt Alpine guest on QEMU across Windows/Debian/Ubuntu hosts; native Ollama and PowerShell; no Bubblewrap or guest provisioning at runtime. Embed image and lock in existing single self-extracting PS1. Prior native sandbox plans and guest comparisons are historical/superseded where conflicting; preserve safety, scoring, final gates and historical evidence. Implementation pending; prioritize executable RC1 and physical Windows 10 test.


This document preserves long-term product ideas independently of the operational handoff. For the current implementation plan, priorities, and execution status, see [HANDOFF.md](HANDOFF.md) and [V3.8 plan](docs/V3.8-PLAN.md). These exploratory ideas do not change the approved development sequence.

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

Recorded 2026-12-05. Exploratory backlog only, not an approved implementation milestone. Evaluate only after G1–G3 have been completed and reviewed, within G4 and subject to user prioritization. Keep the current Ollama campaign, PowerShell delivery, second-notebook evaluation and native CLI direction unchanged.

- Investigate [openset-llm](https://github.com/opensetlabs/openset-llm) for CPU-oriented inference on memory-constrained hardware, [xOllama](https://github.com/mann1x/xollama) for alternative quantization support, and [llama.cpp](https://github.com/ggml-org/llama.cpp) as a reference runtime (including relevant PrismML forks). Keep official Ollama as the initial baseline.
- Evaluate PrismML Ternary Bonsai-2-27B and related ternary formats (including PQ2_0 and PTQ1_0), particularly whether larger models can deliver useful coding quality and acceptable speed on modest notebooks. Reverify model provenance, licenses, exact quantization support, hardware requirements and published performance claims before downloading or integrating. Vendor-reported 27B/8 GB and 17–20 tokens/s results are hypotheses to test, not measurements from our machines.
- Track official Ollama support for ternary GGUF formats ([upstream issue #18521](https://github.com/ollama/ollama/issues/18521)); prefer official support if available. Recheck Windows-native availability and WSL 2/Docker prerequisites; account for virtualization overhead separately. Do not replace the installed official Ollama or require Docker/WSL for the existing benchmark.
- Explore optional inference-runtime adapters with capability detection, normalized workload interfaces and explicit runtime/model/version/digest/quantization provenance. Compare CPU-only, GPU and hybrid modes only where supported, without assuming equivalent placement controls or APIs across engines.
- Measure model storage, peak host RAM and dedicated/shared VRAM, prompt processing, generation tokens/s, time to first token, context retrieval, functional coding quality, stability and resource recovery. Investigate energy per workload/token where reliable measurement is possible. Use matched workloads and settings, preserve failed-run denominators, and distinguish runtime effects from different model weights/quantization and virtualization effects.
- Preserve hardware eligibility screening, disk/RAM guards, checkpoint isolation, privacy-safe exports and reproducibility. Include the runtime identity in result and checkpoint compatibility rules; never mix these exploratory results into the legacy campaign. Consider whether the native Go core can support optional backends without coupling the upstream Ollama subcommand to unrelated runtimes.

Source: [original roadmap entry, 2026-12-05](https://github.com/pitinga/ollama-benchmark/blob/1b8b62b27fefb1bb3980cff17cd19baef661bc4f/HANDOFF.md#64-future-ideas--alternative-inference-engines-and-ternary-models-deferred). Restored in this dedicated root roadmap on 2026-12-08.

## V3.9 — separate benchmark execution from model catalog generation

**Status:** Owner-approved roadmap direction (2026-12-11); implementation deferred until V3.8 is completed and reviewed.

**Decision:** Supersede the previously proposed standalone V3.8.1 provenance redesign. V3.9 will concentrate on benchmark execution. Move the existing discovery, collection, classification, source/license audit and hardware-independent GGUF metadata preparation code into the existing independent [pitinga/ollama-model-catalog](https://github.com/pitinga/ollama-model-catalog) repository. Reuse the work already implemented in V3.8 rather than rebuilding it.

| Project | Responsibility |
| --- | --- |
| ollama-model-catalog | Discover models, collect and audit metadata, identify families and variants, deduplicate manifests and aliases, maintain provenance and publish a compact versioned catalog. |
| ollama-benchmark (V3.9) | Consume the published catalog, provide high-level family selection, screen the actual local hardware, navigate model branches, run performance and quality benchmarks, apply adaptive pruning and consolidate reproducible results. |

### Catalog direction

- Publish a compact hierarchical JSON organized by family, generation, variant, parameter size and quantization, with common metadata inherited where appropriate. Favor the family-first structure (for example, Qwen → Qwen 2.5 → general/coder → 0.5B/1.5B/3B/7B → quantizations). Study the exact schema, ordering and MoE representation before implementation; do not equate total parameter count with computational cost.
- Allow the Benchmark user to select one or several families (for example Qwen, Gemma or both), optionally narrowing to generation/variant. The adaptive executor traverses the selected branches; new catalog entries should not require hard-coded menu changes.
- Study periodic GitHub Actions generation and incremental refresh: collect only new or changed model manifests where possible, reuse digest-addressed evidence, identify aliases and unavailable models, and retain the last successfully validated publication. Determine update cadence, publication mechanism and size target during the V3.9 design.
- Publish compact audited technical metadata sufficient for local eligibility screening without repeating bulk source investigations or downloading hundreds of MiB of metadata at each benchmark start. Preserve immutable model identities, catalog/schema version, SHA-256, source confidence and auditable evidence separately from the compact consumer payload.
- Transfer the unresolved definitive provenance work for the 35 temporarily name-classified sources into the catalog project. Keep the 197 previously investigated sources distinct, distinguish documented distribution from exact upstream weight identity, and retire temporary V3.8 rules only when replacement evidence and regression coverage are adequate.
- Maintain trust boundaries: verify the consumed catalog and actual manifest/model digest, apply local RAM/disk/runtime/geometry guards and current licensing policy, and preserve campaign reproducibility and historical results. A centrally audited candidate is not automatically a benchmark success or a guarantee of local hardware fit.

### Migration boundary

Finish V3.8 using its current approved approach. In V3.9, inventory and migrate catalog-side code, fixtures and evidence; establish the versioned producer/consumer contract and compatibility tests before removing duplicated discovery/audit responsibilities from the Benchmark. Benchmark performance and quality criteria, model-store safety and release gates remain unchanged. No V3.9 code migration, repository setup, schedule activation or release is authorized by this roadmap entry alone.

## Architecture and Clean Code review backlog (2026-12-14)

**Status:** analysis and prioritization only. Reliability corrections approved and implemented separately: see [review disposition and verification](docs/V3.8-REVIEW-RELIABILITY-CYCLE.md). No blanket refactoring or architecture migration authorized.

- A1: inventory dot-sourcing dependency graph, declare public/internal APIs and isolate callback/logger state; test module ordering, scopes and packaging before any psm1 extraction.
- A2: unify OLLAMA_MODELS precedence and exact executable identity at appropriate boundaries; preserve protected-store path and live resource rechecks.
- A3: extract focused platform adapters and hash-verified repository readers, keep acquisition/recovery and ownership transactions intact; test Windows cross-session and non-elevated behavior.
- A4: separate cohesive responsibilities and improve readability incrementally; coordinate catalog classification and metadata boundaries with V3.9, no duplicate migration effort. Do not split by file size alone, apply global formatting, change acceptance or disable analyzer checks.

## V3.8 — Phase C independent functional evaluation review (2026-12-14)

**Status:** REV-05 suspended by owner; architecture proposal under review, implementation and release scope not approved. See [Phase C architecture](docs/V3.8-PHASE-C-ARCHITECTURE.md). Retain the default local PowerShell/Ollama-only contract. Proposed separate generation and isolated test execution with versioned local file jobs and verified returned receipts; preserve adaptive screening, highest qualified context, independent retrieval/heuristics, corpus provenance and no scoring of deferred tasks. No external transport, worker or new infrastructure selected. Do not resume RocketMQ repair until design and relevant scope decided. Existing release gates remain unchanged.

### Native sandbox provider POC (owner approved 2026-12-14)

[Design and qualification plan](docs/V3.8-NATIVE-SANDBOX-POC.md). Cross-platform native Windows and Linux candidate providers, no mandatory Docker; keep evaluator independent from generation and provider selection. Increment 1 is read-only prerequisite inventory and contract tests, not isolation approval. Actual provider enforcement, runtime equivalence, RAM budget and packaging remain pending. No unsafe execution fallback, no weakening release gates, REV-05 remains suspended.
