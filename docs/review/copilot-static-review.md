You are an independent senior PowerShell 7 / Windows / Ollama performance engineer. Perform a comprehensive STATIC code review of the entire benchmark and its tests. This is not a request to modify any file or execute any code. Review @Ollama-Benchmark.ps1, @tests/Smoke.Tests.ps1, @tests/mock_ollama.py, @README.md and @.github/workflows/validate.yml.

OBJECTIVE AND ASSUMPTIONS
- Unattended local benchmark for up to 12 hours, no mandatory command-line parameters. Resume safely after interruption.
- Current laptop: Windows 10, PowerShell 7.7.0, Ollama 0.40.21, Intel i7-1265U (10 cores/12 threads), Intel Iris Xe integrated GPU (shared memory), 16 GiB physical RAM and 64 GB available disk. Other applications must remain usable.
- Target minimum sampled free physical RAM 2 GiB, emergency abort threshold 1.5 GiB, reserve disk 15 GiB, download budget 43 GiB. Guards are best effort, not OS-enforced quotas. No permanent settings changes; never delete models; no concurrent inference.
- Eleven candidate models, one model loaded at a time. Adaptive GPU layer counts, CPU threads, context and batch sizes; collect actual placement, throughput, latency, memory and errors. Pilot and quality first, then hardware sweeps, finalist repeats, context, batch, thinking. Future more powerful Windows hosts should reuse the methodology.
- Use only local synthetic multi-file code fixtures covering Java/Spring, JavaScript/TypeScript/Node, Gradle Groovy/Kotlin DSL, Azure Pipelines/custom tasks, PowerShell, Bash, Docker, Kubernetes, security and GitHub Actions. Do not execute generated code. Quality evidence is heuristic, not proof of compilation or correctness.
- Preserve completed records atomically, resume without accidentally skipping unfinished tests, generate readable reports and Modelfiles; do not apply winning configuration automatically.
- Existing Windows CI has used the official PowerShell parser, error-level PSScriptAnalyzer and deterministic mock HTTP tests. Do not assume mock tests prove real hardware behavior.

REVIEW TASKS
1. Identify concrete parse/runtime bugs, type conversion, scope, collection enumeration, null handling, strict mode and PowerShell 7.7 compatibility issues.
2. Inspect control flow through every phase: time budget, HTTP deadlines/cancellation, download failure/retry, resource monitoring, memory/disk exhaustion, unload, server disconnect, external concurrent requests, unexpected process exit, lock and cleanup. Identify any scenario that could stop the campaign early, hang, silently skip models, lose results or leave resources occupied.
3. Inspect checkpoint validity, version/hardware/model digest matching, partial writes, report consistency, restart recovery and model selection fairness.
4. Check benchmark design: cache/warm-up, sampling, actual GPU distribution, context size/truncation, num_thread/num_gpu/num_batch, thinking support, comparability of rankings, memory usage and validity of quality heuristics.
5. Inspect tests for false positives, untested production paths, failure scenarios, and any divergence between mock API and real Ollama.
6. Suggest concrete prioritized improvements and minimal regression tests. Focus on reliability rather than stylistic changes.

OUTPUT: Markdown report. Start with GO / CONDITIONAL GO / NO-GO for unattended execution. For every finding provide severity (Critical, High, Medium, Low), exact file and line/function, observed behavior, triggering scenario, minimal proposed fix and regression test. Separate confirmed defects supported by code from hypotheses requiring real hardware/API validation. Include coverage gaps and a prioritized pre-run checklist. Do not claim to have run tests; do not rewrite files. If you cannot read a referenced file, disclose it.

FOLLOW-UP REVIEW (V3.3)
- Read the archived V3.2 report at @docs/review/2026-12-04-v3.2-copilot.md. Verify every prior finding against the current code rather than repeating the old report.
- The intended methodology is identical quality prompts, deterministic generation settings and 8192-token context where feasible, but independently optimized GPU placement and threads. Smaller-context models must be labeled separate cohorts. Do not require identical GPU placement merely for uniformity unless you can show a concrete reproducible quality bias.
- Intentional output caps are acceptable for performance measurements if the full requested count was generated. Incomplete or malformed quality responses must not receive quality credit. Distinguish output caps from unexpectedly short length stops.
- Download accounting measures sampled free-space high-water consumption rather than hard-coded estimates; note the limits of volume-level attribution and independent reserve guard. Look for actual remaining correctness/safety defects.
- State explicitly which previous findings are resolved, partially resolved, or still open. Prioritize confirmed blockers to the unattended run; list real hardware hypotheses separately. Inspect new regression tests and any newly introduced defects. Preserve the GO/CONDITIONAL GO/NO-GO conclusion.
