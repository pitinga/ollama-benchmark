# Project handoff — Ollama Benchmark

- **Last updated:** 2026-12-25 UTC
- **Repository:** [pitinga/ollama-benchmark](https://github.com/pitinga/ollama-benchmark)
- **Active branches:** `develop` (sole V3.8 integration branch) and `main` (stable V3.7 at `f6b2d35`). All extra feature/work branches (`feature/v3.8-adaptive`, `feature/functional-coding-benchmarks`, `feature/overnight-benchmark`, `work/lts-language-policy-20261208`, `work/v3.8-adaptive`) and Draft PR #3 have been retired/closed.

> Full chronological history (V3.4 through 2026-12-18) is preserved in [docs/archive/HANDOFF-v3.4-v3.8-history-2026-12-21.md](docs/archive/HANDOFF-v3.4-v3.8-history-2026-12-21.md).

## 1. Consolidated V3.8 Decisions (2026-12-21)

1. **Performance & Pruning (`FRONTIER_POLICY_V2`):** `8K/64K` context frontier with **`10 t/s` branch cutoff** in Phase A (`Q2_K / q4_0`), precision/cache refinement in Phase B (`q4_0 → q8_0`, `Q2_K → Q5_K_M`), and unified `1 GiB` reserve / `0.5 GiB` emergency floor ([docs/V3.8-PLAN.md](docs/V3.8-PLAN.md), [docs/V3.8-FRONTIER-METHODOLOGY.md](docs/V3.8-FRONTIER-METHODOLOGY.md)). Legacy `2K–64K / 5 t/s` plan retired.
2. **Functional Quality Scope:** Retain all **22 cohorts (330 tasks) + 14 heuristics = 344 cases** (including Java, TypeScript, Groovy, Gradle, Godot, Python, JS, and 7 SWE-bench cohorts / 105 repositories; [docs/V3.8-QUALITY-PLAN.md](docs/V3.8-QUALITY-PLAN.md)); **implementation/execution strategy is under review**.
3. **Alpine VM Image Strategy:** **Pending analysis** of image size and whether to continue using the Alpine VM image ([docs/adr/adr-0002-alpine-functional-vm.md](docs/adr/adr-0002-alpine-functional-vm.md)).
4. **Archived Docs:** Superseded planning docs moved/copied to [docs/archive/](docs/archive/).
5. **Branch Policy:** Only `main` (V3.7 stable) and `develop` (V3.8 active) remain.

## 2. Latest Verified Evidence

- **Adaptive owned-server reuse & hash deadline (`03a1fbe`):** `adaptive/OwnedServer.ps1`, `adaptive/Download.ps1`, `adaptive/PrivateStore.ps1`, `adaptive/PrivatePilot.ps1`, `adaptive/PrivateQueue.ps1`, `adaptive/Frontier.ps1` passed PowerShell AST syntax check (6/6 files). Local 12h RC run eliminated `child job membership mismatch` / `private port still occupied` and `DOWNLOAD: hash deadline reached.` errors (see archived handoff for full local log).
- **Alpine cgroup v2 positive control:** [Run 50312941833](https://github.com/pitinga/ollama-benchmark/actions/runs/50312941833) (`f354611`) passed offline golden image build, QGA 11.1.4 probes, and guest cgroup v2 positive control (`memory.max=134217728`, `memory.swap.max=0`, `pids.max=32`, `cpu.max=100000 100000`, UID 1001).

## 3. Next Actions

1. Analyze functional execution/isolation strategy and image-size tradeoffs for the full **344-case** scope (330 functional + 14 heuristic).
2. Finalize RC1 delivery and run physical Windows 10 (Intel Iris Xe) validation before any promotion to `main`.

### Deferred V3.9 research (2026-12-25)

Owner requested recording [Magnitude comparison and microbenchmark research](docs/V3.9-MAGNITUDE-RESEARCH.md) for V3.9. Pinned source inspection only; no runtime or policy changes. Resume after V3.8 acceptance: assess minimal profiler and Ollama-calibrated advisory estimates, then optional engine comparison. Existing V3.8 next actions unchanged. Documentation-only cycle; no CI requested. Branch protection read unavailable (403); current develop/main and workflow triggers inspected, no open PR.

## 4. Skills Consulted (`AGENTS.md`)

- `powershell-skills`: PowerShell AST syntax validation of the 6 `adaptive/*.ps1` fixes committed in `03a1fbe`.
- `bash-skills`: no `.sh` files modified in this consolidation cycle.
- `engineering-governance-skills`: consolidated `docs/V3.8-PLAN.md`, `ROADMAP.md`, `HANDOFF.md`, `docs/V3.8-QUALITY-PLAN.md`, `docs/adr/adr-0002-alpine-functional-vm.md`, archived superseded docs into `docs/archive/`, fast-forwarded `develop`, retired extra branches and Draft PR #3.
- `ai-evaluation-skills`: preserved 344-case functional scope and `FRONTIER_POLICY_V2` (`8K/64K`, `10 t/s` cutoff) separation without altering scoring or safety gates.
