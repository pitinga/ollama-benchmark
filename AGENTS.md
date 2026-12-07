# Ollama Benchmark — agent instructions

Read [HANDOFF.md](HANDOFF.md), current main, active PRs, current workflow definitions and the owner's global engineering policy in the private repository `pitinga/pitinga-development`, `docs/CI-DEVELOPMENT-CYCLES.md`, before making changes. If the private policy is not accessible, follow the rules below; do not assume other private access.

## Mandatory development cycles

- One substantial coherent development cycle: code, tests, corrections, documentation and handoff together. Prefer one atomic multi-file commit.
- Use `work/v3.8-adaptive` for intermediate work on PR #3; do not open a PR from the work branch. Before writing, verify that its name is excluded from every automatic workflow and that it is based on the current integration head. Other development cycles may use `work/<scope>` with the same checks.
- Validate locally where possible; record NOT RUN for unavailable tools. Review the complete diff; update the integration branch `feature/v3.8-adaptive` only once by fast-forward, verifying the expected head. No force push. If working from another active PR, preserve that PR's integration branch and coordinate concurrent work.
- Only one integrated CI round per cycle. Do not trigger duplicate push and PR synchronize runs. PowerShell validation is path-scoped to scripts and key Python handoff interfaces; functional validation is path-scoped to quality code and handoff scripts. Run only affected heavy SWE workflows, with one-suite/one-case dispatch where appropriate. Ordinary work-branch commits must not trigger Actions or automatic reviews.
- Preserve full final validation before merge/release; mark the draft PR ready only at final review (core CI triggers then), or use manual dispatch. If the final SHA differs from previously validated evidence, obtain required evidence for the actual final SHA. Do not bypass missing or pending required checks. If a workflow failed and its inputs/commit are unchanged, rerun only failed jobs. If code changed, batch the corrections into a new cycle.
- Preserve every benchmark acceptance criterion, original safety rules, historical results, verified receipts and the no-model-deletion policy. Physical validation is not equivalent to hosted CI. Never mark all P0 complete from queued/skipped/cancelled runs. Do not merge/release without the owner's authorization.
- Update HANDOFF.md and relevant audit/roadmap within the same cycle. Report exact SHA, evidence, remaining limitations and next steps. Do not trigger new CI solely for routine documentation.
