# Research collector v2 snapshot — 2026-12-09 UTC (2026-12-08 BRT)

**Status:** actual owner-run metadata collection; not benchmark inference, not runtime admission, not a verified developer allowlist.

## Source identity and reproducibility

- Owner attachment: `20261209-001644690-catalog-v2.zip`, SHA-256 `3fe4482da6e450e44242be0cbd906f8552f89323a570984c741b2b267c37155b`. ZIP CRC check passed for every entry. Raw 31 MiB ZIP retained as original chat attachment; not committed to Git due to size. This document preserves derived evidence and source identity, not the full raw snapshot. Do not claim raw archive is in Git.
- Collector attachment v2.0.1 SHA-256 `4d9d8982d0736d183283cdd682f7eb48e03933cc1938aa97c7668d5920971aec` matches documented collector available in analysis; output does not independently attest the executing script hash.
- Prior human/assistant preliminary classification input `ollama-selecao-preliminar-familias.csv` SHA-256 `5c666f041db4e3c1ff7d96dfd81b53f976796a84e6994f173e1b6e170c993813`. Join by Family to all tags.json records. This is an analytical snapshot only, not a production fixed model-name list. Provenance remains unverified; re-evaluate borderline and missing families, including multimodal general/coding.
- Recomputed selection CSV provided in chat (`ollama-catalogo-v2-selecao-recalculada.csv`), 3,786 rows, includes all statuses/aliases, prior developer/scope and selected canonical name. Use JSON for machine calculations (CSV decimals may be locale-formatted).

## Actual collection

| Metric | Value |
| --- | ---: |
| Start UTC | 2026-12-09 00:16:44.6909155 |
| End UTC | 2026-12-09 00:31:55.6688870 |
| Seconds | 910.977 |
| Workers | 8 |
| Families | 278/278 |
| Tags | 7713 |
| Manifest attempts/results observed | 7682/7682 |
| Cloud-name hints not queried | 31 |
| Tags with local weight descriptor | 7425 |
| Observed manifests without recognized local weight layer | 257 |
| Distinct observed manifest digests | 6615 |
| Alias tags (observed minus unique) | 1067 |
| Distinct requested metadata blobs | 6676 |
| Config blobs | 6512 (6511 verified) |
| License blobs | 164 (all independently rehashed from exported text successfully) |
| Verified blobs total | 6675 |
| Issues | 1 |
| Coverage | PARTIAL_OR_ISSUES |
| Full weights / inference | false / false |

All 7682 observed manifest rows have DigestHeaderVerified=false (collector recorded SHA-256 computed from bytes, not header-confirmed; raw manifest bytes are not exported, so cannot independently rehash them from parsed JSON). 7679 tag config records verified, 7387 of those lack capabilities; 292 have capabilities. A missing capability is not proof of incompatibility. One config digest `24a94682582c6045f4950846fc7711479dcecb478b86759f0306a2ef8484d318` (539 declared bytes) failed RESPONSE_LIMIT_EXCEEDED, affects qwen3-coder:30b, qwen3-coder:30b-a3b-q4_K_M and qwen3-coder:latest. Do not infer root cause or relax size/hash checks. Retry exact descriptor with bounded diagnostics, alternate verified family routes where applicable.

## Revised preliminary selection

Join prior 102 manually classified families to actual manifest/config records. 3786 tags, 3653 with local weight descriptor (93 families), 116 observed without recognized local weight layer and 17 cloud-name hints not queried. Do not equate missing recognized weight descriptor with cloud: MLX/other layouts also present. 3184 distinct local manifest digests. Before dedup: 909 supported Q2/Q3/Q4, 185 conditional Q5, 2556 other formats, 3 unknown due failed config. Dedup within selection by manifest digest, prefer explicit branch/quantization tag, non-latest and descriptive tag; retain aliases. After dedup: 693 supported (Q2_K=192, Q3_K_M=189, Q4_K_M=312), 185 conditional Q5, 91 families across supported/conditional; total 878 distinct candidates of those four formats. This is not admission; provenance/scope, runtime/geometry, local-only and license use conditions remain to verify. All 878 lack explicit config capabilities. 817 have collected license text, 61 lack license layer; none automatically excluded by license. 72 distinct license digests referenced by this subset (164 in entire inventory); exact texts must be reviewed for personal local free use, not classified as prohibitions by keyword. At least two collected license layers contain relative-path references rather than full terms, e.g. ../../../Qwen/CodeQwen1.5-7B-Chat/LICENSE and ../../../Qwen/Qwen2-7B/LICENSE. Verified bytes do not imply full license text. Preserve unknowns.

Collector's own selection-hints contains only 103 tag rows (13 families), because approved org references and general/coding keywords must both match. It produces 26 at 8 GiB and 12 at 5 GiB after dedup, not a trustworthy full selection. Links to Hugging Face/collections/google/... must distinguish collection owner; org hosting is not author attribution. Many relevant model pages omit links or wording; false negatives must enter review rather than silently disappear. CAT-02 requires multi-source provenance/model-card evidence, tri-state scope, unknown queue and regression coverage against this snapshot.

## Memory and branch simulation

Model floor from collected EstimatedRamFloorBytes (ceil(2 GiB + 1.10 * manifest bytes), excludes KV/recurrent allocations; no dedicated VRAM credit). Deduplicated Q2/Q3/Q4 only, conditional Q5 excluded. Group by collector's provisional family/config model_family/tag stem/weight quantization, unknown branch as singleton. Hypothesis: test all variants at first three distinct parameter sizes, skip only strictly larger sizes if third confirmed below performance floor. No actual pruning authorized: release, tuning, architecture, dense/MoE, active params, backend and equivalent runtime evidence missing. Context and live free RAM may further reduce counts; provenance correction may change the universe.

| Available GiB | Variants | Families | Provisional branches incl. singletons | Attempts if third size fails | Hypothetical skips |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 3 | 80 | 13 | 55 | 80 | 0 |
| 4 | 170 | 32 | 112 | 170 | 0 |
| 5 | 213 | 39 | 141 | 213 | 0 |
| 6 | 279 | 47 | 178 | 271 | 8 |
| 7 | 339 | 51 | 210 | 324 | 15 |
| 8 | 377 | 52 | 223 | 358 | 19 |
| 12 | 449 | 60 | 252 | 415 | 34 |
| 16 | 483 | 61 | 271 | 443 | 40 |
| 24 | 552 | 72 | 297 | 498 | 54 |
| 32 | 589 | 77 | 313 | 529 | 60 |
| 64 | 654 | 82 | 330 | 572 | 82 |

5 GiB branch distinct-size counts: 95 one, 21 two, 25 three, zero >3; 213 variants (73 Q2, 61 Q3, 79 Q4). 8 GiB: 120 one, 72 two, 15 three, 13 four, 3 five. 377 variants (122 Q2, 110 Q3, 145 Q4). These replace earlier rounded display-size simulations for this analytical snapshot. They demonstrate pruning alone saves little at low RAM because most branches are short. Confirmed branch-level evidence, measured RAM and runtime speed remain mandatory.

## Refined development acceptance criteria

- CAT-01/06: retain 16-worker configured default; this run used 8 and no stage-duration telemetry, so no measured scaling claim. Record request/byte counts, stage elapsed, retries, throttling, peak memory/CPU and connection reuse; incremental digest cache and resume; full inventory enrichment separate from inference budget; compare 8/16/32 under controlled same workload. Dedup metadata by digest before fetch; do not redownload unchanged verified blobs. 
- CAT-02: do not use link/keyword hint intersection as final filter. Verify actual organization and model role, handle collection paths, author vs base vs uploader, manual review for uncertain classification. Preserve all observed records and aliases; no static family allowlist. Test against the 103-vs-1094 tag discrepancy, including SmolLM and Qwen coding, and detect new families.
- CAT-03: review unique license texts/digests and upstream evidence, distinguish pointer/placeholder/missing terms from full text, do not infer mandatory payment from a royalty-free clause or generic use-policy restrictions. Keep missing/unknown candidates according to approved policy.
- CAT-04/05: preserve config failure reason, declared/observed bytes, safe HTTP status and retry; distinguish no recognized local weight layer from cloud and unsupported format. Add explicit missing-capability fallback following actual installed API/verified GGUF, not unconditional approval. Report exact manifest/config identity and size/quantization and independent per-variant eligibility. Include context/placement in real admission.
- CAT-07: export typed JSON primary, culture-invariant machine fields, per-stage counters and raw manifest/config bytes or content-addressed evidence sufficient for independent digest verification; avoid duplicative giant outputs while retaining journals and all statuses. CSV is for viewing, not machine numeric authority.
- CAT-09/10: verified branches and persisted evidence; compare actual pruning savings with hypotheses. Measure RAM and speed using real runs before tuning constraints. Do not use this snapshot as inference results.
