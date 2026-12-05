# Ollama Benchmark

A reproducible, unattended Windows / PowerShell 7 benchmark for local Ollama models, focused on code review, refactoring and multi-file development rather than autocomplete.

## Run

1. Start Ollama Desktop and close other Ollama conversations.
2. Keep the computer plugged in, with at least 2 GiB of available physical RAM and 15 GiB free on the model drive after downloads.
3. From a PowerShell 7 session run:

```powershell
.\Ollama-Benchmark.ps1
```

No command-line parameters are needed. The default active wall-clock budget is 12 hours per invocation, including downloads; cleanup and report generation may finish after that deadline. Rerun the same command to resume an incomplete campaign on the same machine, with the same benchmark version and observed environment. Do not run multiple instances.

## Scope and methodology

- Eleven selected models from 2B to 9B. Missing models are downloaded only when resource preflight permits.
- Nine GPU placement targets (automatic plus 0–87.5% in 12.5% steps), using architecture-specific layer counts. Placement is measured via Ollama, not assumed.
- Threads: auto, 2, 4, 6, 8, 10, 12, with larger counts automatically added on more powerful hosts. Unsupported counts are omitted.
- 2K fallback; 4K, 8K, 16K and 32K contexts subject to model limits and memory. Batch tests: auto, 64, 128, 256, 512, 1024.
- Eight phases: model preparation/pilot, 14 coding fixtures (round-robin groups across eligible models), early repository context checks, hardware matrix (round-robin), finalist repetition, context stress, batch and thinking.
- Performance score estimates time for 512 input + 256 output tokens using measured rates. Lower is better. Reaching the intentional output cap is valid for performance; a premature length stop is not. Model quality is separate: the same fixtures, generation options and 8K context where feasible, with each model's own pilot-winning placement/threads. Smaller contexts are labeled fallback cohorts and are not equivalent. Malformed JSON, truncated quality responses and syntactically invalid PowerShell patches receive no quality credit. Lexical evidence is heuristic, not proof of correctness. Generated code is never executed.
- Input lengths are estimated; actual prompt and output token counts are recorded. Context retrieval uses two sentinel values. GPU allocation is not live GPU utilization.
- Model digests, hardware, settings, script SHA256 and PowerShell/Ollama versions are saved for comparison. Different machines or script versions create different campaigns. Configuration identity includes the ordered jobs, fixture/rubric contents, thinking and batch. Change the internal model catalog and limits for future hardware if desired; there is no mandatory CLI argument.
- Disk/RAM guards are sampled, not OS-enforced quotas. The target reserve is 2 GiB and the emergency floor is 1.5 GiB. Critical memory pressure stops the current configuration; it can continue only after unloading and confirming recovery. Unrecoverable resource or cleanup problems stop safely and preserve results.
- Download admission uses conservative size estimates; ongoing accounting measures model-volume free-space high-water consumption and reconciles interrupted pulls. The 43 GiB budget is cumulative, including retained partial downloads. Other writes on the same volume can be charged, concurrent releases can mask growth, and sampling is not an exact per-blob attribution. Transient download/metadata failures retry up to three attempts; explicit missing models are skipped. The 15 GiB disk reserve remains independently guarded.
- No installed models are deleted and no persistent Ollama settings are changed. An existing cached model may be unloaded at startup; avoid concurrent requests. The benchmark cannot distinguish another request to the same model.
- The tests use synthetic source files; no private repositories are read. The run directory is ignored by Git because metadata may contain local paths. Review/redact output before publishing historical results.

## Results

Results are stored under `ollama-benchmark-overnight/<run-id>/`, relative to the script. See `report.html`, `models-summary.csv`, `configurations.csv`, `samples.csv`, `quality.csv`, `best-per-context.csv` and the per-configuration JSON records. Partial results and errors are retained for diagnosis. Completed JSON records are authoritative; corrupt or mismatched records are quarantined under `in-progress/quarantine/` and retested. A broken current pointer is recoverable by scanning campaign states; if the newest applicable state is corrupt, it is preserved and a fresh campaign is started. CSV, HTML and Modelfile publication uses per-file atomic replacement (not a transaction across the entire report set). The recommended Modelfiles are not applied automatically.

Historical measurements: [Intel Core i7-1265U baseline](docs/results/2026-12-04-iris-xe.md).

## CI and development

CI parses all PowerShell scripts and runs static analysis and deterministic tests on Windows. The mock HTTP fixture covers streaming, successful load/unload, checkpoint identity/reuse and corruption, report creation, structural quality validation, malformed/incomplete responses, HTTP errors and cancellation, retries, download-budget accounting, deadline and resource guards. CI tests both its default PowerShell version and the exact 7.7.0 target. These checks use no Ollama installation or model downloads. They do not establish performance or driver compatibility on the target computer.

To run the smoke tests locally (requires Python and PowerShell 7):

```powershell
pwsh -NoProfile -File tests/Smoke.Tests.ps1
```

The hardware benchmark is deliberately not executed on hosted CI runners.

Independent static reviews and design decisions: [review history](docs/review/).
