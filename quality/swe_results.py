"""Bounded normalization of actual repository test reports. No guessed upstream IDs."""
import json
from pathlib import Path
import xml.etree.ElementTree as ET

MAX_BYTES = 16 * 1024 * 1024
MAX_TESTS = 25000

def read_report(path):
    path = Path(path)
    if not path.is_file() or path.stat().st_size > MAX_BYTES:
        raise ValueError("Missing or oversized report")
    with path.open("rb") as stream:
        raw = stream.read(MAX_BYTES + 1)
    if not raw or len(raw) > MAX_BYTES:
        raise ValueError("Empty or oversized report")
    return raw

def raw_id(*parts):
    if not all(isinstance(p, str) and p and len(p) <= 4096 for p in parts):
        raise ValueError("Invalid test identifier")
    return json.dumps(parts, ensure_ascii=True, separators=(",", ":"))

def add(rows, name, status):
    if name in rows or len(rows) >= MAX_TESTS:
        raise ValueError("Duplicate test ID or report exceeds test budget")
    rows[name] = status

def junit(path):
    raw = read_report(path)
    # Restrict to UTF-8 XML and reject entities/DTD, including embedded NUL.
    text = raw.decode("utf-8-sig", errors="strict")
    if "\x00" in text or "<!DOCTYPE" in text.upper() or "<!ENTITY" in text.upper():
        raise ValueError("Unsupported XML declaration")
    root = ET.fromstring(text)
    if root.tag not in ("testsuite", "testsuites"):
        raise ValueError("Unsupported JUnit report root")
    rows = {}
    for test in root.iter("testcase"):
        failure = test.find("failure") is not None
        error = test.find("error") is not None
        skipped = test.find("skipped") is not None
        if sum((failure, error, skipped)) > 1:
            raise ValueError("Conflicting JUnit testcase states")
        add(rows, raw_id(test.get("classname"), test.get("name")),
            "FAIL" if failure or error else "SKIP" if skipped else "PASS")
    if not rows:
        raise ValueError("No JUnit testcases")
    return rows

def relative_report_name(value, root):
    if not isinstance(value, str):
        raise ValueError("Missing Jest test file")
    path = Path(value)
    if not path.is_absolute():
        path = root / path
    relative = path.resolve().relative_to(root.resolve())
    if not relative.parts:
        raise ValueError("Invalid Jest test file")
    return relative.as_posix()

def jest(path, root):
    data = json.loads(read_report(path))
    if not isinstance(data, dict) or not isinstance(data.get("testResults"), list):
        raise ValueError("Unsupported Jest JSON")
    rows = {}
    statuses = {"passed": "PASS", "failed": "FAIL", "pending": "SKIP",
                "skipped": "SKIP", "disabled": "SKIP", "todo": "SKIP"}
    for suite in data["testResults"]:
        name = relative_report_name(suite.get("name"), root)
        assertions = suite.get("assertionResults")
        if not isinstance(assertions, list) or not assertions:
            raise ValueError("Jest suite produced no assertions")
        for test in assertions:
            state = statuses.get(test.get("status"))
            if state is None:
                raise ValueError("Unknown Jest assertion status")
            add(rows, raw_id(name, test.get("fullName")), state)
    if not rows:
        raise ValueError("No Jest assertions")
    return rows

def merge(reports, kind, root):
    rows = {}
    total = 0
    for report in reports:
        total += report.stat().st_size
        if total > MAX_BYTES:
            raise ValueError("Aggregate report budget exceeded")
        for name, status in (junit(report) if kind == "junit" else jest(report, root)).items():
            add(rows, name, status)
    return rows

def normalize(rows, mapping, exit_code):
    # Mapping is an image-local reviewed bijection, not derived from a
    # patch or a fuzzy suffix. Missing raw tests stay absent (N2P).
    if (not isinstance(mapping, dict) or not mapping or len(mapping) > MAX_TESTS
            or not all(isinstance(k, str) and isinstance(v, str) and v and len(v) <= 4096
                       for k, v in mapping.items())
            or len(set(mapping.values())) != len(mapping)):
        raise ValueError("Invalid explicit upstream-ID mapping")
    failed = "FAIL" in rows.values()
    if exit_code not in (0, 1) or (exit_code == 0) == failed:
        raise ValueError("Command exit status inconsistent with test reports")
    return {mapping[name]: status for name, status in rows.items() if name in mapping}
