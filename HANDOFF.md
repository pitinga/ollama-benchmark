# Project handoff — Ollama Benchmark

**Last updated:** 2026-12-06  
**Repository:** [pitinga/ollama-benchmark](https://github.com/pitinga/ollama-benchmark)  
**Current integration branch:** `main` — [PR #1](https://github.com/pitinga/ollama-benchmark/pull/1) merged at [fdb123c](https://github.com/pitinga/ollama-benchmark/commit/fdb123c9743074687b669b2b6a33920d808959e0) on 2026-12-05. The original feature branch is historical; start new work from current `main`.  
**Latest validated implementation at this handoff:** V3.7, commit [1fd84fa](https://github.com/pitinga/ollama-benchmark/commit/1fd84fa99278778b172e06fb8a970b544dbd6814), [CI run 47532605380](https://github.com/pitinga/ollama-benchmark/actions/runs/47532605380): 173 deterministic assertions on each of PowerShell 7.6.10 and 7.7.0, 346/346 total; syntax and blocking static-analysis checks passed.

> **Start here when continuing this project in another chat, agent, or development session.** This document records decisions, evidence, current implementation, limitations, and the next actions. It is a living handoff, not a release announcement. Update it after meaningful work. Verify the latest main commit, active PRs and CI before acting; the pinned implementation commit above is the snapshot described here. The README-only conflict was resolved while preserving the validated source tree; real-machine migration was subsequently confirmed (131 imported checkpoints). The exhaustive V3.7 campaign is now intended to be retired incomplete.

## V3.8 development checkpoint — 2026-12-06

Active feature branch: `feature/v3.8-adaptive`, based on main `da71e39b69bab8748be87edc0651c2616b02870e`. Initial pure policy module and deterministic tests added; [policy CI](https://github.com/pitinga/ollama-benchmark/actions/runs/47659711832) passed; [catalog CI](https://github.com/pitinga/ollama-benchmark/actions/runs/47659876898) and [historical-documentation CI](https://github.com/pitinga/ollama-benchmark/actions/runs/47660816131) passed. New output root is `ollama-benchmark-adaptive`; V3.7 script and its historical output remain untouched. Policy defines exact byte thresholds, repeated valid-rate evidence, representative-context quality admission, conservative comparable-branch identity and explicit unmeasured descendant status. No executable adaptive runner yet. Official-library link discovery and immutable SHA256-verified snapshots added in `adaptive/Catalog.ps1`; metadata enrichment, local/free text eligibility, digest aliases, coverage/live validation and runner integration remain pending. The uploaded final state/log confirm session 4 stopped at the time budget, phase 8/8, Completed=false, 1,047 terminal records. The supplied ZIP preserves all 131 original records byte-identically. Treat as the historical baseline; local archive persistence and no later invocation remain unverified. See [final inspected historical results](docs/results/2026-12-06-v3.7-historical.md). Branch audit: main and the historical overnight branch contain no other unintegrated work; PR #2 (head `5a6f3e0b4349836632fbb794bc1616e6be4a8524`, prior CI passed) was selectively imported into PR #3: all seven quality files and quality CI, plus ignore rules. No obsolete handoff/README changes were copied. Adapters are experimental development assets, not a V3.8 execution path yet; The companion now uses 1 GiB reserve, 0.5 GiB emergency monitoring during inference/container attachment, and an explicit provisional 1 GiB evaluator budget; tests added for exact boundaries. Representative-context gate, lock integration, measured evaluator footprint, scorer hardening and actual dataset/model validation remain pending. PR #2 remains open for provenance. Hardware admission and scheduler decision helpers added: conservative size plus buffer estimate, verified dedicated-only credit, disk/download guards, fair family ordering, CPU/auto endpoints and all-required-probe confirmation before pruning. Both PowerShell CI paths include new fixtures. Metadata foundation added: bounded public registry manifest-only fetch (no weight downloads), exact SHA256, descriptor-byte accounting, local tag/show identity verification, explicit completion capability and alias deduplication. Unknown remote capabilities and branch metadata remain unverified; no admission based on manifest alone. Next: remote config/capability/license verification, catalog enrichment wiring, live resource probes and actual inference/checkpoint runner; model-level qualification now uses the superseding strict 2K/4K/8K/16K/32K/64K ladder, bounded independent one-lever tuning, repeated 5/10 decisions, retrieval from 4K and functional eligibility only after 16K. Mock-driven tests exercise the full selection path. Live inference, checkpointing, quality invocation, bounded batch tuning and campaign entry point remain pending; this is not a runnable end-user benchmark. Official `/api/tags` is local inventory, not remote enumeration; HTML discovery intentionally reports observed/partial coverage rather than claiming exhaustive registry access. Catalog fixtures, imported functional CI (47661888460) and scheduler CI (47662027382) passed; memory, metadata and qualification CI pending. Do not launch a local run until G1 is confirmed and package validated. Go remains deferred.

### Superseding context ladder — 2026-12-06

User replaced the former 8K rescue/admission approach: start at 2K only; tune each fixed rung (GPU/CPU/threads/batch and supported future settings), advance only on repeated valid >=10 generation t/s, stop below 5 after confirmation; 5–<10 must optimize at current rung before stopping. Steps 2K/4K/8K/16K/32K/64K, no skipping. First successful 16K unlocks functional and heuristic coding; later failures retain 16K eligibility and prior results. Family pruning only on confirmed 2K below-floor evidence, never a later context or failed request. Eight unique alternatives per rung is a provisional implementation cap, plus initial endpoints and limited sub-floor confirmation at 2K (within that cap). No exhaustive search or smaller-context quality fallback. Implemented in pure policy/qualification with regression tests, live inference and CI pending. No change to V3.7 or memory thresholds.

### Functional handoff and expansion proposal — 2026-12-06

Added `adaptive/Functional.ps1` and Python `--adaptive-admission` path. After the ladder and release of the campaign lock, Python revalidates all four qualifying rungs, digest, version, 16K winning options, no overrides, and takes both benchmark locks. Initial adaptive cohort: 15 each of EvalPlus HumanEval+, Aider Python and MultiPL-E JavaScript; reject undersized bundles. Legacy mode unchanged. Live campaign entry, hardware/effective server profile binding, actual datasets and real inference still pending; no automatic end-to-end execution yet. User approved all 22 multi-language functional cohorts at 15 each plus all 14 original heuristic cases (344 total per qualified variant), documented in `docs/V3.8-QUALITY-PLAN.md`. Initial handoff CI passed (47666755525, 47666755468). Remaining 19 cohorts and live runner integration pending. Q3_K_M and Q2_K approved as priority comparison variants even if Q4 cannot fit; `adaptive/Compression.ps1` selects verified distinct counterparts, requires independent admission and qualification; scheduler integration and new CI pending.

### Approved time-saving policy — 2026-12-06

User approved adaptive early stopping, round-robin functional blocks of five, 0/5 suspension, mathematical ceiling <50%, no global exclusion by language, selective rescue, marginal tuning, early cancellation and batch reuse. Added `quality/adaptive_policy.py` and V3.8 functional v2 batch/checkpoint path, with tests for bounds, deterministic scheduling, same-language rescue, no infrastructure scoring, pending-generation reuse and foreign runner rejection. Initial rescue threshold >=3/5 in a same-language cohort is an engineering choice. Current hash selection not proven difficulty-balanced. New CI pending; live ownership, RAM/cleanup and full campaign integration remain pending. Performance marginal pruning now implemented in the ladder: two stagnant trials within one lever group under the same other settings, safe >=10.2 baseline, stable rates and explicit RAM/TTFT/prompt metrics; skips recorded. Qualified rates within 2% favor available RAM when comparable evidence exists. Streaming cancellation and quantization tradeoff stopping still to implement; runtime metrics and live validation pending. Approved full quality scope remains 344 maximum, not mandatory per variant.

### Live runtime foundation — 2026-12-06

Prior time-saving and compression CI passed. Added local-only bounded HTTP/NDJSON transport and native RAM probe (adaptive/Transport.ps1), plus real inference callback (adaptive/Runtime.ps1): injected conservative admission and journal, exact digest/local model checks, cold load and verified context/placement, repeated warm-runner speed, separate retrieval, minimum RAM/timing, unload/recovery and stop-on-uncertain-transport. Mock tests cover measurement, gating, ownership, cleanup and native memory probe. No live Ollama call here; CI pending. Checkpoint foundation now added (adaptive/Checkpoint.ps1): dual Windows locks, identity-bound immutable evidence, atomic flushed ownership journal, blocked interrupted resume, no reuse of deferrals, tamper/version/settings tests. Prior runtime/checkpoint CI passed (47670196905, 47670292525). Added integrated installed-only development pilot entry, fair scheduler, explicit conventional-architecture KV estimate, host/server identity, global ownership-journal guard, frozen installed catalog and atomic performance summary. Optional experimental functional handoff after locks released, with separate queue-traversal and completed-evidence status; deferred probes retried on resume. CI and live validation pending; do not treat as full V3.8. No automatic pulls, no persistent server changes, no final release. Streaming cancellation pending reliable incremental token counts. Historical files untouched.

### Restricted weight quantization scope — 2026-12-06

User superseded exploratory weight quantizations: Q4_K_M standard, Q3_K_M/Q2_K alternatives even if Q4 cannot fit, at most one Q5_K_M counterpart only after proven Q4 headroom. Exclude every other weight quantization. Policy and installed pilot queue enforced, Q5 requires verified matching metadata, qualified 16K and sufficient sampled RAM across winning rungs for actual size delta, 10% overhead, reserve and provisional 256 MiB margin. No Q5 with missing evidence. KV cache is independent: preferred q8_0, alternative q4_0, verified FA required for quantization credit; unchanged-server pilot uses explicitly unverified conservative upper bound only, no deliberate f16 experiment. Actual controlled cache profiles and remote scheduler still pending. Prior integrated pilot CI passed 47671733801; new CI pending.

### Advanced profile foundation — 2026-12-06

Restricted weight quantization CI passed (47672632651, 47672677061). Added adaptive/Advanced.ps1 and explicit Start-OllamaBenchmarkServer.ps1 diagnostic launcher, restricted q8_0/q4_0, Flash Attention requested, local-only, single parallel slot, fresh-log positive evidence parser, no existing process stop or persistent env mutation. Added bounded mmap/draft option planner and API encoding; Vulkan iGPU may force mmap in upstream 0.40.21. CI pending. Controlled diagnostic now accepts PID/version/executable/model-store-bound launcher manifest, per-probe fresh log offsets, strict verification before generation and afterward, no scores for unverified cache, conditional cache credit on subsequent freshly verified digest. Controlled functional replay explicitly blocked. Still need automatic advanced trials, profile switching/lifecycle, functional replay and actual runtime validation. No automated server start in the main entry and no claim of verified effective cache yet.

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

## 2. Historical V3.4 recovery instructions (superseded by V3.8 transition)

**2026-12-06 update:** V3.7 real migration succeeded: the latest inspected ZIP had 1,047 checkpoints at phase 8/8, including 131 byte-identical imported records; session 4 stopped at its deadline, exit 2. The user now prefers ending the slow exhaustive run. Preserve the entire run and any later checkpoints, do not mark it complete, and do not resume solely to finish remaining phases. The final uploaded log confirms session 4 stopped; any later local activity is not verified. See [V3.8 plan](docs/V3.8-PLAN.md). The following instructions document the previous recovery path only.

Before the successful V3.7 migration, the V3.4 campaign had two stopped sessions. The following was the approved recovery procedure at that time; it is retained for historical reference.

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

Priority order revised by the user on 2026-12-06: retire the exhaustive V3.7 campaign as an incomplete historical reference, develop and evaluate V3.8 on the current notebook, then deliver/run the complete PowerShell package on the more powerful notebook. Defer Go and remaining product work until both adaptive evaluations are reviewed.

### Execution gates (mandatory order)

Superseding user decision (2026-12-06): the incomplete V3.7 campaign can end as historical evidence. Do not force completion of slow models. Build V3.8 adaptive benchmark for the current notebook first, then the complete PowerShell delivery for the more powerful notebook, then the rest of the project. See [V3.8 implementation plan](docs/V3.8-PLAN.md).

| Gate | Work | Completion criterion |
|---|---|---|
| G1 — Retire V3.7 | Preserve historical V3.4/V3.7 evidence, stop current run safely | Local stop confirmed; archive incomplete run truthfully, no need to finish every phase |
| G2 — V3.8 current notebook | Implement dynamic catalog, adaptive family pruning, bounded performance tuning, quality only after acceptable speed, integrated functional workflow; run and review on current notebook | Validated package and actual V3.8 results reviewed; compare with historical V3.7 without mixing protocols |
| G3 — More powerful notebook | Deliver complete validated PowerShell package; run and analyze on the second notebook | Hardware-specific measurements reviewed |
| G4 — Remaining roadmap | Only after G1–G3, broader quality, recommendations, community results, native Go and upstream Ollama work | User-approved next milestone |

PR #2's existing functional adapters passed CI but are not merged. Incorporate them into G2 after validation, not into the running V3.7 script.

### Product milestones

| Milestone | Deliverables | Status |
|---|---|---|
| R0 — Recovery | Resume 131 V3.4 checkpoints; adaptive timeouts; isolate unstable settings; complete current 11-model campaign | Migration confirmed; V3.7 historical incomplete baseline, local stop pending confirmation |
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

V3.8 approved memory policy (2026-12-06): one policy for overnight and other benchmark runs. Target available physical RAM reserve = 1 GiB (1024 MiB); emergency floor = 0.5 GiB (512 MiB, approximately the requested 500 MB). Use the same two thresholds across stages and companion inference. Below the target, do not admit additional work; unload the benchmark-owned model and confirm recovery to at least the target before proceeding if a completed configuration violates the reserve. Below the emergency floor, cancel immediately, attempt bounded owned-runner cleanup, and stop the session if cleanup or recovery cannot be verified. Keep conservative workload-specific allocation estimates (including container memory and shared iGPU accounting), sampled RAM checks, paging measurements and disk guards; these thresholds are not hard OS quotas. Do not automatically reduce them further. No separate interactive-versus-overnight profiles or additional fixed TTFT/prompt-throughput cutoffs at this stage; record those measurements, retain bounded timeouts and resource checks, and retain the approved 5/10 generation tokens/s admission rules. The functional companion's existing 3 GiB admission and 1.5 GiB emergency checks must be reconciled to this common policy, while budgeting actual evaluator resources separately. Record policy in campaign identity and test exact boundaries, rapid pressure, cancellation, cleanup and recovery. This applies to V3.8 only; historical V3.7 thresholds and checkpoints remain unchanged.


- Quick screen: fixed representative workload (~256–512 input tokens, 64 generated tokens), warmup, fixed seed/options, thinking disabled where supported. Measure CPU-only and automatic maximum GPU offload; verify actual placement rather than claiming 100% GPU. Probe a small number of hybrid/thread configurations when either endpoint is unsupported, borderline, unstable, or a mixed configuration may be competitive. Repeat noisy/borderline measurements. Use the best confirmed representative rate, not a single unusually favorable sample.
- Below 5 generation tokens/s: stop progression at that rung after confirmation. Prune comparable larger descendants only for confirmed below-floor 2K qualification, not a higher context failure.
- 5 to below 10 tokens/s: bounded targeted optimization at the current fixed context rung. Try one-lever changes to threads, GPU/CPU/hybrid placement and batch; advance only if the best repeatable valid result reaches >=10. Do not prune solely for intermediate speed. Repeat on 2K/4K/8K/16K/32K/64K; no skipping. Provisional cap eight unique alternatives per rung.
- At least 10 tokens/s: normal adaptive evaluation. At least 20 tokens/s is a desirable descriptive performance tier, not another exclusion gate. No exhaustive/offline-quality override. Record actual thresholds in the campaign manifest; functional quality admission requires at least 10 confirmed generation tokens/s at the 16K rung with valid retrieval/stability; no smaller-context fallback.
- Rank by practical latency as well as decode rate: prompt throughput, TTFT, load time, memory, actual tokens and representative context performance. Short-prompt performance does not establish long-context viability. Use progressive matrix refinement and repeat finalists; compare against the existing exhaustive results to quantify savings and missed optima.

#### Dynamic catalog and model-family tree

- Discover all eligible free-to-download local text-generating model families from the official library and their available local tags; do not impose a fixed 30-model cap. Exclude cloud-only/API-paid models, embedding-only or other incompatible modalities/tasks from the coding profile. Multimodal models supporting text generation can qualify. Free local availability is not a blanket open-source/commercial redistribution license; record license and restrictions. Community namespaces may be optional, not silently assumed exhaustively enumerated.
- Investigate supported catalog enumeration and tag/manifest metadata before implementing. The local installed-model inventory is not a complete remote catalog. If a supported remote enumeration API is unavailable, use a documented, versioned catalog snapshot/cache derived from the official library with provenance, refresh date and explicit coverage limitations; avoid claiming complete discovery after partial/network failures. Freeze catalog identity and eligibility decisions for resume, and refresh on a new campaign.
- Store family, version, architecture, tuning/variant, total and active parameter counts when available, quantization, backend compatibility, estimated/download size, digest and parent/branch relationship. Group like-for-like size variants in ascending size order, using a comparable baseline quantization (e.g. Q4_K_M where available and compatible); avoid duplicate aliases such as latest and explicit tags with the same model digest. Preserve distinct releases, dense vs mixture-of-experts (MoE), incompatible backends and materially different quantizations/tunings as separate branches. If metadata is insufficient to establish comparability, do not propagate a prune decision.
- Apply hardware memory/disk preflight before downloading. Test the smallest eligible variant in each comparable branch, then advance to larger siblings only while justified. A confirmed rate below 5 tokens/s prunes all larger comparable variants for the current hardware/profile, saving downloads and expensive tests. Larger parameter counts are a useful heuristic within a comparable branch, not a mathematical guarantee of slower inference: MoE active parameters, quantization, GPU placement, backend and architecture can change the ordering. Do not prune an independent branch because a different one failed. A failed load, timeout, transient API error or unstable configuration is not proof of sub-floor speed; distinguish those outcomes and apply separate safety/resource policies.
- Record measured low-speed node, reason, hardware, measurement evidence and descendants skipped by inheritance (SKIPPED_ANCESTOR_BELOW_FLOOR). Record other exclusions separately (e.g. HARDWARE_INELIGIBLE, UNSUPPORTED_PROFILE, DUPLICATE_DIGEST). Do not fabricate speeds or scores for unmeasured nodes. In reports, group by family/version and show nested size/quantization branches with measured status, speed, quality where evaluated, and the explicit cutoff node/reason for skipped descendants. Report discovered, eligible, measured, pruned and other excluded counts. Decisions are hardware/profile-specific, not permanent model blacklists.
- Validate discovery, aliases/digests, incomplete catalog metadata, branch construction, parameter and quantization ordering, dense/MoE separation, CPU/GPU/hybrid screening, exact 5/10 thresholds, pruning boundaries, overrides, restart/resume determinism, budget and resource safeguards. Test against previous exhaustive results before making default pruning claims. Preserve raw evidence and protocol identity.

Performance and functional quality remain distinct metrics, but only models satisfying the practical speed gate enter quality evaluation. Retire V3.7 under G1, implement and run V3.8 on the current notebook under G2, then evaluate the more powerful notebook in G3. Defer Go/upstream work until G4. See [V3.8 implementation plan](docs/V3.8-PLAN.md).

## 7. Instructions for a successor agent

Read this file, README, actual current branch script/tests, CI logs and archived reviews before making changes. V3.7 is integrated into main; PR #1 is merged. Start subsequent development from current main and use exact commit IDs. Check for user-provided newer logs and do not infer that an action completed merely because it was proposed. Keep the user informed, make verifiable changes and cite exact source/CI links. Do not silently restart the legacy campaign or replace its checkpoints. Enforce the revised G1 → G2 → G3 → G4 order; do not require completion of the obsolete exhaustive V3.7 campaign. Confirm actual local stop/archive before claiming G1 done. No Go development before both adaptive PowerShell evaluations have been reviewed. Keep this handoff current with the date, active branch, validated commit, actual user-run status, decisions, known blockers, and the next concrete command/task. Do not commit raw user ZIPs, private machine identifiers, credentials or proprietary code.

Suggested prompt to resume in any new conversation:

> Continue the Ollama Benchmark project from pitinga/ollama-benchmark. Read HANDOFF.md on main, verify the current branch and latest CI, and review the latest available real-run results. Continue from the first unfinished roadmap item without losing the existing campaign or changing approved decisions. Report any deviations or validation gaps.


### Expanded adapter increment

Advanced profile CI passed (47674071006, 47674199665). Added opt-in expanded bundle (six cohorts, 90 tasks) with MBPP+ pinned upstream raw inputs/deserialization/special oracles, MultiPL-E Java compilation + enabled assertions, TypeScript compilation + Node 24. Isolated image recipes and positive/negative Docker controls added. CI pending; real pinned datasets, license checks and image reproducibility remain pending. 16 additional cohorts and 14 heuristics still pending; not ready for Copilot final review.

Original heuristic pilot integrated: all 14 exact original cases and rubric extracted from unchanged V3.7, independent 16K review checkpoints and heuristic summary, no generated-code execution. Explicit EnableHeuristicPilot or EnableFunctionalPilot, same runtime guards and controlled-profile revalidation. Per-case load/unload initially; actual notebook and CI pending.

CI follow-up: corrected Java container entrypoint python3 after attachment failure (TS/MBPP controls passed); fixed old mock readiness race by atomic port publication and validated port wait; added heuristic runtime control. Historical production script unchanged; revalidation pending.

Shared exercise adapter added (Aider Java/JS and Exercism Java/JS/TS), pinned committed files, single-source runtime subset with disabled learning tests enabled, distinct nonoverlapping same-language Aider/Exercism slugs, JUnit/Jest isolated evaluator and positive/negative controls. 11/22 cohorts implemented pending CI/actual upstream smoke. Remaining 11 cohorts pending, not review-ready.

Godot increment: 15 pinned MIT upstream cases (vendored data/license) + 15 original mobile fixtures, shared Godot 4.7.2 headless evaluator, official release asset digest build and all 30 positive/negative CI controls. Custom cases reuse headless checks rather than GUT/GdUnit4 to minimize dependencies. 13/22 cohorts; CI pending.

Groovy increment: pinned Exercism Groovy track at 7ca9fa68fa02aa27aee182836308dd51baa386e9, single-source tasks with learning-mode @Ignore removed, Groovy 4.0.24 / Spock 2.3 / Java 21 isolated evaluator. Expanded-v4 covers 14 cohorts (210 functional tasks), opt-in with --exercism-groovy after the preceding profile. Synthetic positive/negative controls added; actual upstream preparation and CI remain validation gates. Eight cohorts remain (Gradle and seven repository-level SWE cohorts). Java 21 is an evaluator dependency for this older Groovy track, not a change to the benchmark runtime.


## Current final-review gate

See [V3.8 review checklist](docs/V3.8-REVIEW-CHECKLIST.md) for the current scope, validation status and blockers. The active draft PR #3 has 14 of 22 functional adapters and all 14 original heuristic fixtures implemented; full dataset and live hardware validation remain open. Do not request final Copilot review or merge until the software acceptance gate is met.

Gradle increment: 15 original TestKit functional fixtures (12 Groovy DSL, 3 Kotlin DSL) with pinned Gradle 9.1.0/Java 25, genuine GradleRunner checks for task outcomes, up-to-date behavior, file contents, zip contents, lifecycle, dependency wiring and configuration cache. Expanded-v5 adds the 15th cohort (225 functional cases). Trusted runner inside read-only, network-disabled container, no host build execution. Provisional 1536 MiB container cap plus 512 MiB overhead = 2 GiB evaluator budget in addition to the unchanged 1 GiB reserve; 240-second minimum per Gradle evaluation, included in the original session deadline. All 30 reference/negative controls scheduled in dedicated CI job. Godot/Groovy CI completed successfully at 47677672530 / 47678037767. Seven SWE cohorts remain; real upstream data and live hardware validation remain open.

SWE increment: all seven suite identifiers and pinned real dataset ingestion (PolyBench Verified b3fca77b637379f0c01ad86d18753a7ac1998b53; Multi-SWE-bench 248f40688640af57eed4c739f2830b5ebe8877e6), SHA/size validation, repository/PR deduplication and deterministic candidate ordering. Restricted model-only existing-source patch contract, reviewed context from base commit only, exact per-instance local image ID, source/archive and patch path restrictions, offline image-local trusted test-result adapter, baseline transition and gold reference controls, resumable local preparation and final expanded-v6 gate requiring 15 verified tasks in every SWE suite. Budget 3.5 GiB above unchanged 1 GiB reserve (3072 MiB cap + estimated 512 MiB overhead); 600-second evaluation included in campaign deadline. No automatic image pulls/builds, no arbitrary upstream harness execution, no official leaderboard equivalence. Added synthetic container controls plus real pinned catalog CI; actual per-instance offline recipes, reviewed source contexts, 105 verified image-bound tasks and real controls remain unfinished. Do not count the seven SWE cohorts as completed. Restricted existing-source edits and explicit review exclude large/new-file/build/test changes. Missing/incompatible recipes are infrastructure pending, not model failures.

Reporting increment: consolidated local campaign-report.json/.md with every known model grouped by family, explicit measured/pruned/metadata-blocked/pending statuses, valid measured context rung metrics, actual elapsed probe time (including checkpoint replay evidence), current session budget, empirical remaining known-performance range only when supported, independent heuristic and manifest-bound functional scores/bounds. No missing result becomes zero. Optional -ExportSanitized produces local public-summary.json/.md with model/family pseudonyms, no prompts/answers/raw errors/paths/process or hardware identifiers. No automatic publication. Performance completion now remains false for METADATA_REQUIRED, PROFILE_UNVERIFIED or unconfirmed higher rungs; global catalog coverage is never asserted complete. CI tests added; actual notebook validation remains pending. Time range excludes unmeasured discovery/download/quality and is not a promised completion time.


### Latest continuation checkpoint

- Gradle TestKit: full functional workflow [47681293616](https://github.com/pitinga/ollama-benchmark/actions/runs/47681293616) succeeded, including all 15 reference/negative-control pairs. Current adapter-control coverage: 15/22 functional cohorts (225 cases) plus 14/14 heuristic fixtures (239/344 maximum cases). This is not full real-dataset or model validation.
- Seven SWE cohorts: shared isolated patch contract passed the synthetic container job in [47681841855](https://github.com/pitinga/ollama-benchmark/actions/runs/47681841855). Actual pinned catalog CI hit the preparation budget for a Svelte dataset asset; the follow-up retains the 128 MiB/file and 512 MiB total caps, prioritizes smaller assets across languages, records exclusions, and still requires at least 15 candidates per cohort. Rerun [47682528093](https://github.com/pitinga/ollama-benchmark/actions/runs/47682528093) pending at checkpoint. No real 105-instance verified bundle yet.
- Consolidated reporting implemented. Initial report CI [47682190796](https://github.com/pitinga/ollama-benchmark/actions/runs/47682190796) failed on optional datetime subtraction; explicit sentinel defaults, measured/deferred distinction and deferred linking of prior functional evidence during replay added in 8207612. Rerun [47682463856](https://github.com/pitinga/ollama-benchmark/actions/runs/47682463856) pending at checkpoint.
- Remaining software gates: official remote catalog integration and bounded pulls; hybrid/MoE memory admission and verified comparable identity; advanced profile trial/replay orchestration, safe early streaming cancellation; reviewed real SWE contexts, per-instance offline recipes and controls; full CI and final audit. Physical notebook runs are still unverified. PR #3 remains draft; no final Copilot review, release or merge requested.


SWE upstream follow-up: budget-aware run 47682528093 normalized 49 Java, 84 JavaScript and 50 TypeScript Multi-SWE candidates, but all four PolyBench cohorts were empty. The published dataset preview confirms Python-style single-quoted test-name lists despite the JSON description. Added bounded AST parsing of flat string-constant lists only, regression tests and aggregate exclusion diagnostics. New upstream CI required. These counts are candidates, not verified repository instances.


Remote catalog increment: `Get-Ollama-AdaptiveCatalog.ps1` performs bounded official discovery and fair, limited manifest/config/license enrichment (default 250 manifests in 20 minutes; verified descriptors, exact SHA256, no weight downloads, explicit coverage). Uses ConfigV2 fields from Ollama v0.40.21, not tag guesses. Only exact registry and observed Ollama object-store path allowed for small metadata; unknown redirects fail closed. Config capability, weight presence, quantization and requires version can exclude candidates, but license approval, GGUF allocation geometry and comparable release/architecture identity remain separate evidence gates. Remote observation snapshots may be merged into the installed-only pilot with exact SHA256; installed API wins on tag conflict; remote rows cannot become PENDING or authorize a download. Reports and completion distinguish remote-review and unknown metadata. This is not automatic pulling; remote compatibility, license review, GGUF metadata, bounded digest-safe download and live verification remain pending. CI pending.

Latest CI: 47682717064 PowerShell and 47682716996 functional both successful. Pinned SWE data normalization yielded 69 Java, 98 JS, 113 Python, 100 TS PolyBench; 49 Java, 84 JS, 50 TS Multi-SWE, total 563 candidates. Two oversized Multi-SWE assets (Svelte and MUI) explicitly excluded by preparation budget. Actual 105 reviewed contexts/images/test-transition controls remain pending.


Verified mmap optimization increment: controlled-server pilot now inserts an optional mmap toggle into the existing eight-alternative per-rung cap, preserving the winner as seed at the next context and preserving other settings during single-lever trials. Ollama v0.40.21 `appendLoadModeArgs` can force Vulkan integrated mmap or Linux direct I/O; explicit true is not an independent forced mode. Therefore only observed default mmap=true vs explicit `use_mmap=false` is tested, and only when fresh tensor-loader evidence confirms the effective setting and launch mode is not forced. Missing, ambiguous, forced or ignored settings do not qualify; ordinary unchanged-server pilot remains unchanged. Functional replay of controlled server profiles is still blocked; speculative decoding trial and server switching are not complete. Tests added, CI pending. Source: https://github.com/ollama/ollama/blob/v0.40.21/llm/llama_server.go


Download staging increment: Ollama v0.40.21 `PullHandler`/`pullModelManifest` resolve a mutable tag, so using `/api/pull` alone cannot enforce immutable manifest admission. Added experimental private `download-staging` service: explicit reviewed license/2K geometry receipt, exact raw manifest SHA256, restricted GGUF descriptor allowlist, independent RAM/disk/download admission, Q5 blocked until eventual Q4 evidence, digest-pinned streaming with exact byte cap/hash, 1 GiB reserve and 15 GiB disk floor guards, atomic precharged persistent 43 GiB transfer budget (failed attempts not refunded), no overwrites or user model deletion. Staged files remain NOT INSTALLED and are not scheduled. Review receipt generation from trustworthy GGUF geometry/license evidence, automatic staging/install into benchmark-owned Ollama storage, live HTTP/actual hardware tests and resume integration remain pending. Test fixtures use synthetic bytes only. Source: https://github.com/ollama/ollama/blob/v0.40.21/server/images.go


Current checkpoint (supersedes prior CI-pending notes): both workflows at 1615b93 passed, including actual seven-cohort SWE candidate ingestion (563 candidates), all 15 Gradle reference/negative pairs, and the consolidated report correction. The new controlled mmap/ladder tests passed their Windows steps at 4da295f; the full workflow was blocked by the new remote catalog license fixture. Fixed family round-robin enumeration, license deduplication and callback variable shadowing; latest workflow for b4e7df1 is https://github.com/pitinga/ollama-benchmark/actions/runs/47686357788 (pending at this checkpoint). Digest-pinned staging is isolated and not called by the pilot; no real model downloaded. Remaining blockers: verified remote GGUF geometry and license policy, controlled storage/installation and scheduler admission, hybrid/MoE evidence, q8/q4 server orchestration and replay, speculative decoding and safe early cancellation, actual SWE instance recipes/controls and physical notebook validation. No final Copilot review or release yet.


Hybrid/MoE increment: installed GGUF qwen35 and qwen35moe admit only explicit validated recurrent mask or full-attention interval plus SSM geometry. Attention KV estimate uses attention-layer count (including MTP layers), maximum validated layer dimensions and verified q8/q4 storage where available; recurrent convolution/state uses 4-byte values and provisional four working rows per recurrent layer, plus existing 25% overhead, 1 GiB and 10% weights. Unknown/malformed geometry remains blocked. qwen3moe/qwen35moe require valid expert count/routing count and charge all weights; active parameter count is not inferred from expert ratio. Release/tuning/backend comparability remains unknown, so no new cross-model pruning is authorized. Other hybrid architectures still deferred. Model state estimate is provisional and requires physical allocation/pressure validation; no f16 weight or KV test profile added. Source formulas: https://github.com/ggml-org/llama.cpp/blob/master/src/llama-hparams.cpp and https://github.com/ggml-org/llama.cpp/blob/master/src/models/qwen35.cpp (upstream reference; exact Ollama bundled runner still requires live validation). Prior CI 47686357788 fully succeeded. New synthetic geometry tests and catalog admission tests added; CI pending.


Operational streaming cancellation increment: only performance generation workloads (64/192 requested output tokens) get an additional post-first-visible-text wall budget of 2× output cap / 5 t/s + 15 seconds (40.6/91.8 seconds), within the existing overall request/session timeout. It does NOT estimate token count from stream chunks or equate wall time to API eval_duration. A controlled cancellation returns no partial speed, is unconfirmed/deferred, never prunes a family, never qualifies a rung or becomes a reusable terminal checkpoint, and may continue to alternatives only after confirmed owned-runner unload and RAM recovery. Missing final event or other transport errors still stop for review. No change to heuristic/functional/retrieval workloads. The multiplier and grace are provisional engineering defaults, requiring live validation. Unit controls added; actual slow stream cancellation in Ollama is not yet verified.


Continuation checkpoint: catalog/download/mmap CI 47686357788 completed successfully. Qwen hybrid and MoE geometry now integrated into installed pilot; initial CI 47687740579 found a report insertion syntax defect, corrected in e5c92e0. Corrected run 47687856374 has passed the default Windows parser/behavioral stages and is validating exact PowerShell 7.7.0. Streaming operational cancellation added in 7506b6d, with current validation at https://github.com/pitinga/ollama-benchmark/actions/runs/47687981476. Actual notebook allocation, streaming cancellation and cleanup remain unverified. Outstanding gates include real remote GGUF metadata/license evidence, staging/install and scheduler integration, reliable release/tuning/backend comparability, controlled q8/q4 server switching and functional replay, speculative decoding, and 105 real SWE instance environments/controls. The previous complete CI does not validate these new commits; no final Copilot review, merge or release requested.


## Benchmark-owned model retention and disk reclamation (user requirement, 2026-12-06)

The benchmark must reclaim its own downloaded model storage automatically when a variant is conclusively rejected and no pending work or comparison needs its bytes. Completed variants may be evicted when space is needed for subsequent candidates; preserve measurement/quality checkpoints, manifest digest, metadata, decision and report evidence. An inconclusive or interrupted variant is not a quality/performance rejection. It may be evicted under disk pressure only if safely resumable, without marking outstanding evaluations complete.

- Protect all pre-existing user models and any non-benchmark-owned or ownership-ambiguous model. Prefer an isolated benchmark-owned Ollama store. Bind ownership to exact immutable manifest and blob digests, recorded before installation; never infer ownership from a tag alone.
- Before reclaiming, require exclusive campaign/storage locks, exact ownership verification, idle/unloaded runner, durable checkpoint and dependency/reference checks (including aliases, shared layers, pending 16K functional/heuristic work, comparisons and resume requirements). Never delete active, foreign, shared-in-use or unknown files. Reject links/reparse points and paths outside the owned root. Use the owned server API or a verified owned-store removal mechanism; no broad prune or recursive deletion of the user's store.
- Reclamation priority: abandoned/failed owned staging artifacts with no live transaction; definitively rejected owned variants with no pending work (remove immediately); completed noncompetitive variants; other completed owned variants (least likely to be reused, then least recently used). Pending/retryable variants only under pressure with an explicit resumable eviction record. Prefer keeping useful top performers and imminent Q4/Q3/Q2 comparisons; do not protect them at the expense of mandatory disk reserves if no work needs them.
- Measure actual free space and shared-blob references, not nominal model size. Before a new transfer/installation, reclaim only enough safely eligible bytes to preserve 15 GiB model-volume and 5 GiB report-volume reserves, accounting for temporary copies and same-volume use. Recheck after each eviction; if insufficient, defer the candidate safely. Keep RAM reserve 1 GiB and emergency floor 0.5 GiB unchanged.
- Separate disk occupancy from the 43 GiB cumulative transfer budget. Removing a model frees storage but does not refund previously charged network bytes. Avoid repeated downloads of rejected digests. A necessary redownload requires fresh budget admission and preserves all prior completed evidence; no silent budget reset.
- Persist an auditable removal journal (exact digest, reason, planned/actual reclaimed bytes, state before/after, remaining disk, pending tasks, timestamp), recover safely after crashes, and surface decisions in reports. Preserve result checkpoints; never remove user models or historical data.
- Required tests: pre-existing model survives; tag reused with changed digest protected; shared layers and aliases protected; active runner blocks; rejected owned model reclaimed; completed owned model evicted only when needed; pending work resumes without fabricated scores; partial download recovery; crash between intent and deletion; reserves insufficient; no refund of cumulative transfer ledger; disk space checked after removal. Real controlled-store validation required before enablement.

Status: required behavior documented; automatic removal and owned-store installation are NOT yet implemented. Existing staging code only cleans its exact temporary partial file. This requirement supersedes the prohibition on deleting benchmark-owned downloads, not the protection of user models.
