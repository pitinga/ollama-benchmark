# Functional coding benchmark — experimental subset protocol v1

**V3.8 integration status:** imported from PR #2 at `5a6f3e0b4349836632fbb794bc1616e6be4a8524` for development and CI only. The commands below describe the legacy experimental standalone workflow, not an approved V3.8 quality entry point. V3.8 handoff now exists in `adaptive/Functional.ps1`: after the performance ladder and release of the adaptive campaign lock, the Python runner independently revalidates the trusted local 2K/4K/8K/16K evidence, exact installed digest and Ollama version, and replays the 16K winner without overrides. The initial V3.8 cohort requires exactly 15 tasks per each of the three implemented adapters (45 total), otherwise stops. The legacy standalone default remains five. Live campaign invocation, additional effective option replay, hardware identity binding and actual dataset/runner validation remain pending; do not use as a release workflow yet. Real dataset compatibility and adversarial scoring remain unverified.

This opt-in companion runner adds objective test execution to the V3.7 hardware benchmark. It leaves Ollama-Benchmark.ps1, legacy checkpoints and the existing 14 lexical review fixtures unchanged. Run it **after** the hardware sweep, not concurrently. It is not a full official leaderboard reproduction.

| Suite | Initial implemented track | Scoring |
|---|---|---|
| EvalPlus 0.3.1 / HumanEval+ v0.1.10 | Python whole-function generation | Official untrusted_check primitives, base and extra tests; both must pass |
| Aider Polyglot (pinned exercise revision) | Python single-file exercise editing | Original exercise unittest tests, single attempt, no Aider agent/repair loop |
| MultiPL-E (pinned HF revision) | humaneval-js | Raw completion, dataset stop tokens and original test suffix, Node.js 24 |

Default: 5 deterministically selected tasks per suite; 15 total per model, one attempt, temperature 0, seed 42, 1024 output tokens. Change --limit (0 means all) or repeat --suite to choose tracks. Report pass@1 only after all scheduled tasks in a suite have terminal outcomes. Failures, invalid/truncated answers and evaluation timeouts are included in the denominator; API/infrastructure errors stop and remain pending. Aider subset results are **not** official Aider Polyglot scores; MultiPL-E uses this project's completion protocol and Node runtime; do not compare them directly with other leaderboards. HumanEval and MultiPL-E overlap semantically; never sum or average the three as independent accuracy estimates.

## One-time preparation

Use Python 3.11, Git and Docker Desktop configured for Linux containers. Install dependencies in a dedicated virtual environment; use only trusted upstream sources and review licenses before preparing. Commands from the repository root in PowerShell 7:

    python -m venv .quality-venv
    .\.quality-venv\Scripts\python.exe -m pip install evalplus==0.3.1 datasets==3.2.0
    git clone https://github.com/Aider-AI/polyglot-benchmark quality-data/aider
    .\.quality-venv\Scripts\python.exe quality/prepare.py --aider-checkout quality-data/aider --multipl-e-revision 28441b6024e71d4a1c1c0f6bf171c935cd5a43f2
    docker build -f quality/Dockerfile.evalplus -t ollama-quality-evalplus:0.3.1 quality
    docker pull node:24-bookworm-slim

The Aider adapter reads exact committed files from revision 7e0611e77b54e2dea774cdc0aa00cf9f7ed6144f, never local working-copy files or reference solutions. Preparation stores a bundle SHA-256 and upstream provenance. MultiPL-E uses a full HF commit SHA, not a floating branch. The official EvalPlus version supplies HumanEval+ and its dataset hash. No tasks are vendored in this repository. The local bundle contains trusted reference solutions and tests: **never send it to a model or publish it by default**. Only prompts and initial source files go to Ollama.

The Dockerfile pins the EvalPlus package, not every transitive dependency/base-image digest; the actual inspected local image ID is included in each evaluation manifest. Record/pin all dependencies and dataset hashes for final reproducible public releases. The data and image preparation steps use network access; candidate containers do not.

## Run

Start Ollama Desktop and verify ollama ps is empty. Do not run the hardware benchmark or other Ollama clients at the same time. The model must already be installed; this runner never pulls/deletes models. Use the exact tag. Default standalone example:

    python quality/run.py --model qwen3.5:4b

Recommended after a completed V3.7 campaign: use its actual folder, not a guessed run ID.

    $root = ".\ollama-benchmark-overnight"
    $id = (Get-Content "$root\current.json" -Raw | ConvertFrom-Json).RunId
    python quality/run.py --model qwen3.5:4b --campaign "$root\$id"

With --campaign, the script requires a completed run and matching installed model digest, chooses the fastest scored non-thinking measured configuration, records its provenance and hardware inventory, and shares the hardware benchmark's Windows exclusive lock. Optional --ctx, --gpu, --threads, --batch override the measured settings and are recorded. Without --campaign, the default lock path is relative to the current working directory (override --hardware-output if the hardware script was run elsewhere). The standalone host identity is limited; use a completed V3.7 inventory for hardware-linked comparisons.

Results live in quality-results/<manifest-hash>/ with manifest.json, atomic per-task checkpoints and summary.json. Rerun the exact same command with the same task bundle, model digest, runtime, image IDs and source to resume. A new manifest creates a new independent evaluation. Raw answers are local-only. The runner applies a 1 GiB available-physical-RAM reserve and a 0.5 GiB emergency floor; a separate estimated 1 GiB evaluation budget (768 MiB container cap + 256 MiB provisional host/engine overhead) requires 2 GiB free before executing a candidate in Docker. Inference and container attachment sample the emergency floor at intervals of up to 0.5 s, subject to OS probe/transport overhead. A resource failure is infrastructure failure, not a candidate score. The runner waits for an empty Ollama model inventory before code execution. The estimate and actual Docker/WSL resource behavior require real-machine validation. A client cancellation is not proof that the Ollama server has stopped; if an inference fails, inspect Ollama before resuming. It never force-stops unrelated models.

## Isolation and operational limits

Generated code is never executed by the host Python process. Each candidate is sent over stdin to a fresh Linux container, with no host mounts, Docker socket or network, a read-only root, a limited temporary filesystem, non-root UID/GID, dropped capabilities, no-new-privileges, memory/swap/CPU/PID/file-size limits, bounded captured output, wall timeout and exact-name cleanup verification. The evaluator images must be trusted and already present. No image auto-pull, shell expansion, or model-supplied Docker arguments. Only test fixtures and a single solution are supplied to the sandbox. A Docker container is not a perfect security boundary; use a disposable dedicated VM or hardened rootless engine for stronger isolation. This experimental scorer is not adversarially robust against code attempting to tamper with its own test process. No claim that the host memory reserve is an OS-enforced quota.

Current scoring uses the existing model-only protocol with single-file Python and JavaScript tasks. Future work: MBPP+, additional language adapters, actual Aider agent protocol, stronger tamper-resistant test harness, per-task hardware metrics, calibrated context/output budgets, full upstream reference-solution smoke tests, privacy-reviewed public aggregate exports, and platform validation. Do not enable automatic execution of untrusted model code within the V3.7 script.

## Sources and licensing

- EvalPlus: https://github.com/evalplus/evalplus/tree/v0.3.1 (Apache-2.0 project, see additional notices in LICENSE and upstream dataset terms; HumanEval+ originates in HumanEval).
- Aider Polyglot: https://github.com/Aider-AI/polyglot-benchmark — exercise copyright and licensing belongs to the individual Exercism language tracks; retain attribution and consult their licenses.
- MultiPL-E: https://huggingface.co/datasets/nuprl/MultiPL-E (dataset card MIT; underlying benchmark sources retain their applicable notices); https://github.com/nuprl/MultiPL-E.

No datasets or reference solutions are redistributed here. License review of all dataset assets is required before any public redistribution.

## Validation

    python -m unittest discover -s quality/tests -v

To explicitly enable real Linux-container tests after building/pulling the two images:

    $env:RUN_DOCKER_TESTS = '1'
    python -m unittest discover -s quality/tests -v

CI runs mocked host tests on Windows/Linux and exercises the three adapters with controlled synthetic passing/failing programs inside restricted Docker containers on Linux. Synthetic smoke results validate mechanics only; they are not results from an Ollama model or confirmation that every upstream task is compatible. The actual downloaded datasets and real-machine execution require separate validation.

### Adaptive V3.8 quality policy v2

The V3.8-only path uses deterministic blocks of up to five, suspends 0/5 cohorts, prioritizes promising cohorts, and stops when the maximum possible full-cohort score is <50%. A related same-language first-block >=3/5 can justify one limited rescue. The batch checkpoint stores generated answers locally before unloading the verified owned model; code evaluation starts only after idle and reserve recovery. A resumed session reuses saved generations. Incomplete scores remain null, with exact bounds and explicit stop reasons. Legacy standalone remains sequential. Requires exclusive benchmark-controlled Ollama use; external clients cannot be controlled by the lock. Real model reuse, resource pressure and recovery remain unvalidated on the target notebook.

### Expanded functional pilot

`prepare.py --expanded` adds MBPP+ v0.2.0 and pinned MultiPL-E Java/TypeScript to the original three cohorts. Build `Dockerfile.java` and `Dockerfile.typescript` as `ollama-quality-java:25` and `ollama-quality-typescript:24` before evaluation. Java enables assertions (`-ea`), TypeScript must compile successfully; MBPP preserves raw dataset inputs and uses the upstream deserializer and special oracle handling inside the sandbox. Expanded bundles explicitly identify the six-cohort profile; adaptive mode requires 15 exercises in each. This is a 90-task subset, not the full approved 330-task scope. Docker image builds resolve dependencies at build time; reproducible pinned image digests and real upstream dataset smoke remain required. No automatic installs during inference.

`--expanded` plus all three `--exercism-java`, `--exercism-javascript`, `--exercism-typescript` paths prepares expanded-v2 (11 cohorts). Checkouts must contain the pinned commits in exercise.py. Build `Dockerfile.exercise-node` as `ollama-quality-exercise-node:24` and the updated Java image. Reference solutions are trusted local assets only, excluded from prompts; real upstream reference validation is required before release. Single-file runtime-only subset, not the official full leaderboard protocol.

`--godot` after expanded-v2 prepares expanded-v3 (13 cohorts). Vendored upstream MIT task data from 1bdd3a4858a93b9b26ab425acfce9889b940c4e8; see godot-upstream-LICENSE.txt. Build Dockerfile.godot with official 4.7.2 Linux x86_64 SHA-256 as GODOT_SHA256, tag ollama-quality-godot:4.7.2. Headless model-only first-attempt scoring, no agent retry. All 30 positive/negative controls must pass; custom mobile fixtures reuse headless harness without GUT/GdUnit4 dependency.

`--gradle-testkit` after expanded-v4 selects expanded-v5 (15 cohorts). Build `Dockerfile.gradle` as `ollama-quality-gradle:9.1.0`; the 15 original TestKit fixtures use Gradle 9.1.0/Java 25, with 12 Groovy and 3 Kotlin DSL builds. The Gradle evaluator uses a separate provisional 2 GiB admission budget (1536 MiB cap + 512 MiB overhead) above the 1 GiB reserve, and a 240-second minimum evaluation timeout accounted for in the same campaign deadline. No Gradle build or model code runs on host. All reference and empty-candidate controls must pass before use.

### Repository-level SWE preparation (incomplete experimental adapter)

`python quality/swe_catalog.py` (requires `huggingface-hub==0.36.0`) retrieves only pinned data assets and verifies their content digests. Catalog rows are candidates, not scores or runnable tasks. Actual image recipes are not supplied yet. Prepare trusted Linux amd64 derived images individually: `/opt/quality-repo` must be a readable Git repository at the exact base commit, `/opt/quality/run-tests.sh` must be a reviewed, offline script receiving project directory and result JSON path, and output `{"tests":{"exact upstream test id":"PASS|FAIL|SKIP"}}` (or explicit `candidate_build_failed:true` for a candidate compile failure). No declared Docker volumes; local inspected image ID required; no host mounts, socket, network or runtime downloads. Tests and expected names are not included in prompts. Review a plan JSON array of `{"suite":"...","id":"...","checkout":"...","context_paths":["src/example"],"editable_paths":["src/example"],"image_id":"sha256:..."}` against the issue and exact base commit without using the gold solution to select files. Existing regular source files only; no test/build/config changes. `python quality/verify_swe.py --plan quality-data/swe-plan.json` validates actual base test transitions and gold patch under the same sandbox, and checkpoints verified tasks. `prepare.py --swe-verified quality-data/swe-verified.json` after expanded-v5 requires all seven cohorts with 15 valid image-bound receipts each; otherwise fails closed. 3.5 GiB evaluator budget above physical reserve, 600 s evaluation. Images are inspected lazily before evaluation; missing ones stop safely. No claim that all 105 real instances have been prepared or that scorer is adversarial-proof. Upstream sources: https://huggingface.co/datasets/AmazonScience/SWE-PolyBench_Verified/tree/b3fca77b637379f0c01ad86d18753a7ac1998b53 and https://huggingface.co/datasets/ByteDance-Seed/Multi-SWE-bench/tree/248f40688640af57eed4c739f2830b5ebe8877e6. Respect dataset and underlying repository licenses; keep data local.


### Reusable offline repository test recipes

The new image-local runner supports JUnit XML (Maven, Gradle, pytest) and Jest JSON
(JavaScript/TypeScript). It consumes a reviewed recipe with a fixed argv, explicit
report paths, and a one-to-one mapping of raw test identifiers to the exact pinned
dataset IDs. It refuses stale reports, duplicate IDs, empty reports, unsupported
statuses, XML entities, escaped paths, and exit codes inconsistent with observed
failures. It does not install dependencies, execute a shell command from model
output, or treat a successful exit as a passing test. Missing mapped tests remain
missing for the baseline and gold controls. The existing network-none sandbox
and exact image-bound verification are still mandatory.

For example, a prepared Python repository image can include the following
recipe at /opt/quality/recipe.json (illustrative test IDs, not a verified dataset
instance):

    {
      "schema": 1,
      "argv": ["python", "-m", "pytest", "--junitxml=.quality-report.xml"],
      "report_format": "junit",
      "report_globs": [".quality-report.xml"],
      "test_ids": {"[\"tests.test_example\",\"test_fix\"]": "tests/test_example.py::test_fix"}
    }

Maven offline argv can use mvn -o test, with report_globs set to the reviewed
module's target/surefire-reports/TEST-*.xml. Gradle offline can use gradle --offline
test and build/test-results/test/TEST-*.xml. Jest can invoke the preinstalled
Jest script using node node_modules/jest/bin/jest.js with --json --outputFile=.quality-report.json
--runInBand; the raw identifier is a JSON pair of repository-relative test file
and fullName. Each repository/commit requires its own dependency preparation,
exact test-ID mapping and reviewed command. Do not use these examples as
verified recipes without reproducing the actual transitions.

Copy swe_results.py, swe_recipe_runner.py and the reviewed recipe.json into
/opt/quality of the prepared, immutable Linux image; install
swe-recipe-tests.sh as /opt/quality/run-tests.sh. The base repo and dependency
environment must already be present, with no runtime downloads. Use verify_swe.py
against the pinned catalog and exact image ID. The runner is not a security
proof against a malicious repository/candidate forging its own test reports;
the existing isolated execution and reviewed editable-path restrictions remain.

verify_swe.py --continue-on-control-mismatch records failed base/reference
controls separately and continues to the next reviewed candidate. Infrastructure
failures still stop, and only actual successful controls enter the verified
bundle. The --rejections path defaults alongside the output; it is not a score
file. No actual SWE instance or complete 105-task corpus is claimed here.


### Deterministic SWE preparation queue

After downloading the pinned catalog, run `python quality/swe_plan.py --require-complete`. It selects only the remaining number needed to reach 15 verified instances per cohort, in deterministic digest order, without using reference solutions or test outcomes. The local queue contains issue text, repository/commit identity and an image-reuse key, but no gold/test patch, expected test names or scores. A partial existing verified bundle is checked and excluded from the next shortlist. Explicitly reviewed exclusions may be supplied with `--exclude` (JSON array of suite/id/reason). A candidate rejected for an old recipe is not automatically excluded: a revised recipe may succeed. No repository is cloned, image built or inference run by the queue builder. Review the source context and dependency environment, construct exact image IDs and use the existing `verify_swe.py --plan` to run base/reference controls. The CI validates selection from real pinned datasets but does not publish their contents or claim controls passed.

Audit hardening: verified bundles are bound to the exact candidate rows and evaluator source identity. Use a separate output when changing an already verified recipe or evaluator version; preserve old receipts. Duplicate/foreign candidates and aliased input/output paths fail closed.

Run `python quality/swe_images.py --queue quality-data/swe-preparation-queue.json --output quality-data/swe-image-inventory.json --probe` to resolve official candidate image tags to immutable manifest digests. A manifest result does not authorize use as a verified evaluator image: inspect the image, prepare reviewed offline recipe/context, and run actual base/reference controls. The GitHub Actions inventory checks real registry metadata without downloading layers.

If the private evaluator is forcibly stopped, a `functional-ownership.json` journal may remain `OWNED_INTENT`. Do not clear it automatically: on the same Linux Docker engine inspect `docker ps -a --no-trunc --filter label=ollama-benchmark.functional-session=<Token>` and verify that the parent and child are stopped. Review/remove only confirmed benchmark-owned containers and preserve the journal for explicit recovery. A Windows process job alone cannot prove Docker daemon cleanup.

The separate `swe-real-images.yml` workflow consumes the pinned inventory artifact and inspects real upstream images on disposable GitHub-hosted runners. It tests exact base identity and tool availability without running repository code. It is not the final 105-case verification workflow; reviewed recipes and base/reference controls are still mandatory. The pinned inventory artifact expires after seven days; generate and explicitly bind a replacement before reuse.


### Explicit functional ownership recovery

Inspect the pending journal from the repository root (no changes are made):

    python quality/recover_functional.py --campaign swe-preparation

For direct adaptive functional evaluation, use campaign `functional-standalone`; for a private campaign, use its exact 64-character campaign identity. Stop the original parent and child, review the exact labeled containers, and manually remove only confirmed owned containers if necessary. Once the same Docker engine reports zero containers, repeat with the exact JournalSha256 printed by inspection:

    python quality/recover_functional.py --campaign swe-preparation --clear-sha256 <JournalSha256> --confirm-stopped

Both benchmark locks, the same engine, zero session containers, and exact journal identity are mandatory. The original bytes are archived under their SHA-256 before the active record is cleared. This tool does not stop Ollama, remove containers, or clear performance runner ownership. Physical Windows/Docker Desktop recovery still requires homologation.


### Large-file reviewed contexts and Maven real-control matrix

A reviewed plan may optionally contain `context_ranges`, an object mapping a context path to a single inclusive, one-based line interval. For example, `"context_ranges": {"src/main/java/example/Adapter.java": [20, 100]}`. The full file must be a regular committed blob no larger than 512 KiB. Preparation records SHA-256 of its complete bytes and extracts the exact lines. The isolated worker checks the complete file hash and excerpt bytes against the same base commit. The prompt includes only the reviewed text and its line interval; the original 32 KiB aggregate prompt/context budget is unchanged. Source files remain restricted to the explicit editable path list; no test/config/build files are newly editable.

The existing `swe_reviewed_gson.py` and `swe-reviewed-gson.yml` paths now implement a shared offline Maven real-control matrix. The reviewed case table contains three Gson and two RocketMQ instances, each bound to the immutable inventory and independently reviewed issue/base paths. For large multi-module RocketMQ projects the recipe includes every expected fully qualified test class from the dataset's exact identifiers, with a bounded class selector and reactor modules; BASE and GOLD must still reproduce all expected test transitions. No gold patch is used to select context or test classes. The matrix is preparation/control evidence, not an automatically reusable task bundle or proof of all 105 cases.

The metadata-only upstream image preflight can try explicit unprivileged Git binaries with a copied Git directory. It records sanitized diagnostic categories and confirms exact ownership before removing a probe container. Concurrent Docker auto-removal is accepted only after confirming the exact container name is absent. No root evaluator fallback is permitted.


### Reviewed Day.js offline recipe

The real-control matrix now includes three independently reviewed Multi-SWE-Bench JavaScript Day.js cases (1008, 1019 and 1567). The pinned original harness parser (multi-swe-bench/multi-swe-bench at 24f493f8a103e72312ded4f6b9c89f081d69cb09, multi_swe_bench/harness/repos/javascript/iamkun/dayjs.py) records suite paths and file:leaf-title IDs. The Jest JSON adapter maps those exact IDs, not full ancestor names, omits skipped assertions as the upstream parser does, rejects ambiguous IDs and conflicting repeated test states, and requires all four timezone reports plus the full suite report. The four timezone phases are Pacific/Auckland, Europe/London, America/Whitehorse and UTC. The full suite runs offline with one worker, disabled coverage/cache, and a shared 480-second deadline. A failed prerequisite phase or missing report is infrastructure failure, not a scored result.

Preparation downloads only the exact Day.js asset at the pinned Multi-SWE revision and verifies its LFS or Git blob identity. The derived image copies the installed node_modules tree, independently fetches a shallow exact base, and removes known upstream checkout/patch/scripts. No npm install or original setup script is executed by the evaluator. It links the read-only dependency tree into the isolated scratch checkout rather than copying it to tmpfs. This is not a complete attestation of arbitrary upstream image contents. Actual BASE and GOLD controls must both pass before admission; these three recipes are provisional until CI evidence exists.


### Assemble verified local shards and diagnose infrastructure

Use `python quality/swe_assemble.py --catalog quality-data/swe-catalog.json --shard quality-data/verified-a.json --shard quality-data/verified-b.json --output quality-data/swe-verified.json --require-complete` to combine previously verified local task shards. The assembler checks exact candidate rows, evaluator hashes, image-bound control identities and counts, and unique repository PRs. It rejects conflicting duplicates and incomplete cohorts when completion is requested. Without --require-complete it saves partial verified metadata. It does not import historical sanitized CI receipts, pull images, generate test outcomes, or check local image availability; the runtime still requires the exact image IDs. Keep private task shards (which include upstream issue/source/patch content) out of public repositories and artifacts.

The real-control workflow now checks all immutable reviewed identities in a lightweight preflight before allocating heavy image runners. Recipe failures preserve only bounded, fixed diagnostic categories (missing dependency, permission, tool configuration, compilation, test discovery, incompatible runtime, timezone prerequisite, unexpected exit, output pipe). A failure cannot become a model score or a reusable terminal rejection. BASE/GOLD phase and previously confirmed BASE counters are recorded separately in infrastructure receipts. Day.js passes an explicit root, scratch cache path and test environment to the pinned Jest CLI. No raw candidate/build output is returned or published; these changes do not establish the actual cause of the old Jest or Maven failure until a real rerun.


### Reviewed Python preparation

The matrix includes a provisional yt-dlp #4841 case. Its original issue #4187 reports signed media URL failures; the exact base URL helper is covered by lines 2476–2497 of yt_dlp/utils.py. The independent PolyBench Python mapping supports exact pytest file:class:test identifiers through xunit1 XML file attributes, rejects collection/setup/teardown errors and ambiguous identities, and selects every expected test file (not merely failing tests). The base setup.cfg defines the download marker; use offline pytest with `-m "not download"`. A pinned upstream image is independently inspected, then its original checkout and known patch files are removed. The derived image must already have a working pytest installation; no network install is allowed. An unrecognized upstream unittest-format ID, missing dependency, missing test, context overflow or divergent control blocks admission. This case is not yet verified.


### Repeated Jest leaf identities and infrastructure diagnostics

The original Multi-SWE-Bench Day.js parser at revision 24f493f8a103e72312ded4f6b9c89f081d69cb09 stores suite/leaf IDs in sets. Different describe blocks can repeat a leaf title. The adapter now collapses identical outcomes in the leaf protocol only, while preserving strict rejection of contradictory outcomes, duplicate suites, malformed report objects and suites that did not execute assertions. Full-name Jest and JUnit identities remain strict. All actual expected BASE/GOLD transitions are still required.

Infrastructure receipts now distinguish malformed JSON, Jest path/schema/status issues, conflicting repeated outcomes, aggregate report budget, unresolved Java symbols, Java compiler incompatibility, blocked native build execution, test skipping, and trusted dataset test-patch format/target/context/permission failures. They do not contain raw test output or patch text. The Maven command scanner retains only bounded categories, even when an early diagnostic is followed by a long build log. Explicit non-skipping flags for RocketMQ are provisional; the POM may override them and the actual underlying Maven failures remain unverified. Strict git apply is preserved; no fuzzy application, patch rewriting, or test bypass.

Two more independently reviewed Day.js cases, #882 (issue #881, zero-valued parsing) and #1470 (issue #1465, localized invalid date text), are included in the reviewed matrix. Each uses the pinned immutable inventory and exact base source. They are provisional until actual controls pass.


### Local image readiness and additional Day.js reviews

Use `swe_assemble.py --check-images` to inspect the exact local Docker image IDs in the deterministic selected cohorts. `--require-ready` requires complete current-evaluator metadata and all 105 selected images available under the exact Linux/amd64 size/volume contract; otherwise it fails without writing the requested combined bundle. The check is read-only, never pulls, deletes or runs images, deduplicates inspection by image ID, and rejects an engine change. Availability is a point-in-time observation, not a new control run or a hardware qualification. The existing runtime still checks image identity.

Three further Day.js reviews use original issues #587/#953/#809 and exact base source: #589 quarter setter, #957 UTC month arithmetic, #872 UTC offset value. The #589 exact base test script has three timezone phases rather than four, so an explicit allowlisted legacy profile matches it. #882 also includes the independently reviewed public parsing type declaration; this does not guarantee that the reference patch fits the reviewed source boundary. Blank Jest leaf titles cannot generate upstream IDs; count their results for consistency without inventing an identifier. Distinguish invalid JSON and assertion identity errors. All expected BASE/GOLD transitions remain mandatory.

## P0 durable SWE inventory checkpoint

The complete original 105-entry, seven-cohort metadata-only registry inventory from run 47733714186 / artifact 16023046167 is now committed at `quality/data/swe-image-inventory-2026-12-07.json`. Independently reconstructed every exact identity, recipe key, image reference and pin; the canonical JSON digest recomputes to the original d7f333c6476463983fa234811a3300be74945d007375a5f1488e95c5f6277bdb. No source, issue prompts, gold patches, test patches, test names or outcomes are included; all controls_verified and local_image_ready flags remain false. Reviewed-control CI reads the committed inventory instead of an expiring Actions artifact, and verifies the existing exact checksum and all review identities before starting heavy jobs. Regression test added. The separate image preflight workflow has not been modified or rerun (all 105 bases already confirmed); future preflight maintenance should use the same pinned snapshot. No additional case approval or local image availability is implied.
