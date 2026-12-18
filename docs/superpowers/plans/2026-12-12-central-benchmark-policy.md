# Central benchmark policy implementation plan

> **For agentic workers:** use superpowers:executing-plans (or subagent-driven-development if available). Read AGENTS.md and current HANDOFF first. Execute test-first and retain one consolidated CI cycle; do not publish isolated source changes.

**Goal:** Change a methodology parameter in exactly one place without editing algorithms, memory checks, logs, the functional evaluator or CI.

**Architecture:** Use one version-controlled, bundled JSON configuration at `adaptive/benchmark-policy.json` because both PowerShell and Python consume policy. `Get-AdaptiveFrontierPolicy` in `adaptive/Policy.ps1` is the PowerShell accessor, not a second source of defaults. Python loads the same immutable local file; CI uses the same accessor/config. Validate the configuration and include its normalized identity in campaign, queue, probe and functional admission identities. Derive runtime context values, stage labels and ordered rungs. The existing numeric names in old receipts are schema identifiers, not current configuration. Keep historical readers separate and fail closed when an old or incompatible receipt is used for the current policy.

**Spec:** [Approved methodology](../../V3.8-FRONTIER-METHODOLOGY.md). The owner identified distributed hardcoded contexts as an architectural defect on 2026-12-12.

## Global constraints
- Preserve A = 8192 only, q4_0 and Q2_K; B = 8192 then 65536 after a valid minimum-context pass, two caches, four weights; C = highest qualified context per retained finalist.
- At least 10 tokens/s, eight existing tuning alternatives; collect TTFT but never use it for decisions.
- Preserve admission, exact model digest, resources, ownership, checkpoint integrity, functional sandbox, license gates, no model deletion, current pinned runtime versions, and 15-minute ordinary campaign budget. No extended run or merge/release.
- Treat byte buffer lengths, GGUF dimension ranges, historical context values and synthetic test inputs separately from current evaluation policy. No global find/replace of numeric tokens.
- Do not cancel current baseline CI just to launch another iteration. First evaluate runs 48970151808 and 48970151887 against commit 98e54b8; integrate this refactor and any remaining relevant corrections in the next single code cycle. Source execution requires tests; no local pwsh in current environment.

## Configuration contract (proposed)
A single JSON object, with fields named by semantics rather than a specific context:
```json
{
  "MinimumContext": 8192,
  "TargetContext": 65536,
  "MinimumTokensPerSecond": 10,
  "KvCaches": ["q4_0", "q8_0"],
  "WeightQuantizations": ["Q2_K", "Q3_K_M", "Q4_K_M", "Q5_K_M"],
  "DesiredWeight": "Q4_K_M",
  "TuningAlternatives": 8,
  "TtftDecisionEnabled": false
}
```
First and last entries in each ordered list define initial and maximum profiles; derive them rather than duplicate. Keep prompt fraction, output target, repeated sample count and current tuning rules in the same policy where they are shared. Keep technical estimator bounds and historical-only review baseline in explicitly named, separate compatibility settings. A policy file must be mandatory in the packaged runtime; no fallback defaults scattered across consumers. A changed policy must produce a distinct identity and cannot reuse an old measurement or authorization as new evidence.

## Verified current findings (98e54b8)
- adaptive/Frontier.ps1 lines 5–22, 51: central policy exists but its own context checks repeat the literals.
- adaptive/Qualification.ps1 lines 7, 127–130: first context, ladder and quality minimum duplicated, and legacy short workload chosen by a literal.
- adaptive/Functional.ps1 lines 11–20: separate hardcoded context/sequence validation. quality/run.py lines 444–478: independently hardcoded functional policy and representative workload.
- adaptive/PrivatePilot.ps1 line 63, adaptive/AutoReview.ps1 lines 199–201: reviewed and runtime geometry gates separately identify current contexts. Existing review generation/staging at 2048 is historical metadata, not actual inference; do not discard the integrity check.
- adaptive/Policy.ps1 lines 17–18: old ladder and 16K functional minimum; legacy helpers in Scheduler/Compression/PrivateQueue still use historical policy. Isolate rather than silently use these in production.
- adaptive/FrontierQueue.ps1 line 112: hardcoded log text; Campaign and PrivateQuality use context-specific receipt labels. .github/workflows/validate-real-ollama.yml lines 195,199 and tests/Adaptive.RealOllama.Tests.ps1: hardcoded integration contexts.
- Hardware and AutoReview also contain technical bounds and byte buffers (65536 bytes), which are NOT context settings.

## Review focus
- Changing only minimum and target values must change scheduler, memory admission, replay, reporting and real CI consistently; no intermediate inference.
- Invalid policy (missing file, invalid type/range, minimum >= target, unsupported cache/weight or unsafe resource policy) fails before inference.
- Old 2K/16K receipts, changed policy identity, tampered admissions, or mismatched packaged policy cannot authorize new runs.
- Model native context limit and RAM still gate execution; numeric test fixtures and byte sizes are not reconfigured by accident.
- TTFT remains telemetry and functional comparisons remain scoped to comparable task cohorts.

## Tasks (one integrated cycle)
### 1. Test-first configuration contract
- [ ] Add `tests/Adaptive.PolicyCentralization.Tests.ps1` and corresponding Python unit tests in `quality/tests/test_adaptive_policy.py`. Test defaults and a temporary isolated 16384/32768 policy fixture, expected rungs, derived target, invalid schema and policy identity mismatch. The alternate policy is a synthetic test, not permission to change approved production values. Add a static regression guard for active policy decisions that contain literal context values outside the canonical config or explicitly documented compatibility/technical allowlist.
- [ ] Run tests against pre-refactor baseline; observe failure for absence of the canonical contract. If local exact runtime unavailable, record NOT RUN rather than invent a red/green result.
- [ ] Add JSON, validate and load through Policy.ps1 and quality/adaptive_policy.py. Include exact file in packaging required-file set and artifact verification; test extracted portable artifact. Verify policy changes invalidate queue/campaign and functional admissions, preserve explicit historical readers.

### 2. Route all active decisions through policy
- [ ] Replace active literals in Frontier, Qualification, Scheduler (parameterized initial context), Campaign, Runtime, AutoReview, PrivatePilot, PrivateQuality, FrontierQueue, Functional, and Invoke-Ollama-PrivateQueue. Pass context from current probe or selected policy, never from a second default. Derive status/phase identifiers by semantics; version the new schema if required. Keep old receipt names and compatibility path isolated and read-only for historical data. Review direct entry points and legacy queue references, prevent use of old policy by production.
- [ ] Keep review integrity baseline explicit and use the requested context for actual RAM calculations before download/measurement. Preserve conservative bounds and native context limits.
- [ ] Tests: alternate policy drives complete A/B traversal, minimum pass gates target, phase C only greatest approved context, same-context memory guard, old receipt refusal and maximum stop. Assert minimum rate threshold and TTFT independence under same contract.

### 3. Python replay and CI alignment
- [ ] quality/run.py and private replay/admission consume the same file, verify exact policy identity and derive expected rung list, representative workload and floor; never trust a caller-supplied weaker policy. Keep historical schema support separate.
- [ ] Update real hosted fixture scripts and workflow to read canonical policy, report actual configured contexts; keep independent literal assertions for default acceptance in focused policy tests. Update CI path filters for JSON changes including functional validation, and verify package tests. No heavy SWE or extra soak triggered by this refactor.
- [ ] Run focused tests, all applicable PowerShell, Python, packaging and real integration checks once on consolidated SHA; inspect actual receipts for only configured contexts. Record local unavailable tools and any failing cases.

### 4. Acceptance and handoff
- [ ] Demonstrate by changing ONLY the configuration in an isolated test fixture (not the owner-approved repository defaults) that all current consumers agree. Review complete diff and audit remaining literals with reasons. Verify HANDOFF and methodology. Publish one fast-forward commit to current feature branch after existing CI evidence is reviewed, without duplicate dispatch. No claim of completion before actual test evidence.

## Implementation ledger — 2026-12-12

- Canonical config, PowerShell/Python loader and policy-bound receipts implemented; source and hosted CI wiring prepared. Focused Python loader test passed locally with exact Git blob content (missing-module baseline failed; no behavioral red claimed).
- Alternate 16K/32K + 11 t/s PowerShell traversal/memory and Python private replay tests added; AST regression guard scoped to current orchestration. Full test execution pending CI.
- Ruling: use raw JSON bytes SHA-256 rather than a language-dependent normalized serialization; exact packaged file is common to both languages. This deliberately invalidates old checkpoints even if only formatting changes. Legacy method readers remain separate.
- Ruling: retain 8K minimum/64K maximum supported policy range, two ordered contexts, supported cache/weight prefixes, fixed Q5 safety proof and TTFT false. Historical-only defaults and technical limits are not configurable current methodology values. Existing standalone historical development pilot is not part of portable current A/B/C.
- Prior real integration failed at four-minute recovery deadline after full valid samples; test-only recovery scenarios now allow eight minutes, no production time change. Prior PowerShell passed. Final acceptance checkboxes remain open pending new SHA actual CI evidence and cross-batch/physical acceptance.
