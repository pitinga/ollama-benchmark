# Project handoff — Ollama Benchmark

**Last updated:** 2026-12-05  
**Repository:** [pitinga/ollama-benchmark](https://github.com/pitinga/ollama-benchmark)  
**Current integration branch:** `main` — [PR #1](https://github.com/pitinga/ollama-benchmark/pull/1) merged at [fdb123c](https://github.com/pitinga/ollama-benchmark/commit/fdb123c9743074687b669b2b6a33920d808959e0) on 2026-12-05. The original feature branch is historical; start new work from current `main`.  
**Latest validated implementation at this handoff:** V3.7, commit [1fd84fa](https://github.com/pitinga/ollama-benchmark/commit/1fd84fa99278778b172e06fb8a970b544dbd6814), [CI run 47532605380](https://github.com/pitinga/ollama-benchmark/actions/runs/47532605380): 173 deterministic assertions on each of PowerShell 7.6.10 and 7.7.0, 346/346 total; syntax and blocking static-analysis checks passed.

> **Start here when continuing this project in another chat, agent, or development session.** This document records decisions, evidence, current implementation, limitations, and the next actions. It is a living handoff, not a release announcement. Update it after meaningful work. Verify the latest main commit, active PRs and CI before acting; the pinned implementation commit above is the snapshot described here. The README-only conflict was resolved while preserving the validated source tree; real-machine V3.7 recovery remains unconfirmed.

## 1. Mission and product direction

Build a free, open, reproducible benchmark that helps users choose and configure local Ollama models for their own hardware. The immediate use case is code review, refactoring, and multi-file software development, not autocomplete. The long-term goal is a community dataset of measured performance, functional coding quality, context capabilities, and stability across CPU/GPU/RAM configurations.

The benchmark should inventory the machine, screen a broad model catalog for plausible fits, download only candidates within resource budgets, measure actual behavior, recommend suitable models/settings, and export a privacy-filtered result for optional publication. A modest machine must not waste time downloading or attempting a clearly unsuitable 27B model. A powerful machine should be able to test larger models. A model being eligible for a trial is not a promise that it will fit, perform well, or be correct.

Project defaults and agreed preferences:
- Keep the default workflow simple: one PowerShell script, no mandatory arguments, 12-hour sessions, automatic resume when compatible.
- Implementation, identifiers, logs, comments, and repository documentation in English. User-facing conversation may be in Portuguese.
- Windows/PowerShell 7 first. Current target is PowerShell 7.7.0. Linux and macOS are future portability work, not implemented.
- Prefer reproducible, measured results, transparent limits, open datasets and open-source tooling. No mandatory paid services or ongoing infrastructure costs.
- No deletion of existing models; no persistent changes to the user's Ollama settings; no private repository access by the benchmark. Never disrupt unrelated Ollama clients.
- Keep performance, functional correctness, heuristic coding evidence, context retrieval and stability separate. Do not present lexical evidence as code correctness or GPU allocation as utilization.
- Preserve valid completed measurements across supported recovery operations; retain original raw evidence and provenance. Never silently mix incompatible model digests, hardware, protocol versions, or fixture revisions.

## 2. Immediate next action — recover the existing real campaign

The last user-provided results are from V3.4, after two stopped sessions. V3.7 is integrated into main, but **the user has not yet confirmed real-machine migration or resumed execution with V3.7**. Do not claim that the migration already occurred. The immediate priority is to finish the legacy campaign, not launch the expanded 30-model sweep or change its workload.

1. Preserve the original `ollama-benchmark-overnight` directory and backup ZIP. Do not delete checkpoints or edit state manually.
2. Confirm the previous benchmark process is stopped; start Ollama Desktop, close other Ollama conversations, and run `ollama ps`. Stop any unrelated cached model manually if needed; do not evict another user's active workload.
3. Download the [CI-validated V3.7 script](https://github.com/pitinga/ollama-benchmark/raw/1fd84fa99278778b172e06fb8a970b544dbd6814/Ollama-Benchmark.ps1) and save it as `Ollama-Benchmark-V3.7.ps1` alongside the original script (same parent directory as the output directory).
4. Run:

   ```powershell
   .\Ollama-Benchmark-V3.7.ps1
   ```

5. Expect a **new run ID** linked to the original, protocol version 3.4, implementation/engine version 3.7, 131 imported checkpoints, the original 11-model catalog and previous download accounting (~38.63 GiB). The two old sessions remain in the history; the new session should start as number 3. The old run's files must remain unchanged. The script checks the current pointer, stopped state, observed hardware/runtime/environment, rubric and record identities. If compatibility validation fails, stop and diagnose the exact reason; do not bypass it or destroy the backup.
6. Verify logs and state, including `LegacySourceRunId`, `ImportedRecords`, `ProtocolVersion`, `CompletedRecords`, and `Sessions`. Expect Phase 3 to skip equivalent records and retry the outstanding MiMo 9B 16K workload with the adaptive timeout.
7. If a session stops, rerun the exact same V3.7 file for another 12-hour budget. If complete, do not rerun unless intentionally starting a fresh campaign. A new campaign uses the hardware-selected catalog.
8. Ask the user for the updated full ZIP (or sanitized selected reports) and inspect actual new results before deciding whether to change the methodology or merge.

Status command (run in the same directory as the script):

```powershell
$root = ".\ollama-benchmark-overnight"; $run = (Get-Content "$root\current.json" -Raw | ConvertFrom-Json).RunId; Get-Content "$root\$run\state.json" -Raw | ConvertFrom-Json | Select-Object Version, ProtocolVersion, RunId, LegacySourceRunId, ImportedRecords, Completed, LastStatus, Phase, CompletedRecords, Updated | Format-List
(Get-Content "$root\$run\state.json" -Raw | ConvertFrom-Json).Sessions | Format-Table -AutoSize
Get-Content "$root\$run\run.log" -Tail 60
```

## 3. Test machine and actual evidence

Sanitized hardware and environment observed in the uploaded V3.4 environment report:
- Windows 10; Intel Core i7-1265U, 10 physical cores / 12 logical processors.
- 16,849,256,448 bytes of physical RAM (~15.69 GiB; nominal 16 GB).
- Intel Iris Xe integrated graphics, driver 32.0.101.7088. DisplayLink USB display devices are not additional discrete inference GPUs.
- Ollama 0.40.21, PowerShell 7.7.0. No discrete GPU in this machine.
- Earlier tests enabled Vulkan and iGPU support, single parallel request, flash attention, q8_0 KV cache, one loaded model, and 15-minute server keep-alive. The benchmark records observed client/environment settings; these are not proof of the server's effective configuration. Do not change settings during an unfinished campaign.
- Original disk constraint: approximately 64 GB available for the project; model-download budget 43 GiB with 15 GiB disk reserve, report volume reserve 5 GiB. RAM target reserve 2 GiB, emergency floor 1.5 GiB.

### 3.1 Early tuning baseline (before the overnight campaign)

The earlier small Qwen3.5 4B benchmark measured 26 configurations, 64/64 valid samples and no execution errors. In that run automatic 100% GPU placement with 8 threads was the preliminary winner; 4 and 12 threads were close. The retest at 8K measured about 8.68 generation tokens/s and 122.02 prompt tokens/s; 4K–32K tests used short prompts (roughly 54/516 tokens), not genuine long-context stress. Thus 16K was a plausible initial configuration, not a validated repository-scale context recommendation. See [historical baseline](docs/results/2026-12-04-iris-xe.md). Native hybrid placements were not necessarily faster than full GPU on this integrated GPU.

### 3.2 Legacy overnight campaign (V3.4)

Source: user-supplied `ollama-benchmark-overnight.zip` and terminal log, inspected 2026-12-05. The ZIP contains private local paths and is not committed to this public repository. Preserve it locally; request it again if raw evidence is needed. The following are sanitized observations, not a final ranking.

- Original run ID: `20261204-232905-378`.
- Phase: 3/8 (early repository context checks), incomplete.
- 131 authoritative configuration JSON records: 109 OK and 22 RAM_LIMIT. Status OK at configuration level does not imply that every coding answer is valid.
- DownloadBudgetUsed: 38.6304931640625 GiB; PendingDownload and OwnedModel null.
- Session 1: 2026-12-04 23:29:05 to 2026-12-05 03:41:00 (UTC-03), 113 terminal records; exit 3. Ministral 3B, automatic GPU (measured 100%), automatic threads, 8K context: three HTTP 500 runner disconnects on long prompts, despite ~5.9 GiB free after loading.
- Windows event 6008 reported an unexpected shutdown at 08:14:31; events 41/6008 logged around 09:46. The benchmark had already stopped at 03:41. There is no established causal link between the benchmark and the Windows restart.
- Session 2: 2026-12-05 10:13:36 to 11:21:47 (UTC-03), resumed 113 records and reached 131; exit 3. Ministral 3B succeeded at both 8K and 16K. Several 7B–9B models hit the memory floor/reserve, were unloaded, and RAM recovery was confirmed.
- MiMo V2.6 9B, CPU-only, 8 threads: at 8K, ~4,296 prompt tokens, prompt processing 13.874 tokens/s, generation 4.498 tokens/s, first text about 310 seconds. At 16K, all three requests expired at the old 420-second limit before text generation. This wasted about 21 minutes and stopped the entire campaign, although Ollama had been otherwise usable. The model had ~3.7 GiB RAM free after loading. This is a measured timeout, not proof of a permanent crash or lack of model capability.
- Cumulative active time approximately 5h20m across the two sessions; not a continuous wall-clock duration.

All 11 models attempted the 14 synthetic code-review fixtures. Preliminary evidence scores and long-context speed:

| Model | Valid coding answers / 14 | Heuristic evidence % | 8K generation tok/s | 16K generation tok/s |
|---|---:|---:|---:|---:|
| qwen3.5:4b | 14 | 42.86 | 7.640 | 6.550 |
| qwen2.5-coder:3b | 4 | 7.14 | 9.879 | 10.159 |
| granite4.2:3b | 13 | 26.19 | 8.039 | 7.118 |
| ministral-3:3b | 5 | 16.66 | 8.123 | 6.529 |
| qwen3:4b-instruct-2507-q4_K_M | 12 | 47.62 | 7.371 | 5.765 |
| qwen3.5:2b | 10 | 22.61 | 10.843 | 11.720 |
| qwen2.5-coder:7b | 11 | 39.29 | RAM limit | RAM limit |
| granite4.2:8b | 12 | 40.46 | RAM limit | RAM limit |
| ministral-3:8b | 6 | 32.14 | RAM limit | RAM limit |
| qwen3.5:9b-q4_K_M | 13 | 61.90 | RAM limit | RAM limit |
| mimo-v2.6:9b-q4_K_M | 4 | 19.04 | 4.498 | Timeout |

Source: ZIP `models-summary.csv` and `best-per-context.csv`; locale decimal separators normalized. Thirteen successful context groups passed their sentinel retrieval checks. Different actual input token counts, runtime placements and available RAM make this only a preliminary comparison. Qwen3.5 4B appears to be a useful balance, Qwen3.5 2B the speed candidate, and Qwen3.5 9B the strongest lexical-evidence candidate but memory-limited on this machine. **No definitive recommendation until the remaining phases and functional quality evaluations are available.**

## 4. Current benchmark architecture

Single executable `Ollama-Benchmark.ps1`, directly calls the local Ollama REST API (`/api/version`, `/api/tags`, `/api/show`, `/api/ps`, streaming `/api/pull` and `/api/generate`). No external API keys are required for local execution. Uses Windows CIM counters, sampled RAM, CPU/page statistics, disk reserves, and a keep-awake request.

Eight phases:
1. Prepare models and pilot placements; fallback to 4K/2K when necessary.
2. Fourteen synthetic coding-review fixtures (groups of three, round-robin across models; common 8K when possible, fallback cohorts separated).
3. Early context checks at 8K/16K/32K/4K, estimated prompt filling ~65% of the context, performance and exact two-sentinel retrieval.
4. Full hardware matrix, round-robin across eligible models: automatic GPU placement and 0–87.5% layer targets in 12.5% steps, automatic and representative thread counts up to the available logical cores. GPU layer requests are not utilization percentages.
5. Repeat the top four performance configurations with realistic longer prompts.
6. Stress 4K/8K/16K/32K contexts with up to two finalists.
7. Batch comparison: auto, 64, 128, 256, 512, 1024.
8. Thinking comparison on supported models.

Performance score estimates time for 512 input + 256 output tokens from measured prompt and generation rates; lower is better. Require the complete requested output for speed rankings. Recognized `done_reason` is mandatory, quality/retrieval require natural stop. Prompt lengths are estimates; report actual token counts. Quality uses structured JSON (issues, patch, tests), lexical rubric and PowerShell parsing; invalid or truncated answers receive no quality credit. Generated code is not executed. The 14 fixtures cover Java, Spring, JavaScript, TypeScript/Azure tasks, Gradle Groovy and Kotlin DSL, Azure Pipelines YAML, PowerShell, Bash, Docker, Kubernetes, vulnerability consolidation, GitHub Actions/OIDC and multi-file contracts. Actual code correctness is still unverified.

### Storage, recovery and safety

Output relative to `$PSScriptRoot`: `ollama-benchmark-overnight/<run-id>/`. Key files:
- `state.json`, session history, phase, owned model, cumulative budget, terminal record count. Parent `current.json` is a pointer, not the authoritative result.
- `records/<key>.json`: completed configurations, including raw prompts/answers and measured metrics. Key includes protocol version, phase, model name/digest, GPU, threads, context, variant, thinking, batch and ordered job hash.
- `in-progress/`, `in-progress/attempts/`, `in-progress/quarantine/`: partial attempts and rejected checkpoint records. Incomplete configurations are repeated as a group, not per sample, to preserve comparable measurements.
- `environment.json`, `quality-rubric.json`, `models/`, `model-notes.json`, `run.log`.
- `report.html`, `models-summary.csv/json`, `configurations.csv`, `samples.csv`, `quality.csv`, `best-per-context.csv`, `best-batch.csv`, `recommended/` Modelfiles. Generated Modelfiles are not applied automatically.
- V3.7 adds `hardware.json`, `candidate-plan.json` for new campaigns, and `public-results.json` for review before voluntary publication.

The same compatible script automatically resumes after 12 hours, a restart or a transient failure. Fresh 12-hour budget per invocation; no automatic re-launch. A completed campaign starts a fresh one. Hardware/runtime/settings/script fingerprint protects comparability. Per-file atomic saves and a single-instance lock; not a cross-file transaction. Corrupt individual records are quarantined and retested; corrupted state cannot safely reconstruct cumulative budget. Only owned model names may be unloaded, with cleanup and recovery checks; another client using the same model name cannot be reliably distinguished. RAM/disk guards are sampled, not hard OS quotas. Download consumption is a conservative volume-level high-water proxy, not exact per-blob accounting; unrelated writes may be charged and frees may mask growth. Do not disable the guards just to make a large model load.

Exit status: 0 completed with eligible results; 1 operational/safety failure; 2 normal time budget reached (resume); 3 persistent transient server/API failure (resume after correction); 4 terminal unsuccessful campaign with no eligible model (next run starts fresh).

### V3.7 recovery changes

- Explicit supported migration from stopped, compatible V3.4 campaign pointed to by current.json; copies data to a new directory, validates state/environment/rubric and each record, retains protocol 3.4 key/nonce semantics and all legacy sessions/accounting. Legacy files remain untouched. Current engine version is recorded separately in new rows. Unrelated versions or environments are not silently imported.
- Adaptive inference timeout 420–1800 seconds for longer prompts, based on matching previous measured prompt/generation rates and estimated input length; conservative context-dependent fallback if no measurement. Separate pull inactivity guard remains 420 seconds and pull attempt maximum one hour.
- Local inference timeout becomes TIMEOUT only after successful owned-model cleanup and verified server, model digest and resource health; no three repeated long timeouts. Repeated recognizable model-runner crashes can become UNSTABLE after bounded attempts and the same safety checks. Generic/ambiguous network or service failures remain resumable interruptions. Neither terminal failure enters the speed ranking. Safety/deadline/cleanup failures take priority.
- RAM_LIMIT checkpoints from the old campaign are retained. Reassessment under better resource conditions is a future explicitly versioned/retest policy; do not assume every prior failure will be retried automatically.
- V3.4 and V3.7 tests use compatible workload semantics for migration; nevertheless disclose different engine versions and timeout policy, especially for failure-rate comparisons.

### V3.7 fresh campaigns and public export

30 candidate tags in the internal catalog (the original 11 plus 19 additional tags):
- Original 11: the models in the real-results table.
- Additional: qwen2.5-coder:0.5b/1.5b/14b/32b; qwen3:0.6b/1.7b/4b/8b/14b/30b/32b; gemma3:1b/4b/12b/27b; deepseek-r1:1.5b/7b/14b/32b.

These are catalog candidates and conservative weight estimates, not a verified list of every available registry tag or a definitive model ranking. The old 11-model recovery scope is unchanged. New campaigns select potential fits using installed tag sizes when available, otherwise catalog estimates, total RAM minus reserve, and independently verified dedicated NVIDIA capacity from optional nvidia-smi. Integrated GPU memory is shared and must not be added to RAM. Per-configuration loading and actual RAM guards still decide eligibility. Candidate selection is saved for resume. Current dedicated VRAM detection is NVIDIA-only, does not aggregate multiple devices, and is not proof of actual Ollama GPU placement. AMD, Intel discrete and multi-GPU detection/admission need validation and extension. The 43 GiB download budget remains a conservative default and will need hardware/disk-adaptive policy for many larger models.

The public export is an allowlisted JSON with hardware identifiers, CPU/GPU/driver/OS/RAM, runtime version/options, benchmark/protocol version, model digests, configuration metrics, and summarized scores. It omits raw prompts, responses, local model path, host identifiers and raw errors by design. Review every export before publication; never upload raw environment/log/ZIP automatically. Audit the runtime-options allowlist and add regression tests for private data leakage. No public-results repository, website, submission service, or user run publication exists yet.

## 5. Implementation and validation history

| Version | Main changes | Verified CI / review |
|---|---|---|
| V1.x/V2.0 | Small single-model matrix, then multi-model direction; fixed obsolete PowerShell export flag | Real early laptop baseline |
| V3.0 | Overnight self-contained 11-model benchmark, reports and checkpointing | Initial script; superseded |
| V3.1 | 12-hour budget, adaptive thread list, Windows resource checks, smoke tests, CI and read-only review setup | 36 checks per PS version |
| V3.2 | 2 GiB target reserve / 1.5 GiB emergency floor; Copilot Action review | 39 checks per version; [first review run](https://github.com/pitinga/ollama-benchmark/actions/runs/47463679869), CONDITIONAL GO |
| V3.3 | Measured download accounting, robust checkpoint identity/import, retries, stricter quality validation, atomic reports | 58 checks per version; [second review](https://github.com/pitinga/ollama-benchmark/actions/runs/47465150186), NO-GO |
| V3.4 | Session history, resume/exit semantics, transient retry, owned model cleanup, strict speed/quality scoring | 83 checks per version; [third review](https://github.com/pitinga/ollama-benchmark/actions/runs/47466783065), CONDITIONAL GO; real campaign described above |
| V3.5 | Malformed JSON retries, no-eligible exit 4, missing-model cache, pull inactivity guard, strict done reason | 103 checks per version, [CI](https://github.com/pitinga/ollama-benchmark/actions/runs/47471006177); [fourth review](https://github.com/pitinga/ollama-benchmark/actions/runs/47470961933), CONDITIONAL GO (review snapshot preceded final JSON type fix) |
| V3.6 | Normalize explicit missing-manifest messages and classify pull status codes without relying on exception text | Included in passing V3.7 regression suite; no fifth independent review |
| V3.7 | Real-run fixes: migration, adaptive timeout, localized failure isolation; 30-model fresh catalog, hardware filtering and public export | [CI](https://github.com/pitinga/ollama-benchmark/actions/runs/47532605380), 173 checks per version (346 total); real migration and fresh-catalog-specific tests remain pending |

Independent Copilot reviews are archived under [docs/review/](docs/review/). Prior confirmed findings were progressively addressed; latest review had two Medium pull-classification issues fixed in V3.6, plus hardware/API hypotheses. There has been **no independent Copilot verdict for V3.6 or V3.7**. Passing the static analysis and deterministic mock suite does not establish a real unattended-run guarantee.

CI files: `.github/workflows/validate.yml`, `.github/workflows/copilot-review.yml`, `tests/Smoke.Tests.ps1`, `tests/mock_ollama.py`, `.github/copilot-instructions.md`, `docs/review/copilot-static-review.md`. Windows hosted CI parses scripts, probes Windows resource APIs, runs HTTP-mock behavioral assertions on default PS 7.6.10 and exact 7.7.0, and blocks PSScriptAnalyzer errors. Local smoke test: `pwsh -NoProfile -File tests/Smoke.Tests.ps1` (Python required). Review uses a read-only Copilot CLI workflow; archive its exact source revision and report, do not treat reviewer speculation as verified failures. Do not run real GPU benchmarks on ordinary hosted runners.

Remaining validation gaps: full end-to-end main execution, real Ollama cancellation and driver behavior, real V3.4→V3.7 migration, candidate screening/dedicated-VRAM and privacy-export-specific tests, resource recovery under OS pressure, true power loss, timing accuracy and physical multi-device coverage. Some selection decisions can vary across sessions if candidates or resources change; preserve provenance and test deterministic resume. No percentage code coverage claim is made.

## 6. Agreed roadmap

Priority order explicitly approved by the user on 2026-12-05: finish the current real evaluation first; then deliver a complete, validated PowerShell benchmark for a second, more powerful notebook and run/analyze it; only after both evaluations proceed with the remaining product roadmap and native Go port. Do not start the Go rewrite, upstream Ollama contribution, public database implementation or unrelated expansions before these gates are met. The exact second notebook hardware is not yet known; detect it at runtime rather than assume a configuration.

### Execution gates (mandatory order)

| Gate | Work | Completion criterion |
|---|---|---|
| G1 — Current notebook | Recover and finish the existing 11-model campaign on the Intel Iris Xe notebook using the already validated V3.7 recovery path. Analyze the full results and investigate actual failures. | Real completion, preserved checkpoints, final performance/context/stability and current lexical-quality report reviewed. No fresh 30-model campaign or change of protocol is required to finish this run. |
| G2 — Complete PowerShell version | After G1, consolidate relevant fixes, replace the fixed 30-model catalog with dynamic local-model discovery and family-tree pruning, and implement the approved 5/10 tokens/s screening in a complete, tested PowerShell 7 delivery (see section 6.4). Integrate the optional functional quality workflow (EvalPlus, Aider Polyglot, MultiPL-E) through a clear PowerShell entry point, with explicit prerequisites, isolated evaluation, separate scores and resumable state. Preserve the existing no-argument hardware benchmark experience. Check the targeted regressions, privacy export and actual hardware detection. Deliver the script and any required companion files with reproducible download/install instructions; do not claim a standalone PS1 if external Python/Docker/dataset assets remain required for functional tests. | A usable version approved for the second notebook; CI passed, known limitations documented, no loss of earlier measurements. |
| G3 — Second notebook | Run the complete PowerShell version on the more powerful notebook. Detect CPU, GPU, dedicated/shared VRAM, RAM and disk, screen the catalog automatically, measure eligible larger models and compare like-for-like workloads with G1. | User-provided actual results reviewed; hardware-specific findings and reproducible settings documented. |
| G4 — Remaining roadmap | Only after G1–G3, continue broader quality, recommendation engine, community results, portability and upstream integration as described below. | User-approved next milestone; do not infer authorization to implement every later feature immediately. |

The currently open functional-quality PR is existing work, not authorization to change the active V3.7 run. Its CI has passed the Windows and Linux unit jobs and Linux sandbox job ([run 47546774649](https://github.com/pitinga/ollama-benchmark/actions/runs/47546774649)). It remains unmerged; actual upstream datasets/model results and a complete PowerShell entry point remain pending. Preserve this work for G2 without prematurely merging, publishing or beginning the Go port.

### Product milestones

| Milestone | Deliverables | Status |
|---|---|---|
| R0 — Recovery | Resume 131 V3.4 checkpoints; adaptive timeouts; isolate unstable settings; complete current 11-model campaign | Code/CI done, real execution pending |
| R1 — Hardware-aware catalog | Dynamic official-library catalog, comparable family branches, hardware-aware screening and pruning, inventory and sanitized export | V3.7 fixed 30-model prototype implemented; dynamic catalog and 5/10 tokens/s screening approved for G2, implementation pending |
| R2 — Functional coding quality | Evaluate actual generated code against tests; preserve synthetic review fixtures; standardized versioned datasets and sandbox | Initial EvalPlus, Aider and MultiPL-E adapters in [PR #2](https://github.com/pitinga/ollama-benchmark/pull/2), CI passed; real dataset/model validation and PowerShell entry point pending (G2) |
| R3 — Multi-language quality | Extend functional evaluation to Java, JavaScript/TypeScript, and other supported languages; maintain PowerShell/Gradle/Azure/Kubernetes-specific checks | Initial Python/JavaScript tracks in PR #2; further languages after G3 |
| R4 — Recommendation engine | Combine eligible context, measured speed, valid functional score and stability; transparent Pareto comparisons / user workload profiles; no opaque universal score | Pending |
| R5 — Community results | Versioned public schema, submission validation, privacy review, deduplication and comparisons by hardware/model digest/protocol; static website or GitHub Pages with no required paid hosting | Pending |
| R6 — Advanced agent benchmarks | Separate agent+model+tools tracks for repository issue solving and terminal tasks | Pending |
| R7 — Platform/hardware breadth | Linux/macOS, AMD and Intel discrete VRAM, NVIDIA and multi-GPU validation, larger contexts/models, adaptive disk and matrix planning | Second Windows notebook under G3; broader platform work after G3 |
| R8 — Native cross-platform CLI | Independent Go executable and potential upstream `ollama benchmark` command | Deferred until G1–G3 complete |

### 6.0 Native CLI direction (deferred R8)

Goal: eventually run `ollama benchmark` natively across Windows, Linux and macOS. No public Ollama CLI plugin registration interface was identified in the preceding research; native integration depends on upstream acceptance. The project must remain independently useful if upstream declines. Avoid a long-lived fork or replacing/intercepting the user's installed `ollama` executable.

- R8.1: investigate the official [cmd/bench](https://github.com/ollama/ollama/tree/main/cmd/bench) implementation, APIs, licensing, current extension mechanisms and upstream [issue #14257](https://github.com/ollama/ollama/issues/14257) / [issue #1087](https://github.com/ollama/ollama/issues/1087). Reverify upstream status at that time.
- R8.2: design a portable Go core and incrementally port the validated PowerShell methodology, not an untested rewrite. Preserve workload identity, model digest, result schema, checkpoint integrity, resource guards, adaptive timeout, recovery, stability and comparability. Keep functional quality adapters optional and sandboxed; they may require Python/Docker even when the performance CLI is native.
- R8.3: test hardware/API behavior on Windows, Linux and macOS; AMD64/ARM64 builds and platform-specific hardware/memory/VRAM probes; compare outcomes to the two measured PowerShell baselines.
- R8.4: distribute a standalone `ollama-benchmark` executable through GitHub Releases with checksums, documented prerequisites and versioned schemas. No required paid service.
- R8.5: present evidence and design to the upstream Ollama community; get maintainer feedback before proposing an implementation.
- R8.6: if appropriate, propose a focused upstream PR for a native `ollama benchmark` subcommand. Candidate profiles include quick/full/quality/resume/recommend; command syntax is provisional, not an approved upstream API.

### 6.1 Public coding benchmarks to investigate

The previous conversation mentioned a benchmark used with Claude Code, but its exact identity was not established. Do not falsely attribute a specific result to Claude Code. Terminal-Bench and SWE-bench are plausible relevant agent-level suites. These are candidate upstream projects; verify current licenses (code, dataset and assets separately), supported languages, evaluation protocol and version pins before integrating or redistributing.

| Suite | Upstream | Proposed use |
|---|---|---|
| EvalPlus | https://github.com/evalplus/evalplus | First functional Python track, HumanEval+ and MBPP+, execute tests in a constrained sandbox |
| Aider Polyglot | https://github.com/Aider-AI/polyglot-benchmark | Multi-language coding/editing tasks with executable tests; evaluate whether harness behavior makes it an agent track |
| MultiPL-E | https://github.com/nuprl/MultiPL-E | Multi-language function-generation correctness |
| LiveCodeBench | https://github.com/LiveCodeBench/LiveCodeBench | Coding problem solving, temporal split and contamination analysis |
| SWE-bench | https://github.com/SWE-bench/SWE-bench | Real repository issue resolution; agent/harness track |
| Terminal-Bench | https://www.tbench.ai/ | Agent+model+terminal tools task completion, separate from model-only score |

First integration target: EvalPlus, with a small reproducible subset initially, pin upstream revision/dataset hash, fixed generation settings, transparent pass@1 denominator and timeouts, no data leakage to model prompts, distinct score from lexical evidence. Only execute generated code in an isolated, nonprivileged, resource-limited container/VM, no host secrets or personal files, no network, no Docker socket, read-only mounts where possible, time/CPU/memory/process/output limits. Treat sandbox hardening as a release gate, not an implemented feature. Confirm licensing and dataset provenance; a public GitHub repository alone is not sufficient evidence of redistribution rights. Keep raw test evidence and reproducibility metadata, with publication redaction. Add multi-language and real-repository suites after a trustworthy model-only baseline. Do not burden the ongoing V3.4 recovery with new workloads.

### 6.2 Public results design (proposal, not yet agreed in implementation detail)

Prefer an openly versioned JSON schema and a GitHub-based workflow (PR submissions + validation, static site if useful). Avoid mandatory backend infrastructure. Each result should identify benchmark engine version, workload/protocol revision, dataset/rubric hash, Ollama/runtime version, exact model tag and digest, quantization, CPU/GPU/driver, RAM and confirmed dedicated VRAM, context, GPU layers, threads, batch, thinking, actual token counts, rates, TTFT, latency, resource pressure, stability and valid/attempted functional tasks. Record configuration and failed-run denominators, not only successful winners. Distinguish measurements on heterogeneous hosts, multiple runs and protocol differences; never claim universal ranking across hardware based on one laptop. Allow users to select their hardware/profile and see comparable results with provenance and limitations. Require opt-in export submission; no automatic telemetry. Keep private raw run archives outside public Git.

### 6.3 Next engineering backlog

- Confirm actual migration and resume with the pinned V3.7 file and verify 131 imported records, unchanged originals and bounded timeout behavior. Analyze the new ZIP and update the results table.
- Review and test V3.7 candidate-plan logic for 8/16/32/64 GiB systems, CPU-only, iGPU/shared memory, verified dedicated GPU capacity, zero eligible candidates, unavailable GPU tools, installed tag sizes and partial disk budgets. Verify candidate tags and real model sizes before expanding the catalog further. Keep catalog identity/digest provenance.
- Add deterministic end-to-end workflow tests and migration regression cases using a sanitized real V3.4 fixture; test invalid/corrupt records, incompatible hardware, changed digest, state/pointer failure, interrupted copying, and zero/empty selected catalogs.
- Verify timeout estimate against the measured MiMo workload and refine if necessary. Preserve deadline, hard RAM, disk and ownership safety; verify actual server-side cancellation and cleanup after local timeout. Review fallback placement/retest policy for TIMEOUT, UNSTABLE and RAM_LIMIT rather than blindly repeating or permanently excluding all.
- Add privacy-export schema validation and adversarial tests; do not publish user paths, serials, machine names, account data, raw prompts/answers, or arbitrary environment values.
- Review CI results for all new targeted tests. Request another independent read-only review only when useful; preserve exact reviewed commit. Fix confirmed correctness/safety defects, not endless cosmetic changes.
- Design quality adapter and sandbox proof-of-concept for EvalPlus; document evaluation and licenses. Add Aider/MultiPL-E as appropriate. Keep existing synthetic review protocol separate.
- Design the public-results schema and submission process, and decide repository/layout with the user. Add hardware-specific recommendations only after comparable evidence is available.
- Merge/release only when the user authorizes it and real validation plus CI results support readiness. Do not confuse public Git commits, a merged PR, a tagged release, and local execution status.

### 6.4 Adaptive performance screening and family-tree pruning (next PowerShell version)

Decision approved by the user on 2026-12-06: replace the fixed 30-model limit for the next complete PowerShell delivery (G2) with a dynamic catalog of free-to-download, locally runnable models from the official Ollama library (https://ollama.com/library). Qualify families from smaller to larger comparable variants, and prune larger descendants when the best confirmed screening rate falls below the performance floor. Normal evaluation now requires at least **10 generation tokens/s**, superseding the previous 8 tokens/s proposal. Preserve G1 and its existing protocol/checkpoints; do not implement these changes in the ongoing campaign.

#### Performance screening policy

- Quick screen: fixed representative workload (~256–512 input tokens, 64 generated tokens), warmup, fixed seed/options, thinking disabled where supported. Measure CPU-only and automatic maximum GPU offload; verify actual placement rather than claiming 100% GPU. Probe a small number of hybrid/thread configurations when either endpoint is unsupported, borderline, unstable, or a mixed configuration may be competitive. Repeat noisy/borderline measurements. Use the best confirmed representative rate, not a single unusually favorable sample.
- Below 5 generation tokens/s: BELOW_PERFORMANCE_FLOOR; do not perform expensive phases and prune comparable larger descendants for the interactive profile after confirmation.
- 5 to below 10 tokens/s: reduced targeted evaluation; do not prune the branch solely for being in this band.
- At least 10 tokens/s: normal adaptive evaluation. At least 20 tokens/s is a desirable descriptive performance tier, not another exclusion gate. Preserve a configurable exhaustive/offline-quality override and record actual thresholds in the campaign manifest.
- Rank by practical latency as well as decode rate: prompt throughput, TTFT, load time, memory, actual tokens and representative context performance. Short-prompt performance does not establish long-context viability. Use progressive matrix refinement and repeat finalists; compare against the existing exhaustive results to quantify savings and missed optima.

#### Dynamic catalog and model-family tree

- Discover all eligible free-to-download local text-generating model families from the official library and their available local tags; do not impose a fixed 30-model cap. Exclude cloud-only/API-paid models, embedding-only or other incompatible modalities/tasks from the coding profile. Multimodal models supporting text generation can qualify. Free local availability is not a blanket open-source/commercial redistribution license; record license and restrictions. Community namespaces may be optional, not silently assumed exhaustively enumerated.
- Investigate supported catalog enumeration and tag/manifest metadata before implementing. The local installed-model inventory is not a complete remote catalog. If a supported remote enumeration API is unavailable, use a documented, versioned catalog snapshot/cache derived from the official library with provenance, refresh date and explicit coverage limitations; avoid claiming complete discovery after partial/network failures. Freeze catalog identity and eligibility decisions for resume, and refresh on a new campaign.
- Store family, version, architecture, tuning/variant, total and active parameter counts when available, quantization, backend compatibility, estimated/download size, digest and parent/branch relationship. Group like-for-like size variants in ascending size order, using a comparable baseline quantization (e.g. Q4_K_M where available and compatible); avoid duplicate aliases such as latest and explicit tags with the same model digest. Preserve distinct releases, dense vs mixture-of-experts (MoE), incompatible backends and materially different quantizations/tunings as separate branches. If metadata is insufficient to establish comparability, do not propagate a prune decision.
- Apply hardware memory/disk preflight before downloading. Test the smallest eligible variant in each comparable branch, then advance to larger siblings only while justified. A confirmed rate below 5 tokens/s prunes all larger comparable variants for the current hardware/profile, saving downloads and expensive tests. Larger parameter counts are a useful heuristic within a comparable branch, not a mathematical guarantee of slower inference: MoE active parameters, quantization, GPU placement, backend and architecture can change the ordering. Do not prune an independent branch because a different one failed. A failed load, timeout, transient API error or unstable configuration is not proof of sub-floor speed; distinguish those outcomes and apply separate safety/resource policies.
- Record measured low-speed node, reason, hardware, measurement evidence and descendants skipped by inheritance (SKIPPED_ANCESTOR_BELOW_FLOOR). Record other exclusions separately (e.g. HARDWARE_INELIGIBLE, UNSUPPORTED_PROFILE, DUPLICATE_DIGEST). Do not fabricate speeds or scores for unmeasured nodes. In reports, group by family/version and show nested size/quantization branches with measured status, speed, quality where evaluated, and the explicit cutoff node/reason for skipped descendants. Report discovered, eligible, measured, pruned and other excluded counts. Decisions are hardware/profile-specific, not permanent model blacklists.
- Validate discovery, aliases/digests, incomplete catalog metadata, branch construction, parameter and quantization ordering, dense/MoE separation, CPU/GPU/hybrid screening, exact 5/10 thresholds, pruning boundaries, overrides, restart/resume determinism, budget and resource safeguards. Test against previous exhaustive results before making default pruning claims. Preserve raw evidence and protocol identity.

Performance qualification is independent from functional coding quality; slow but accurate models may still be useful offline or on another machine. G1 must finish first; implement the adaptive catalog and screening in G2, evaluate the more powerful notebook in G3, and defer Go/upstream work until G4.

## 7. Instructions for a successor agent

Read this file, README, actual current branch script/tests, CI logs and archived reviews before making changes. V3.7 is integrated into main; PR #1 is merged. Start subsequent development from current main and use exact commit IDs. Check for user-provided newer logs and do not infer that an action completed merely because it was proposed. Keep the user informed, make verifiable changes and cite exact source/CI links. Do not silently restart the legacy campaign or replace its checkpoints. Enforce the approved G1 → G2 → G3 → G4 priority order; ask for actual current-run results before claiming completion of G1. No Go development before both PowerShell evaluations have been completed and reviewed. Keep this handoff current with the date, active branch, validated commit, actual user-run status, decisions, known blockers, and the next concrete command/task. Do not commit raw user ZIPs, private machine identifiers, credentials or proprietary code.

Suggested prompt to resume in any new conversation:

> Continue the Ollama Benchmark project from pitinga/ollama-benchmark. Read HANDOFF.md on main, verify the current branch and latest CI, and review the latest available real-run results. Continue from the first unfinished roadmap item without losing the existing campaign or changing approved decisions. Report any deviations or validation gaps.

## 8. Functional quality integration (development branch, 2026-12-05)

Active branch: `feature/functional-coding-benchmarks`, based on merged V3.7 main. Do not modify the user's active V3.7 file or checkpoint protocol. A new opt-in `quality/` companion provides initial EvalPlus HumanEval+ Python, Aider Polyglot Python whole-file exercises, and MultiPL-E JavaScript completion adapters. See [quality/README.md](quality/README.md) for prerequisites, source revisions, commands, security constraints, scoring and limitations. Default deterministic 5 tasks per suite, single attempt; independent per-suite pass@1 only for complete sets. The companion runs after hardware evaluation and supports measured settings via `--campaign`, with exact model-digest verification, isolated Docker evaluation, local checkpoints and independent score manifests. Original lexical rubric remains separate. No generated code runs on the host. No full leaderboard equivalence, no automatic user results publication, and no claim of hardened adversarial isolation. R2/R3 initial adapters implemented on this branch; actual upstream-dataset/model and physical validation plus additional languages (Java, TypeScript, etc.) remain pending. [CI run 47546774649](https://github.com/pitinga/ollama-benchmark/actions/runs/47546774649) completed successfully on Windows and Linux, including the Linux sandbox tests; PR #2 remains open and unmerged. Respect the approved G1–G4 gates in section 6. Continue this integration at G2, after the current real campaign is completed. Do not start the Go port. Keep the existing real V3.4→V3.7 recovery as R0 priority.
