---
title: "ADR-0001: Single operational orchestrator and explicit failure boundaries"
status: "Proposed"
date: "2026-12-07"
authors: "Project owner and engineering assistant"
tags: ["architecture", "stabilization", "ollama"]
supersedes: ""
superseded_by: ""
---

# ADR-0001: Single operational orchestrator and explicit failure boundaries

## Status
Proposed in E02, aligned with approved stabilization objectives. Implementation and proof remain pending. Preserve existing safety constraints; any optional stopping of non-benchmark Ollama requires explicit owner authorization and safe restoration plan.

## Context
V3.7 had centralized state, logs, finalizer, retries and cleanup; V3.8 adds real provenance, private stores and controlled servers but splits control across packaging, RC, queue, pilot, campaign, runtime and quality. Failure classification and ownership recovery cross these boundaries inconsistently. CI job 147049382105 proves valid CPU inference followed by fatal hybrid placement mismatch. The existing display inventory is not compute capability evidence. Physical startup root exception remains unknown.

## Decision
Retain modular PowerShell and private verified store; consolidate control into one production orchestrator. Package bootstrap only verifies/extracts, resolves dependencies and delegates. RC entrypoint owns orchestration and final result; queue schedules candidate work; model service handles staged/installed digest materialization; server manager owns locks/leases/port selection/start/health/stop/recovery; runtime returns typed outcomes; checkpoint service owns atomic evidence and compatibility; reports/event sink owns durable logs; quality remains an optional adapter. Do not collapse into a monolith or rewrite in Go. Compatibility entrypoints delegate to the same services or remain clearly diagnostic, never duplicate production policy.

```mermaid
flowchart TD
 A[Portable PS1: verify and extract] --> B[Session orchestrator: locks, deadline, logging]
 B --> C[Reconcile ownership and hardware]
 C --> D[Incremental catalog and model admission]
 D --> E[Verified model materialization]
 E --> F[Owned server manager: free port and health]
 F --> G[Runtime probe and effective profile]
 G --> H[Persist result and checkpoint]
 H --> I{More eligible work and time?}
 I -->|Yes| D
 I -->|No| J[Finalize: cleanup, receipts and exit status]
 G -->|Recoverable| K[Isolate and verify idle]
 K --> H
 F -->|Unsafe or unknown ownership| J
 B -->|Failure| J
```

### State and ownership contract
- Session state: CREATED → LOCKED → RECOVERING → READY → RUNNING → FINALIZING → terminal (COMPLETE, PARTIAL, NO_WORK, RETRYABLE, UNSAFE). Crash before finalization becomes INTERRUPTED on next proven-safe reconciliation. Persist transitions before effects; reconcile original journals before new work.
- Server state: START_INTENT → WRAPPER_ASSIGNED → CHILD_IDENTIFIED → HEALTHY → STOPPING → STOPPED; interrupted state retains receipt, PID+start time+exe hash, job identity, port, store digest and nonce. Never kill by process name or port alone. Use job termination for current owned processes, safe verified recovery of residuals, bounded listener wait. Foreign port is avoided, not terminated. Never treat port-free alone as offline proof. Separate operational endpoint from measurement identity.
- Candidate: DISCOVERED → REVIEW_PENDING → ADMITTED → STAGED → PROFILE_PENDING → MEASURED or DEFERRED/REJECTED; no quality credit until verified qualified rung >=16K. Cache profiles remain independent. Unverified configuration must not invalidate already valid CPU samples.
- One shared absolute work deadline and separately bounded setup/cleanup. Check budget at every expensive transition. Keep default physical 12h; hosted duration manual 5/30/60 with explicit escalation policy.
- Immutable content-addressed evidence remains authoritative. Introduce explicit versioned compatibility keys for catalog rows, model artifacts, probe settings, protocol and environment; operational port/session id is separate. Do not rebind old evidence to a new protocol by editing hashes; keep historical records if compatibility cannot be proven.
- GPU state: UNKNOWN, CPU_ONLY_CONFIRMED, GPU_OBSERVED, HYBRID_OBSERVED, UNAVAILABLE or FAILED_PROBE (proposed names). OS display inventory only hint. Actual Ollama backend and measured allocation determine eligibility; always verify requested placement. An unsupported alternative may be skipped; never invent successful GPU measurement.
- Error contract (proposed names): CONFIG_UNSUPPORTED (skip probe after verified cleanup), MODEL_UNSUPPORTED (skip model after cleanup), TRANSIENT (bounded retry/restart owned service), RESOURCE_DEFERRED (bounded wait/requeue), DEADLINE (safe partial exit), INTEGRITY/OWNERSHIP_UNRESOLVED (fail closed), INTERNAL (preserve first error, stop unless demonstrably isolated). Record stage, candidate/digest, request/profile, exception, HTTP code, attempt, cleanup proof and disposition. No generic catch-and-continue. Runtime clean unload and verified idle may clear known-owned intent for recoverable failures; ambiguous identity always blocks. Preserve original and secondary cleanup errors.
- Exit contract to implement: 0 useful complete; 2 deadline/partial with evidence; 3 retryable infrastructure; 4 no eligible or no valid work; 1 fatal/unsafe (proposed compatibility with V3.7). CI requires explicit valid sample/receipt and cleanup evidence, not exit code alone; planned short time-budget tests may finish with 2 if useful and clean. Distinguish no valid work at deadline, never pass it.
- Sleep prevention temporary only; restore finally. Persistent logs, reports and diagnostics with sanitized publication. No changes to user model store or OS persistent settings.

## Consequences
- POS-001: single ownership and error boundary reduces duplicate checks and manual recovery.
- POS-002: useful progress survives unsupported GPU/model alternatives while preserving safety.
- POS-003: production entrypoint and CI share contract; easier test injection at narrow interfaces.
- NEG-001: migration and compatibility checks require care; some old measurements cannot safely be reused.
- NEG-002: dedicated lifecycle and staged verification remain necessary; costs must be measured before optimization.
- NEG-003: real GPU and forced interruption evidence still needed; hosted CPU success is not hardware homologation.

## Alternatives considered
- ALT-001: revert wholesale to V3.7 shared server/exhaustive search. Reject: loses adaptive strategy and stronger isolation/provenance.
- ALT-002: keep patching each nested stage separately. Reject: repeated policy and failure propagation are the observed systemic problem.
- ALT-003: reuse or stop every running Ollama by process name. Reject: unsafe for unrelated workloads and models; only verified owned scope may be terminated automatically.
- ALT-004: rewrite in Go or add Docker to default. Reject: contrary to owner decisions and increases current delivery risk.
- ALT-005: retain verified private server model, refactor control plane incrementally (selected). Preserve original entry contracts where practical; no unsafe migration.

## Implementation and rollback
E03/E04 first establish orchestrator lifecycle and recovery, with test contracts T01–T04. Pull forward narrow E05/E08 GPU gating/error classification (T05) as E2E blocker. E05–E10 complete resource/catalog/storage/runtime/checkpoint/report services. E11/E12 test in each coherent cycle; E13 manual duration gates. Keep V3.7 source and historical artifacts immutable. Roll back code via reviewed commits, not deleting journals or data; if schema changes, retain original evidence and refuse incompatible reuse. No release until required exact artifact gates, independent review and physical homologation.

## References
[Phase 1 audit](../V3.8-STABILIZATION-PHASE1-AUDIT.md), [stabilization plan](../V3.8-STABILIZATION-PLAN.md), [real E2E failure](https://github.com/pitinga/ollama-benchmark/actions/runs/47939605655).
