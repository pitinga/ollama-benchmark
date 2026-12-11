# Ollama Benchmark — Roadmap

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

## V3.8.1 — definitive provenance for the 35 residual sources

Deferred by owner on 2026-12-11 until after V3.8 benchmark completion. Replace the temporary `OWNER_APPROVED_NAME_REGEX_V38` path with compact, independently verifiable developer/scope evidence and a scalable content-addressed evidence store. Revisit all 35 residual sources (197 previously investigated remain separate), distinguish official distribution from exact tensor identity, preserve historical decision confidence, and remove temporary rules only after equivalent or better verified coverage and regression tests. Do not delay V3.8 benchmark execution or broaden the approved developer/general-coding policy. See [CAT-02 plan](docs/V3.8-CATALOG-SELECTION-PLAN.md).
