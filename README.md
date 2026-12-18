# Ollama Benchmark

## V3.8 — accepted Alpine golden-image direction (2026-12-15 UTC)

[ADR-0002](docs/adr/adr-0002-alpine-functional-vm.md) is the canonical current functional-execution architecture and delivery sequence. One prebuilt Alpine guest on QEMU across Windows/Debian/Ubuntu hosts; native Ollama and PowerShell; no Bubblewrap or guest provisioning at runtime. Embed image and lock in existing single self-extracting PS1. Prior native sandbox plans and guest comparisons are historical/superseded where conflicting; preserve safety, scoring, final gates and historical evidence. Implementation pending; prioritize executable RC1 and physical Windows 10 test.

This is the planned V3.8 distribution, not a claim that the current stable release already implements it. User downloads only Ollama-Benchmark-V3.8.ps1; first run extracts verified embedded assets and prepares host prerequisites as needed. Existing run instructions below describe the current released behavior.


A reproducible, unattended Windows / PowerShell 7 benchmark for local Ollama models, focused on code review, refactoring and multi-file development rather than autocomplete.

## Start here

**Continuing development in a new conversation or with another agent? Read [HANDOFF.md](HANDOFF.md) first.** It contains the full project context, current real-run recovery instructions, technical decisions, measured results, validation history, roadmap, and outstanding limitations.

## Run

1. Start Ollama Desktop, close other Ollama conversations, and check `ollama ps`. If an unrelated or previously cached model is loaded, stop it explicitly with `ollama stop <model>` before starting. The benchmark will not evict unowned models.
2. Keep the computer plugged in, with at least 2 GiB of available physical RAM and 15 GiB free on the model drive after downloads.
3. From a PowerShell 7 session run:

```powershell
.\Ollama-Benchmark.ps1
```

No command-line parameters are needed. The default active wall-clock budget is 12 hours per invocation, including downloads; cleanup and report generation may finish after that deadline. Rerun the same command to resume an incomplete campaign on the same machine, with the same benchmark version and observed environment. Do not run multiple instances.

### Resume and exit status

Each invocation has a fresh 12-hour budget. The same command automatically resumes the latest compatible unfinished campaign. Completed terminal configuration records are reused; incomplete groups are repeated as a whole to preserve comparable load/inference measurements. Partial attempts remain in `in-progress/attempts/`. Session history, phase, completed record count, owned model identity and the last exit status are stored in `state.json`. Abruptly interrupted sessions are marked `INTERRUPTED` on recovery. A completed campaign starts a new run next time; different hardware or script SHA256 creates a separate campaign. Do not change the script between sessions if you intend to resume. V3.7 supports a specific, validated migration of a stopped compatible V3.4 campaign into a new directory, retaining the original protocol and checkpoints. Other versions are not silently migrated. See the [recovery procedure](HANDOFF.md#2-immediate-next-action--recover-the-existing-real-campaign) before upgrading an incomplete V3.4 run.

| Exit code | Meaning |
|---:|---|
| 0 | Campaign complete, subject to documented eligibility limits |
| 1 | Operational or safety failure; inspect logs before resuming |
| 2 | Normal 12-hour deadline; resume by rerunning the same script |
| 3 | Persistent transient Ollama/API failure; restore availability and rerun |
| 4 | All phases finished, but no eligible model produced valid speed results; terminal unsuccessful campaign, next run starts fresh |

There is no automatic second 12-hour invocation: the user decides when to launch the next session.

## Scope and methodology

- V3.7 uses a 30-tag candidate catalog for fresh campaigns, screened by estimated weight size, physical RAM and independently measured dedicated NVIDIA VRAM where available. Shared integrated GPU memory is not counted twice. Actual eligibility depends on load and resource checks. V3.4 recovery retains its original 11-model scope. Missing models are downloaded only when resource preflight permits.
- Nine GPU placement targets (automatic plus 0–87.5% in 12.5% steps), using architecture-specific layer counts. Placement is measured via Ollama, not assumed.
- Threads: auto, 2, 4, 6, 8, 10, 12, with larger counts automatically added on more powerful hosts. Unsupported counts are omitted.
- 2K fallback; 4K, 8K, 16K and 32K contexts subject to model limits and memory. Batch tests: auto, 64, 128, 256, 512, 1024.
- Eight phases: model preparation/pilot, 14 coding fixtures (round-robin groups across eligible models), early repository context checks, hardware matrix (round-robin), finalist repetition, context stress, batch and thinking.
- Performance score estimates time for 512 input + 256 output tokens using measured rates. Lower is better. Performance samples require the full requested output token count, even if the stop reason is natural; intentional full-count output caps are valid. Short responses and missing/unknown generation termination reasons are reported but excluded from speed rankings. Only a recognized `stop` or `length` completion is accepted for performance; quality/retrieval require `stop`. Model quality is separate: the same fixtures, generation options and 8K context where feasible, with each model's own pilot-winning placement/threads. Smaller contexts are labeled fallback cohorts and are not equivalent. Malformed JSON, truncated quality responses and syntactically invalid PowerShell patches receive no quality credit. Lexical evidence is heuristic, not proof of correctness. Generated code is never executed.
- Input lengths are estimated; actual prompt and output token counts are recorded. Context retrieval uses two sentinel values. GPU allocation is not live GPU utilization.
- Model digests, hardware, settings, script SHA256 and PowerShell/Ollama versions are saved for comparison. Different machines or script versions create different campaigns. Configuration identity includes the ordered jobs, fixture/rubric contents, thinking and batch. Change the internal model catalog and limits for future hardware if desired; there is no mandatory CLI argument.
- Disk/RAM guards are sampled, not OS-enforced quotas. The target reserve is 2 GiB and the emergency floor is 1.5 GiB. Critical memory pressure stops the current configuration; it can continue only after unloading and confirming recovery. Unrecoverable resource or cleanup problems stop safely and preserve results.
- Download admission uses conservative size estimates; ongoing accounting measures model-volume free-space high-water consumption and reconciles interrupted pulls. The 43 GiB budget is cumulative, including retained partial downloads. Other writes on the same volume can be charged, concurrent releases can mask growth, and sampling is not an exact per-blob attribution. Transient download/metadata and inference failures retry up to three attempts, provided cleanup succeeded. Malformed or non-object API stream JSON is transient, never a terminal configuration failure. Exhausted generic transient failures remain pending and stop the invocation with resumable status. V3.7 uses adaptive inference timeouts (7–30 minutes for longer workloads); a local inference timeout or repeated recognizable runner crashes can be isolated as TIMEOUT or UNSTABLE only after confirmed cleanup and server/resource health. These configurations are excluded from speed ranking. Explicit pull HTTP 404 and recognized model-specific or manifest-missing NDJSON errors are cached in campaign state and are not pulled again during resume; a fresh campaign rechecks them. Generic missing files/blobs, unrelated model names and authorization errors are never cached as absent models. HTTP 400/401/403 and other non-retryable HTTP responses skip the affected model without retry; HTTP 408/429/5xx and recognized temporary registry errors get up to three attempts. HTTP classification uses the numeric status code, not localized diagnostic text. RAM/disk admission skips are deliberately not cached because available resources can change. Pulls have a 420-second header/progress inactivity guard and a one-hour total cap per attempt, both bounded by the remaining campaign time. Repeated identical progress lines and blank lines do not extend inactivity. Actual cancellation and storage effects depend on the real server. The 15 GiB disk reserve remains independently guarded.
- No installed models are deleted and no persistent Ollama settings are changed. Only a benchmark-owned model may be unloaded during execution or recovered on restart. An external loaded model stops the campaign and remains untouched. Ownership is tracked by model name; another client using the same model cannot be distinguished, so do not use other Ollama clients during execution.
- The tests use synthetic source files; no private repositories are read. The run directory is ignored by Git because metadata may contain local paths. Review/redact output before publishing historical results.

## Results

Results are stored under `ollama-benchmark-overnight/<run-id>/`, relative to the script. See `report.html`, `models-summary.csv`, `configurations.csv`, `samples.csv`, `quality.csv`, `best-per-context.csv` and the per-configuration JSON records. Partial results and errors are retained for diagnosis. Completed JSON records are authoritative; corrupt or mismatched records are quarantined under `in-progress/quarantine/` and retested. A broken current pointer is recoverable by scanning campaign states; if the newest applicable state is corrupt, it is preserved and a fresh campaign is started. CSV, HTML and Modelfile publication uses per-file atomic replacement (not a transaction across the entire report set). The recommended Modelfiles are not applied automatically.

V3.7 also creates hardware.json, candidate-plan.json for fresh campaigns, and an allowlisted public-results.json intended for manual review and optional publication. Raw results remain private by default. No community submission service is implemented yet.

Historical measurements: [Intel Core i7-1265U baseline](docs/results/2026-12-04-iris-xe.md) and [V3.4 overnight campaign, preliminary results and recovery status](HANDOFF.md#32-legacy-overnight-campaign-v34).

## V3.8 development (not released)

The adaptive implementation is being developed in PR #3. The experimental [functional adapters](quality/README.md) from PR #2 are included for development and CI; they are not yet an approved V3.8 execution workflow. The existing V3.7 instructions above remain unchanged.

## CI and development

CI parses all PowerShell scripts and runs static analysis and deterministic tests on Windows. The mock HTTP fixture covers streaming, successful load/unload, checkpoint identity/reuse and corruption, report creation, structural quality validation, malformed/incomplete responses, HTTP errors and cancellation, retries, download-budget accounting, deadline during HTTP inference, multi-session resume, server outages, concurrent external model cleanup, strict speed/quality scoring, malformed stream retries, missing-model resume caching (including NDJSON variants and negative cases), HTTP status classification and wrapped exceptions, zero-eligible completion, pull inactivity/progress, and resource guards. CI tests its default PowerShell version, the exact LTS 7.6.10 target and the previously supported 7.7.0 compatibility target. The routine real portable campaign uses the LTS target. These checks use no Ollama installation or model downloads. They do not establish performance or driver compatibility on the target computer.

To run the smoke tests locally (requires Python and PowerShell 7):

```powershell
pwsh -NoProfile -File tests/Smoke.Tests.ps1
```

The hardware benchmark is deliberately not executed on hosted CI runners.

Independent static reviews and design decisions: [review history](docs/review/).

See [HANDOFF.md](HANDOFF.md) for the agreed roadmap (functional code tests, hardware-aware catalog, recommendations, community dataset, advanced agent benchmarks and platform portability), current validation status, and explicit gaps.

### V3.8 development branch

An installed-only adaptive pilot entry is under development in Ollama-Benchmark-Adaptive.ps1. It is not the released benchmark and must not be used before CI and safety review. It requires explicit pilot/exclusive server-use acknowledgement; no downloads, no model deletion, no persistent Ollama setting changes. Remote catalog, advanced profiles, full quality coverage and live validation remain pending. The V3.7 instructions above remain historical.

The adaptive installed-only pilot now writes `campaign-report.json` and `campaign-report.md`, including all known models and missing evidence, per-context throughput/TTFT/RAM, actual recorded probe time and separate quality results. `-ExportSanitized` additionally writes local `public-summary.json` and `public-summary.md` with model/family pseudonyms and allowlisted metrics only; it does not publish anything. Estimated remaining work covers only the known pending performance queue, not undiscovered models or quality. See the V3.8 review checklist for outstanding validation.

Optional remote observation (no model downloads): `pwsh -NoProfile -File Get-Ollama-AdaptiveCatalog.ps1 -OllamaVersion 0.40.21`. Keep the reported snapshot path and SHA256; add `-RemoteCatalogPath <path> -RemoteCatalogSha256 <sha256>` to the installed-only development pilot to include remote blocked/observed candidates in its local report. Public metadata and license text do not authorize downloading or running models. No persistent Ollama configuration changes.

The controlled server pilot can now test default mmap vs explicit disable as one bounded optimization lever. Trials require fresh positive tensor-loader evidence; forced Vulkan/direct-I/O load modes and unknown formats are skipped. No controlled-profile functional replay yet.

V3.8 disk admission uses actual available space on the destination volume and independent safety floors, not a cumulative download ceiling. Historical V3.7 retains its original 43 GiB validation-machine policy. Transfer history is telemetry only. Automatic eviction of benchmark-owned models remains an implementation gate; no existing user model is deleted.

Private staging reclamation is integrated into staged-download disk admission. Only newly registered manifest-owned staging blobs with explicit checkpoint-bound retention decisions can be reclaimed. This does not delete installed Ollama models; live scheduler decision generation and isolated installed-store management remain pending.

Experimental offline private-store promotion moves exact staged blobs into a single-digest isolated Ollama store, without duplicating weights. The synthetic local name is benchmark-model:latest. This module is not yet enabled in the installed-only pilot; real server ownership, API proof and installed-model reclamation remain gates.

Experimental owned-server service uses a separate loopback port (11435), process-local quantized cache settings and a Windows kill-on-close job. It verifies private store inventory and never attaches to an existing desktop server. Not yet integrated into the campaign entry point or validated with real model inference.

Development-only `Invoke-Ollama-PrivatePilot.ps1 -ManifestDigest <sha256> -OllamaExecutable <ollama.exe>` connects a previously staged model to isolated performance qualification. Select `-Cache q8_0` or `-Cache q4_0`; optional `-EvictConfirmedRejected` allows only a fully confirmed below-floor model to be removed after the owned server stops. No automatic remote pulls, quality runs, or live homologation yet. Do not use until CI and physical validation pass.

Experimental `Invoke-Ollama-PrivateQueue.ps1` takes an official remote catalog snapshot plus a separately reviewed JSON document (`Schema: 1`, `CatalogSha256`, `Reviews` with `ManifestDigest`, `LocalUseApproved`, `LicenseDigests`, `GeometryVerified`, `Context: 2048`, `ContextBufferBytes`) and their SHA256 hashes. These are explicit trusted engineering review inputs, not generated license/geometry approval. It attempts reviewed Q4_K_M/Q3_K_M/Q2_K candidates in a fair queue, uses independent q8_0/q4_0 profile checkpoints and removes only confirmed rejected private variants. The 12-hour deadline is shared. This pilot does not complete quality or the entire discovered catalog.

The reviewed private queue now attempts functional quality after the lexical cohort when a trusted prepared bundle exists (`-TaskBundle`, default `quality-data/tasks.json`; `-Python`, default `python`). The parent mediates all inference over bounded stdio; no direct HTTP fallback or user-store access. Private functional summaries and policy coverage are linked to the winning profile in queue results. A missing bundle is reported as pending, not failed quality. Experimental, real hardware validation pending.

Use `-AutoReview` instead of `-ReviewPath`/`-ReviewSha256` to attempt automatic Apache-2.0 and bounded GGUF geometry admission from an existing catalog snapshot. Unknown licenses, unsupported geometry and range failures remain deferred. This is an experimental conservative allowlist; no live remote inference claim.

One-command remote pilot: `./Invoke-Ollama-PrivateQueue.ps1 -Discover -OllamaExecutable C:/path/to/ollama.exe`. Re-running with unchanged hardware/source/input selection reuses the exact catalog/review snapshots; `-RefreshInputs` explicitly refreshes them. Automatic license admission supports recognized complete Apache-2.0, MIT, BSD-2-Clause, BSD-3-Clause, Unlicense and CC0-1.0 texts, with conservative copyright substitutions. Unknown terms remain blocked. Discovery/metadata is bounded and not exhaustive; partial useful snapshots stay frozen until refresh.

Automatic weight comparisons require an explicit declared immutable source revision plus matching GGUF metadata, tensor dimensions/names, tag stem and auxiliary layer digests. They are structural comparisons, not proof of identical original weights. Q5_K_M private download and independent evaluation are conditionally enabled only after both Q4_K_M cache-profile traversals finish, a reference profile qualifies at 16K or higher, and measured free RAM at every qualified rung covers the actual weight-size difference × 1.10 plus 1 GiB reserve and 256 MiB margin. The durable authorization binds the exact queue, candidate, reference, review hashes and performance receipts; staging, private execution and resume revalidate it. At most one unambiguous Q5 counterpart is admitted per structural group. No score inheritance.

Private speculative tuning supports embedded Qwen3.5/Qwen3.5-MoE MTP on Ollama 0.40.21 with explicit verified nextn geometry. Each context compares draft counts 0/2/4/8 while keeping other settings fixed, within the eight-alternative budget. Target and draft KV caches must match the selected q8_0 or q4_0 profile; positive draft probes require fresh runner initialization and per-generation draft counters. The measured winner is replayed during quality evaluation. External draft models, Eagle3 and unknown/legacy MTP geometry are not admitted. Real registry coverage, runtime log compatibility, actual model inference and notebook memory behavior still require physical validation.

Experimental V3.8 external draft integration (Ollama 0.40.21): separately reviewed target/draft manifest, complete local blob and prefix verification, independent dual-context budget, exact runner paths and actual draft evidence, bounded 0/2/4/8 trials and exact 16K replay. Standard same-architecture/tokenizer auxiliary and EAGLE3 geometry only; no sharded/external MTP or external Q5 admission. At contexts beyond the auxiliary limit only the target-only baseline/tuning continues. No physical speedup claim. For repository-level SWE preparation, `python quality/swe_plan.py --require-complete` selects the remaining candidates needed for 15 cases in each of seven cohorts; this is not a verified task bundle.

### V3.8 operational RC (not final release)

Follow [the Windows RC runbook](docs/V3.8-RC-RUNBOOK.md) to prepare the 15-cohort bundle and trusted images, then run `./Start-Ollama-V38RC.ps1 -CheckOnly`. A clean preflight is not hardware homologation. SWE remains deferred, and full quality remains incomplete.

### Single-file portable release candidate

**Default local requirements:** Windows x64, PowerShell 7.6.10 (latest LTS at 2026-12-08) or the previously tested 7.7.0 compatibility target, and Ollama 0.40.21 pre-installed. No Python, Git, Docker Desktop or WSL required by default. The benchmark never starts Docker/WSL or executes model-generated code on the host. Local performance/context ladder, adaptive admission, quantization/tuning, safe private model store, checkpoints and 14 eligible heuristic fixtures run in this mode. Functional correctness is deferred, not scored; the 225 functional and 105 SWE cases remain separately tracked.

Download the validated `Ollama-Benchmark-V3.8.ps1` plus SHA256SUMS.txt. Verify the checksum; no repository clone needed. Use `./Ollama-Benchmark-V3.8.ps1 -PrepareOnly` and `-CheckOnly` to verify local readiness, then a supervised `-Hours 0.25`. The default invocation starts a 12-hour campaign. `-ExtractOnly` verifies/extracts code without external dependencies. All runtime files and persistent state stay adjacent. A passed preflight does not prove actual inference, full hardware qualification or complete functional evaluation.

**Optional isolated functional mode only:** `-WithFunctional` explicitly requests the existing Docker evaluator, with a pre-installed running Linux Docker engine, Git and Python 3.11.x x64. These requirements do not apply to normal benchmark execution. The package does not start Docker or install system runtimes. Python 3.11 is the currently tested evaluator version, not a demonstrated universal requirement; newer Python support and a managed private Python runtime need compatibility testing and minimal dependencies before broader admission. The legacy functional path is not part of the default local RC. Do not run model-generated code directly on the host.

Console progress uses persistent timestamped lines: discovery, metadata, license/geometry review, downloads, profiles, probes, measured samples and final counts. NO_CANDIDATE_ADMITTED means no inference scheduled; NO_COMPLETED_PROFILE means no complete profile receipt. Exact reviewed bootstrap SmolLM2 and small quantized tags receive priority, never bypass verification. Empty-review retries preserve historical snapshots.
