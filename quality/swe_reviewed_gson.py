"""Hosted preparation of a specifically reviewed real SWE instance.

No model inference, arbitrary dataset command, gold-derived context, or
publication of upstream source/patches. A green run requires real controls.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import prepare
import run
import swe
import swe_catalog
import swe_dayjs
import swe_maven_provider
import swe_pytest
import swe_image_preflight as preflight
import swe_plan
import swe_results
import verify_swe

HERE = Path(__file__).resolve().parent
REVIEW = {
    "suite": "swe-polybench-java",
    "id": "google__gson-2549",
    "repo": "google/gson",
    "base_commit": "5471932375be4bb0c27a8a1d38f9f4566d6da7db",
    "pinned_reference": "ghcr.io/timesler/swe-polybench.eval.x86_64.google__gson-2549@sha256:0babceda9ba919037873fe6811fc43fbfcc7c7ecc9b29ebcdf07b60aab359553",
    "issue": "https://github.com/google/gson/issues/2547",
    "context_paths": [
        "gson/src/main/java/com/google/gson/internal/bind/DefaultDateTypeAdapter.java",
        # Original issue explicitly covers java.util.Date subtypes. The
        # two SQL adapters at the reviewed base also parse with mutable
        # DateFormat instances. Timestamp delegates to the date adapter.
        "gson/src/main/java/com/google/gson/internal/sql/SqlDateTypeAdapter.java",
        "gson/src/main/java/com/google/gson/internal/sql/SqlTimeTypeAdapter.java",
    ],
    "argv": ["mvn", "-B", "-o", "-Dmaven.repo.local=/opt/quality-m2",
             "-Duser.home=/tmp", "-pl", "gson", "test"],
    "report_globs": ["gson/target/surefire-reports/TEST-*.xml"],
}
REVIEWS = {
    "google__gson-2549": REVIEW,
    "google__gson-2475": {
        **REVIEW,
        "id": "google__gson-2475",
        "base_commit": "7b5629bcfca156051253db7d6f6510db5862a967",
        "pinned_reference": "ghcr.io/timesler/swe-polybench.eval.x86_64.google__gson-2475@sha256:a4417b8dfc7de7b0338809ab9a3c406c61a53087e6650d5d96f2653f002fdf2a",
        "issue": "https://github.com/google/gson/issues/2407",
        # The issue reproduces JsonWriter.name outside an object. At
        # this exact base JsonTreeWriter already checks object membership.
        "context_paths": [
            "gson/src/main/java/com/google/gson/stream/JsonWriter.java",
        ],
    },
    "google__gson-2479": {
        **REVIEW,
        "id": "google__gson-2479",
        "base_commit": "4dfae77af3d543bea2782f85a154cc070290f086",
        "pinned_reference": "ghcr.io/timesler/swe-polybench.eval.x86_64.google__gson-2479@sha256:211cc41e401d9513dccac7a7a6dbcfa2cffc77eca28f3c8835cc7ecd3e7725e7",
        "issue": "https://github.com/google/gson/issues/2436",
        # The original issue specifically names the two registration methods
        # and their documentation. The full file exceeds the prompt budget.
        "context_paths": ["gson/src/main/java/com/google/gson/GsonBuilder.java"],
        "context_ranges": {"gson/src/main/java/com/google/gson/GsonBuilder.java": [646, 738]},
    },
    "apache__rocketmq-1636": {
        "suite": "swe-polybench-java", "id": "apache__rocketmq-1636",
        "repo": "apache/rocketmq",
        "base_commit": "44569e4df6620fff61e43d782815f93a97e748ea",
        "pinned_reference": "ghcr.io/timesler/swe-polybench.eval.x86_64.apache__rocketmq-1636@sha256:4fa452b663376889dbec3f94a91aec96de4ed1ff8be3c7b43cb5bf1ccccbcff3",
        "issue": "https://github.com/apache/rocketmq/issues/1110",
        # These are the four classes explicitly named by the original issue.
        "context_paths": [
            "client/src/main/java/org/apache/rocketmq/client/Validators.java",
            "store/src/main/java/org/apache/rocketmq/store/DefaultMessageStore.java",
            "broker/src/main/java/org/apache/rocketmq/broker/processor/SendMessageProcessor.java",
            "broker/src/main/java/org/apache/rocketmq/broker/processor/AbstractSendMessageProcessor.java",
        ],
        "context_ranges": {
            "store/src/main/java/org/apache/rocketmq/store/DefaultMessageStore.java": [350, 460],
            "broker/src/main/java/org/apache/rocketmq/broker/processor/SendMessageProcessor.java": [485, 550],
            "broker/src/main/java/org/apache/rocketmq/broker/processor/AbstractSendMessageProcessor.java": [125, 185],
        },
        "argv": ["mvn", "-B", "-o", "-Dmaven.repo.local=/opt/quality-m2",
                 "-Duser.home=/tmp", "-Dmaven.test.skip=false", "-DskipTests=false",
                 "-Dsurefire.skipAfterFailureCount=0", "-pl", "client,broker,store", "-am", "test"],
        "report_globs": ["**/target/surefire-reports/TEST-*.xml"],
        "select_expected_classes": True,
    },
    "apache__rocketmq-7964": {
        "suite": "swe-polybench-java", "id": "apache__rocketmq-7964",
        "repo": "apache/rocketmq",
        "base_commit": "b6efbb11ca599cdf0c0899479d1221d9cc65eeea",
        "pinned_reference": "ghcr.io/timesler/swe-polybench.eval.x86_64.apache__rocketmq-7964@sha256:dd5da87923ea219923a495558956ec36c6a11e40f544b9bebca5dfdb158459b2",
        "issue": "https://github.com/apache/rocketmq/issues/7963",
        "context_paths": [
            "broker/src/main/java/org/apache/rocketmq/broker/processor/ConsumerManageProcessor.java",
        ],
        "argv": ["mvn", "-B", "-o", "-Dmaven.repo.local=/opt/quality-m2",
                 "-Duser.home=/tmp", "-Dmaven.test.skip=false", "-DskipTests=false",
                 "-Dsurefire.skipAfterFailureCount=0", "-am", "-fae", "verify"],
        "report_globs": ["**/target/surefire-reports/TEST-*.xml"],
        "select_expected_classes": True,
        # Original PolyBench command uses the root reactor, verify, -fae
        # and this exact simple selector. The XML mapping remains FQCN.
        "exact_test_class": "org.apache.rocketmq.broker.processor.ConsumerManageProcessorTest",
    },
}
REVIEWS.update(swe_dayjs.REVIEWS)
REVIEWS.update(swe_pytest.REVIEWS)
INVENTORY_SHA = "d7f333c6476463983fa234811a3300be74945d007375a5f1488e95c5f6277bdb"

def maven_ids(baseline):
    """Exact Class.method convention of upstream JavaGenericParser.

    Parameterized method names may contain dots inside their suffix. Do not
    guess package/class aliases or accept an ambiguous/unrecognized format.
    """
    mapping = {}
    for identifier in sorted(baseline):
        match = re.fullmatch(
            r"((?:[A-Za-z_$][A-Za-z0-9_$]*\.)+[A-Za-z_$][A-Za-z0-9_$]*)\."
            r"([A-Za-z_$][A-Za-z0-9_$]*(?:\[[^\r\n]*\])?)", identifier)
        if match is None:
            raise ValueError("Unrecognized exact Maven test identifier")
        classname, name = match.groups()
        raw = swe_results.raw_id(classname, name)
        if raw in mapping or classname + "." + name != identifier:
            raise ValueError("Ambiguous Maven test identifier")
        mapping[raw] = identifier
    return mapping

def checked_review(inventory, review=REVIEW):
    rows = [row for row in inventory["tasks"]
            if (row["suite"], row["id"]) == (review["suite"], review["id"])]
    if len(rows) != 1:
        raise ValueError("Reviewed instance missing or duplicated in inventory")
    row = rows[0]
    for key in ("suite", "id", "repo", "base_commit", "pinned_reference"):
        if row[key] != review[key]:
            raise ValueError("Reviewed immutable identity differs: "+key)
    preflight.valid_pin(row)
    return row

def validate_review_table(inventory):
    """Cheap, complete metadata contract before any image is pulled."""
    seen=set()
    for ident,review in sorted(REVIEWS.items()):
        if ident!=review["id"] or ident in seen:
            raise ValueError("Invalid reviewed case table identity")
        seen.add(ident)
        checked_review(inventory,review)
        if not re.fullmatch(r"[a-f0-9]{40}",review["base_commit"]):
            raise ValueError("Invalid reviewed base commit")
        if not re.fullmatch(r"[^@\s]+@sha256:[a-f0-9]{64}",review["pinned_reference"]):
            raise ValueError("Invalid reviewed image pin")
        if not review["context_paths"] or not all(swe.safe_path(p) for p in review["context_paths"]):
            raise ValueError("Invalid reviewed context paths")
    return len(seen)

def checked_command(*args, timeout=120):
    subprocess.run(args, check=True, timeout=timeout,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def image_contract(ref,review=REVIEW):
    image = preflight.inspect(ref)
    if image is None:
        raise ValueError("Pinned upstream image not present")
    swe.inspect_image(run.docker, image["Id"])
    if (preflight.canonical_ref(ref) not in
            {preflight.canonical_ref(x) for x in image.get("RepoDigests") or []}
            or image.get("Config", {}).get("OnBuild")):
        raise ValueError("Pinned image identity or build contract not confirmed")
    if image.get("Config", {}).get("WorkingDir") != review.get("workdir","/testbed"):
        raise ValueError("Reviewed upstream checkout layout changed")
    return image["Id"]

def expected_class_selection(mapping):
    """All expected test classes, never select according to test outcomes."""
    classes=set()
    for key in mapping:
        classname, _=json.loads(key)
        if not re.fullmatch(r"(?:[A-Za-z_$][A-Za-z0-9_$]*\.)+[A-Za-z_$][A-Za-z0-9_$]*",classname):
            raise ValueError("Invalid reviewed Maven class selector")
        classes.add(classname)
    selector="-Dtest="+",".join(sorted(classes))
    if not classes or len(classes)>100 or len(selector)>4096:
        raise ValueError("Expected test classes exceed bounded Maven selection")
    return [selector,"-Dsurefire.failIfNoSpecifiedTests=false","-DfailIfNoTests=false"]

def build_recipe(row, work, checkout, review=REVIEW):
    if review.get("layout")=="dayjs":
        recipe=swe_dayjs.recipe(row,review)
    elif review.get("layout")=="pytest":
        recipe=swe_pytest.recipe(row)
    else:
        mapping=maven_ids(row["baseline"])
        argv=list(review["argv"])
        if review.get("select_expected_classes",False):
            selection=expected_class_selection(mapping)
            exact_class=review.get("exact_test_class")
            if exact_class:
                if selection[0]!="-Dtest="+exact_class:
                    raise ValueError("Pinned test class differs from original recipe")
                selection[0]="-Dtest="+exact_class.rsplit(".",1)[1]
            argv=argv[:-1]+selection+argv[-1:]
        recipe={"schema":1,"argv":argv,"report_format":"junit",
                "report_globs":review["report_globs"],"test_ids":mapping}
    context = work / "build-context"
    context.mkdir()
    # Only fixed reviewed build operations; no data-supplied Dockerfile,
    # commands, gold patch, network or host bind mounts.
    pin = review["pinned_reference"]
    (context / "Dockerfile").write_text(
        swe_dayjs.dockerfile(pin) if review.get("layout")=="dayjs" else
        swe_pytest.dockerfile(pin) if review.get("layout")=="pytest" else (
        f"FROM {pin} AS upstream\n"
        "FROM upstream\n"
        "USER 0:0\n"
        'SHELL ["/bin/sh", "-c"]\n'
        "WORKDIR /\n"
        "COPY base-git /opt/quality-repo/.git\n"
        "COPY --from=upstream /root/.m2/repository /opt/quality-m2\n"
        "COPY swe_results.py swe_recipe_runner.py recipe.json /opt/quality/\n"
        "COPY swe-recipe-tests.sh /opt/quality/run-tests.sh\n"
        "RUN rm -rf /testbed /home/fix.patch /home/test.patch "
        "&& chmod -R a+rX /opt/quality-repo /opt/quality-m2 /opt/quality "
        "&& chmod 755 /opt/quality/run-tests.sh\n"
        "USER 65534:65534\n"), encoding="utf-8")
    # Never copy the upstream Git object store. Only the separately fetched
    # shallow base checkout is included; no remote PR/gold objects.
    shutil.copytree(checkout / ".git", context / "base-git")
    for name in ("swe_results.py", "swe_recipe_runner.py", "swe-recipe-tests.sh"):
        shutil.copyfile(HERE / name, context / name)
    prepare.write_json(context / "recipe.json", recipe)
    return context, swe_catalog.digest(recipe)

def fetch_reviewed_base(checkout, commit, repo="google/gson"):
    if repo not in {r["repo"] for r in REVIEWS.values()} or not re.fullmatch(r"[a-f0-9]{40}",commit):
        raise ValueError("Unreviewed repository or base commit")
    env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1",
               GIT_CONFIG_GLOBAL="/dev/null", GIT_TERMINAL_PROMPT="0")
    def git(*args, timeout=30):
        return subprocess.check_output(["git", "-C", str(checkout), *args],
                                       env=env, timeout=timeout).decode("utf-8").strip()
    checkout.mkdir()
    git("init", "-q", "--template=")
    git("-c", "core.hooksPath=/dev/null", "fetch", "--quiet", "--no-tags", "--depth=1",
        "https://github.com/"+repo+".git", commit, timeout=120)
    git("update-ref", "refs/heads/benchmark-base", commit)
    git("symbolic-ref", "HEAD", "refs/heads/benchmark-base")
    if (git("rev-parse", "HEAD") != commit or git("rev-list", "--all", "--count") != "1"
            or git("rev-parse", "--is-shallow-repository") != "true"):
        raise ValueError("Expected one exact shallow base commit")
    # Count all reachable and unreachable commit objects, not just branches.
    objects=git("cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype)",
                timeout=60).splitlines()
    commits=[line.split(" ")[0] for line in objects if line.endswith(" commit")]
    if commits != [commit] or any(line.endswith(" tag") for line in objects):
        raise ValueError("Unexpected additional Git commits or tags in base image input")

# Exact, case-specific preflight. An unresolved symbol in the original test
# patch is a control-input defect, never a model failure or a passing control.
ROCKETMQ_1636_VALIDATORS = "client/src/main/java/org/apache/rocketmq/client/Validators.java"
ROCKETMQ_1636_BASE_BLOB = "1b96cd058ff129dc01d1d18aff44c0f0a6e8da1c"


def rocketmq_1636_symbol_conflict(row, base_source):
    if (row.get("id") != "apache__rocketmq-1636"
            or row.get("base_commit") != REVIEWS["apache__rocketmq-1636"]["base_commit"]):
        return False
    source = row.get("source", {})
    if (source.get("dataset"), source.get("revision"), source.get("asset_path"), source.get("asset_sha256")) != (
            swe_catalog.POLY_DATASET, swe_catalog.POLY_REVISION, "test.csv", swe_catalog.POLY_SHA256):
        raise ValueError("RocketMQ control input provenance mismatch")
    blob = hashlib.sha1(b"blob " + str(len(base_source)).encode("ascii") + b"\x00" + base_source).hexdigest()
    if blob != ROCKETMQ_1636_BASE_BLOB:
        raise ValueError("RocketMQ Validators base blob mismatch")
    added = "\n".join(line[1:] for line in row["test_patch"].splitlines()
                      if line.startswith("+") and not line.startswith("+++"))
    # Match only a narrow executable assertion or static import. Strip
    # comments and quoted literals; ambiguous forms go to real BASE/GOLD.
    code = re.sub(r'/\*[\s\S]*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'', "", added)
    referenced = re.search(
        r"(?m)^\s*(?:assert\w+\s*\([^;\n]*\bValidators\s*\.\s*TOPIC_MAX_LENGTH\b"
        r"|import\s+static\s+org\.apache\.rocketmq\.client\.Validators\.TOPIC_MAX_LENGTH\s*;)", code)
    declared = re.search(r"\b(?:int|long)\s+TOPIC_MAX_LENGTH\b", code)
    return bool(referenced and not declared
                and not re.search(rb"\bTOPIC_MAX_LENGTH\b", base_source)
                and re.search(rb"\bCHARACTER_MAX_LENGTH\b", base_source))


ROCKETMQ_1636_REPAIR_ID = "apache__rocketmq-1636-repair-v1"
ROCKETMQ_1636_TEST_PATH = "client/src/test/java/org/apache/rocketmq/client/ValidatorsTest.java"


def rocketmq_1636_repair_variant(row, base_source):
    """Explicit diagnostic variant; never mutate the pinned catalog row."""
    if (row.get("suite") != "swe-polybench-java" or row.get("repo") != "apache/rocketmq"
            or not rocketmq_1636_symbol_conflict(row, base_source)
            or row.get("baseline", {}).get(
                "org.apache.rocketmq.client.ValidatorsTest.testCheckTopic_TooLongTopic") != "FAIL"):
        raise ValueError("RocketMQ repair requires exact reviewed failing control")
    patch = row["test_patch"]
    lines = patch.splitlines(keepends=True)
    plain = [line.rstrip("\r\n") for line in lines]
    expected = [
        "     public void testCheckTopic_TooLongTopic() {",
        '-        String tooLongTopic = StringUtils.rightPad("TooLongTopic", Validators.CHARACTER_MAX_LENGTH + 1, "_");',
        "-        assertThat(tooLongTopic.length()).isGreaterThan(Validators.CHARACTER_MAX_LENGTH);",
        '+        String tooLongTopic = StringUtils.rightPad("TooLongTopic", Validators.TOPIC_MAX_LENGTH + 1, "_");',
        "+        assertThat(tooLongTopic.length()).isGreaterThan(Validators.TOPIC_MAX_LENGTH);",
    ]
    matches = [i for i in range(len(plain)) if plain[i:i+len(expected)] == expected]
    if (len(matches) != 1 or sum(line.count("Validators.TOPIC_MAX_LENGTH") for line in plain
                                if line.startswith("+") and not line.startswith("+++")) != 2):
        raise ValueError("RocketMQ repair test hunk differs from reviewed upstream change")
    index = matches[0]
    headers = [i for i in range(index) if plain[i].startswith("diff --git ")]
    if (not headers or plain[headers[-1]] != f"diff --git a/{ROCKETMQ_1636_TEST_PATH} b/{ROCKETMQ_1636_TEST_PATH}"
            or f"--- a/{ROCKETMQ_1636_TEST_PATH}" not in plain[headers[-1]:index]
            or f"+++ b/{ROCKETMQ_1636_TEST_PATH}" not in plain[headers[-1]:index]
            or not any(line.startswith("@@ ") for line in plain[headers[-1]:index])):
        raise ValueError("RocketMQ repair hunk is not in the exact reviewed test file")
    for i in (index+3, index+4):
        lines[i] = lines[i].replace("Validators.TOPIC_MAX_LENGTH", "127")
    repaired = "".join(lines)
    return dict(row, id=ROCKETMQ_1636_REPAIR_ID, test_patch=repaired,
                source=dict(row["source"], repair_protocol=ROCKETMQ_1636_REPAIR_ID,
                            original_id=row["id"], original_row_sha256=swe_catalog.digest(row),
                            original_test_patch_sha256=hashlib.sha256(patch.encode("utf-8")).hexdigest(),
                            repaired_test_patch_sha256=hashlib.sha256(repaired.encode("utf-8")).hexdigest()))


def check_rocketmq_1636_base(row, checkout):
    if row.get("id") != "apache__rocketmq-1636":
        return False
    source = subprocess.check_output(
        ["git", "-C", str(checkout), "cat-file", "blob", "HEAD:" + ROCKETMQ_1636_VALIDATORS],
        timeout=30)
    return rocketmq_1636_symbol_conflict(row, source)


def fetch_catalog(output,review=REVIEW):
    if review.get("layout")=="dayjs":
        catalog=swe_dayjs.fetch_catalog()
        prepare.write_json(output,catalog)
        return catalog
    from huggingface_hub import hf_hub_download
    source = Path(hf_hub_download(swe_catalog.POLY_DATASET, "test.csv",
                                  repo_type="dataset",
                                  revision=swe_catalog.POLY_REVISION, token=False))
    if source.stat().st_size > swe_catalog.MAX_FILE:
        raise ValueError("Pinned dataset exceeds budget")
    catalog = swe_catalog.build_catalog([(swe_catalog.POLY_DATASET,
        swe_catalog.POLY_REVISION, "test.csv", source.read_bytes(), None)])
    prepare.write_json(output, catalog)
    return catalog

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=sorted(REVIEWS)+[ROCKETMQ_1636_REPAIR_ID], default=REVIEW["id"])
    parser.add_argument("--inventory", type=Path, required=True)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--contract-only", action="store_true", help="Check all immutable reviewed identities without Docker")
    args = parser.parse_args()
    repair = args.case == ROCKETMQ_1636_REPAIR_ID
    review=REVIEWS["apache__rocketmq-1636" if repair else args.case]
    inventory,sha=swe_plan.read_bound(args.inventory,"UPSTREAM_IMAGE_INVENTORY_NOT_VERIFIED")
    if sha!=INVENTORY_SHA:
        raise ValueError("Inventory digest differs from reviewed input")
    if args.contract_only:
        if repair:
            parser.error("Repair variant requires actual controls")
        if args.report is not None:
            parser.error("Contract-only mode does not write a case report")
        print(json.dumps({"status":"REVIEW_TABLE_VALID","cases":validate_review_table(inventory),
                          "inventory_sha256":sha}),flush=True)
        return
    if args.report is None:
        parser.error("--report is required for actual controls")
    if not verify_swe.hosted_control_environment():
        parser.error("Use only a disposable Linux GitHub-hosted runner")
    if args.inventory.resolve() == args.report.resolve() or args.report.exists():
        parser.error("Report must be a distinct new path")
    report = {"schema": 1, "suite": review["suite"], "id": review["id"],
              "base_commit": review["base_commit"], "inventory_sha256": sha,
              "review_sha256": swe_catalog.digest(review), "controls_verified": False}
    if repair:
        report.update(id=ROCKETMQ_1636_REPAIR_ID, original_id=review["id"], variant_controls_verified=False)
    def record(status):
        report["status"] = status
        value = dict(report)
        value["sha256"] = swe_catalog.digest(value)
        prepare.write_json(args.report, value)
        print(status, flush=True)
    record("PREPARATION_STARTED")
    try:
        checked_review(inventory,review)
    except ValueError:
        record("REVIEW_IDENTITY_MISMATCH")
        raise
    with tempfile.TemporaryDirectory(prefix="swe-reviewed-") as temp:
        work = Path(temp)
        try:
            catalog_file = work / "catalog.json"
            catalog = fetch_catalog(catalog_file,review)
            selected = [r for r in catalog["tasks"] if
                        (r["suite"], r["id"]) == (review["suite"], review["id"])]
            if len(selected) != 1:
                raise ValueError("Reviewed task missing from pinned dataset")
            row = selected[0]
            if row["repo"] != review["repo"] or row["base_commit"] != review["base_commit"]:
                raise ValueError("Reviewed dataset identity changed")
            if review.get("layout")=="dayjs" and row["source"]["description_kind"]!="resolved-issues":
                raise ValueError("Day.js case requires an original issue, not a PR-description fallback")
            report["catalog_sha256"] = catalog["sha256"]
            if shutil.disk_usage("/").free < preflight.RESERVE_DISK + 2 * preflight.MAX_IMAGE_BYTES:
                raise RuntimeError("Insufficient disk for isolated derived image")
            pin = review["pinned_reference"]
            checkout = work / "checkout"
            fetch_reviewed_base(checkout, review["base_commit"], review["repo"])
            if repair:
                base_source = subprocess.check_output(
                    ["git", "-C", str(checkout), "cat-file", "blob", "HEAD:" + ROCKETMQ_1636_VALIDATORS],
                    timeout=30)
                original_row = row
                row = rocketmq_1636_repair_variant(original_row, base_source)
                report["original_catalog_sha256"] = catalog["sha256"]
                report["repair_provenance"] = row["source"]
                # Derived catalog is private to this disposable control run;
                # official source, cohort counts and historical receipts stay unchanged.
                catalog = dict(catalog, tasks=[row if item is original_row else item for item in catalog["tasks"]])
                catalog.pop("sha256")
                catalog["sha256"] = swe_catalog.digest(catalog)
                report["catalog_sha256"] = catalog["sha256"]
                prepare.write_json(catalog_file, catalog)
                record("REPAIR_VARIANT_PREPARED")
            elif check_rocketmq_1636_base(row, checkout):
                report["control_input_conflict"] = {
                    "phase": "BASE", "reason": "BASE_VALIDATORS_SYMBOL_REFERENCE_CONFLICT",
                    "asset_sha256": row["source"]["asset_sha256"],
                    "base_blob": ROCKETMQ_1636_BASE_BLOB,
                    "test_patch_sha256": hashlib.sha256(row["test_patch"].encode("utf-8")).hexdigest()}
                record("CONTROL_INPUT_INCOMPATIBLE")
                raise RuntimeError("Pinned test patch references symbol absent from exact base")
            checked_command("docker", "pull", "--platform=linux/amd64", pin, timeout=900)
            report["upstream_image_id"] = image_contract(pin,review)
            context, report["recipe_sha256"] = build_recipe(row, work, checkout, review)
            record("RECIPE_PREPARED")
            if repair:
                # Host resolves only the fixed provider POM; the model and
                # the reviewed source never execute with network access.
                provider_manifest = swe_maven_provider.prepare_cache(context, work)
                report["maven_provider_manifest"] = provider_manifest
                report["maven_provider_manifest_sha256"] = swe_maven_provider.digest(provider_manifest)
                record("MAVEN_PROVIDER_PREPARED")
            if shutil.disk_usage("/").free < preflight.RESERVE_DISK + preflight.MAX_IMAGE_BYTES:
                raise RuntimeError("Disk reserve would be exceeded by derived image")
            tag = "ollama-quality-swe-reviewed:" + row["id"].replace("__", "-")
            # Unique disposable runner; do not replace an existing tag.
            if preflight.inspect(tag) is not None:
                raise RuntimeError("Reviewed image tag already exists")
            checked_command("docker", "build", "--network=none", "--pull=false",
                            "--platform=linux/amd64", "-t", tag, str(context), timeout=600)
            image = run.image_id(tag)
            swe.inspect_image(run.docker, image)
            report["derived_image_id"] = image
            # Check only the exact prepared base and known upstream paths;
            # this is not a proof that an arbitrary upstream image is gold-free.
            checked_command("docker", "run", "--rm", "--pull=never", "--network=none",
                            "--read-only", "--user=65534:65534", "--cap-drop=ALL",
                            "--security-opt=no-new-privileges", "--memory=128m",
                            "--pids-limit=32", "--entrypoint", "/bin/sh", image, "-c",
                            ("test ! -e /home/dayjs && test ! -e /home/fix-run.sh && "
                             if review.get("layout")=="dayjs" else "")+
                            "test ! -e /testbed && test ! -e /home/fix.patch && "
                            "test ! -e /home/test.patch && "
                            "test \"$(git -c safe.directory=/opt/quality-repo -C /opt/quality-repo rev-list --all --count)\" = 1")
            if repair:
                report["maven_provider_probe"] = swe_maven_provider.offline_probe(image, provider_manifest)
                if report["maven_provider_probe"]["status"] != "PASS":
                    record("MAVEN_PROVIDER_OFFLINE_FAILED")
                    raise RuntimeError("Offline Surefire provider probe failed")
                record("MAVEN_PROVIDER_OFFLINE_VERIFIED")
            if review.get("layout")=="pytest":
                try:
                    checked_command("docker","run","--rm","--pull=never","--network=none",
                        "--read-only","--user=65534:65534","--cap-drop=ALL",
                        "--security-opt=no-new-privileges","--memory=128m","--pids-limit=32",
                        "--tmpfs","/tmp:rw,noexec,nosuid,nodev,size=32m,mode=1777",
                        "--env","HOME=/tmp","--env","PYTHONDONTWRITEBYTECODE=1",
                        "--entrypoint","python3",image,"-m","pytest","--version",timeout=30)
                except (subprocess.CalledProcessError,subprocess.TimeoutExpired):
                    record("PYTEST_RUNTIME_UNAVAILABLE")
                    raise
            entry = {"suite": row["suite"], "id": row["id"], "checkout": str(checkout),
                     "context_paths": review["context_paths"], "editable_paths": review["context_paths"],
                     "image_id": image}
            if "context_ranges" in review:
                entry["context_ranges"]=review["context_ranges"]
            plan = work / "plan.json"
            prepare.write_json(plan, [entry])
            output = work / "verified.json"
            # No source/patch/test IDs in the artifact. The controls still use
            # the full exact catalog, image, context and evaluator identity.
            task = verify_swe.reviewed_task(row, entry)
            report["task_identity"] = swe.key(task)
            record("CONTROLS_STARTED")
            result = subprocess.run([sys.executable, str(HERE / "verify_swe.py"),
                        "--github-hosted", "--catalog", str(catalog_file), "--plan", str(plan),
                        "--output", str(output), "--hours", "0.5",
                        "--continue-on-control-mismatch"], timeout=1800, check=False)
            existing = verify_swe.read_existing_controls(output, {(row["suite"], row["id"]): row})
            verified = existing.get((row["suite"], row["id"]))
            if result.returncode or verified is None:
                infrastructure=output.with_name(output.stem+"-infrastructure.json")
                if infrastructure.is_file():
                    evidence=json.loads(infrastructure.read_text(encoding="utf-8"))
                    checksum=evidence.pop("sha256",None)
                    if (evidence.get("schema")!=1 or swe_catalog.digest(evidence)!=checksum
                            or evidence.get("identity")!=report["task_identity"]):
                        raise ValueError("Invalid infrastructure evidence")
                    report["infrastructure"]=evidence
                journal=output.with_name(output.stem+"-rejections.json")
                if journal.is_file():
                    value=json.loads(journal.read_text(encoding="utf-8"))
                    checksum=value.pop("sha256",None)
                    if value.get("schema")!=1 or swe_catalog.digest(value)!=checksum:
                        raise ValueError("Invalid control rejection evidence")
                    rejected=[r for r in value["records"] if r.get("identity")==report["task_identity"]]
                    if len(rejected)==1:
                        report["rejection"]=rejected[0]
                record("CONTROL_MISMATCH_OR_INFRASTRUCTURE")
                raise RuntimeError("Real base/gold controls not verified")
            report["control_identity"] = verified["controls"]["identity"]
            report["control_counts"] = {k:verified["controls"][k] for k in
                ("expected_tests","base_passed_tests","reference_passed_tests")}
            report["controls_verified"] = not repair
            if repair:
                report["variant_controls_verified"] = True
            report["base"] = "FAIL_WITH_EXACT_TRANSITIONS"
            report["gold"] = "PASS"
            record("REPAIR_VARIANT_VERIFIED" if repair else "VERIFIED")
        except Exception as exc:
            if report["status"] not in ("CONTROL_MISMATCH_OR_INFRASTRUCTURE","PYTEST_RUNTIME_UNAVAILABLE","CONTROL_INPUT_INCOMPATIBLE","MAVEN_PROVIDER_OFFLINE_FAILED"):
                report["error_type"] = type(exc).__name__
                record("PREPARATION_OR_INFRASTRUCTURE_FAILED")
            raise

if __name__ == "__main__":
    main()
