"""Read fixed, committed Aider/Exercism single-file exercise subsets.

Only source and official test assets enter the disposable evaluator. No
upstream build files, package scripts, hooks or candidate code run on host.
"""
import json
import re
from pathlib import PurePosixPath

REVISIONS = {
    "java": "d3f1c15fa3d0ab311826f452ef256614a134faba",
    "javascript": "ed04d5958be1d57da167bd978e271ed5895e89d5",
    "typescript": "73ab2c1b210431092f5a45683a96e2d3fb3012d1",
}
GROOVY_REVISION = "7ca9fa68fa02aa27aee182836308dd51baa386e9"
SUITES = {
    "aider-java": "java", "aider-javascript": "javascript",
    "exercism-java": "java", "exercism-javascript": "javascript",
    "exercism-typescript": "typescript", "exercism-groovy": "groovy",
}
EXTENSIONS = {"java": ".java", "javascript": ".js", "typescript": ".ts", "groovy": ".groovy"}


def safe_relative(name):
    return (isinstance(name, str) and len(name) <= 240
            and re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", name)
            and all(part not in (".", "..") for part in name.split("/")))


def validate(task):
    suite = task["suite"]
    lang = SUITES[suite]
    files = task.get("test_files")
    if (task["language"] != lang or not safe_relative(task.get("solution_path"))
            or not task["solution_path"].endswith(EXTENSIONS[lang])
            or not isinstance(task.get("stub"), str) or not task["stub"].strip()
            or not isinstance(files, dict) or not files or len(files) > 16
            or task["solution_path"] in files
            or not all(safe_relative(p) and p.endswith(EXTENSIONS[lang])
                       and isinstance(v, str) and v.strip() for p, v in files.items())):
        raise ValueError("Invalid exercise source/test layout.")


def enabled_tests(text, lang):
    if lang == "java":
        # Only remove the upstream learning-mode annotation, not arbitrary
        # disabled tests with known incompatibilities.
        return re.sub(r'(?m)^[ \t]*@Disabled\("Remove to run test"\)[ \t]*\r?\n', '', text)
    if lang == "groovy":
        return re.sub(r'(?m)^[ \t]*@Ignore[ \t]*\r?\n', '', text)
    return re.sub(r'\b(?:xtest|xit|xdescribe)\s*\(', lambda m: m[0][1:], text)


def exercise_tasks(root, revision, suite, git_text, excluded=()):
    lang = SUITES[suite]
    if not re.fullmatch(r"[a-f0-9]{40}", revision) or git_text(root, "rev-parse", revision+"^{commit}").strip() != revision:
        raise ValueError("Require exact committed exercise revision.")
    prefix = (lang + "/" if suite.startswith("aider-") else "") + "exercises/practice/"
    # ls-tree includes file mode; symlinks/submodules are not accepted.
    raw = git_text(root, "ls-tree", "-r", revision, "--", prefix)
    tree = set()
    for line in raw.splitlines():
        meta, sep, path = line.partition("\t")
        if sep and meta.split(" ", 1)[0] in ("100644", "100755"):
            tree.add(path)
    configs = sorted(p for p in tree if p.startswith(prefix) and p.endswith("/.meta/config.json"))
    rows = []
    for config in configs:
        base = config.removesuffix(".meta/config.json")
        slug = base[len(prefix):].strip("/")
        if slug in excluded or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", slug):
            continue
        meta = json.loads(git_text(root, "show", revision+":"+config))
        custom = meta.get("custom", {})
        if lang == "typescript" and (custom.get("flag.tests.tstyche") or custom.get("flag.tests.jest") is False):
            continue
        files = meta.get("files", {})
        solutions, tests = files.get("solution", []), files.get("test", [])
        examples = files.get("example", [])
        if (len(solutions) != 1 or not tests or len(tests) > 16 or len(examples) != 1
                or not all(safe_relative(p) and base+p in tree for p in solutions+tests+examples)
                or not all(p.endswith(EXTENSIONS[lang]) for p in solutions+tests+examples)
                or base+".docs/instructions.md" not in tree):
            continue
        source_path = solutions[0]
        # Standard runtime-only test subsets. Do not pretend that omitted
        # type-level or multi-file tasks are part of this protocol.
        if lang in ("javascript", "typescript") and ("/" in source_path or any("/" in p for p in tests)):
            continue
        if lang == "java" and not all(p.startswith("src/test/java/") for p in tests):
            continue
        if lang == "groovy" and not all(p.startswith("src/test/groovy/") for p in tests):
            continue
        prompt = git_text(root, "show", revision+":"+base+".docs/instructions.md")
        if base+".docs/instructions.append.md" in tree:
            prompt += "\n"+git_text(root, "show", revision+":"+base+".docs/instructions.append.md")
        test_files = {p: enabled_tests(git_text(root, "show", revision+":"+base+p),lang) for p in tests}
        if lang == "java":
            if not all("@Test" in v or "@ParameterizedTest" in v for v in test_files.values()):
                continue
            if any(re.search(r"(?m)^\s*@Disabled\b", v) for v in test_files.values()):
                continue
        elif lang == "groovy":
            if not all("Specification" in v for v in test_files.values()):
                continue
            if any(re.search(r"(?m)^\s*@(?:Ignore\w*|PendingFeature\w*)\b", v) for v in test_files.values()):
                continue
        elif any(re.search(r"\b(?:test|it|describe)\.skip\s*\(",v) for v in test_files.values()):
            continue
        row = {"suite": suite, "id": slug, "language": lang,
               "source": {"repository": "Aider-AI/polyglot-benchmark" if suite.startswith("aider-") else "exercism/"+lang,
                          "revision": revision, "protocol": "single-source-all-enabled-tests-v1",
                          "attribution": "Exercism "+lang+" track"},
               "prompt": prompt, "solution_path": source_path,
               "stub": git_text(root, "show", revision+":"+base+source_path),
               "test_files": test_files,
               "reference": git_text(root, "show", revision+":"+base+examples[0])}
        validate(row)
        rows.append(row)
    if len(rows) < 15:
        raise ValueError(f"{suite}: fewer than 15 supported upstream exercises ({len(rows)}).")
    return rows
