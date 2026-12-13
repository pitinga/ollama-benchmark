"""Bounded normalization of actual repository test reports. No guessed upstream IDs."""
import json
from pathlib import Path, PurePosixPath
import re
import xml.etree.ElementTree as ET

MAX_BYTES = 16 * 1024 * 1024
MAX_TESTS = 25000
# Exact historic arraySupport fixture uses arrays as Jasmine spec titles.
DAYJS_ARRAY_TITLES={(2010,1,14,15,25,50,125),(2010,),(2010,6),(2010,6,10)}

class ReportContractError(ValueError):
    """Fixed failure code; no raw report content or test names."""
    def __init__(self,message,code):
        super().__init__(message)
        self.code=code

def read_report(path):
    path = Path(path)
    if not path.is_file() or path.stat().st_size > MAX_BYTES:
        raise ValueError("Missing or oversized report")
    with path.open("rb") as stream:
        raw = stream.read(MAX_BYTES + 1)
    if not raw or len(raw) > MAX_BYTES:
        raise ValueError("Empty or oversized report")
    return raw

def no_duplicates(pairs):
    value={}
    for key,item in pairs:
        if key in value:
            raise ReportContractError("Duplicate JSON key in test evidence",38)
        value[key]=item
    return value

def raw_id(*parts):
    if not all(isinstance(p, str) and p and len(p) <= 4096 for p in parts):
        raise ValueError("Invalid test identifier")
    return json.dumps(parts, ensure_ascii=True, separators=(",", ":"))

def add(rows, name, status):
    if name in rows or len(rows) >= MAX_TESTS:
        raise ValueError("Duplicate test ID or report exceeds test budget")
    rows[name] = status

def xml_root(path):
    raw=read_report(path)
    # Restrict to UTF-8 XML; no DTD or external entities.
    text=raw.decode("utf-8-sig",errors="strict")
    if "\x00" in text or "<!DOCTYPE" in text.upper() or "<!ENTITY" in text.upper():
        raise ValueError("Unsupported XML declaration")
    root=ET.fromstring(text)
    if root.tag not in ("testsuite","testsuites"):
        raise ValueError("Unsupported JUnit report root")
    return root

def junit(path):
    root=xml_root(path)
    rows={}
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

def pytest_identity(file,classname,name):
    """Exact file:class:test convention; do not infer a missing file."""
    if (not isinstance(file,str) or not re.fullmatch(r"[A-Za-z0-9_./]+\.py",file)
            or PurePosixPath(file).is_absolute()
            or any(p in ("",".","..",".git") for p in file.split("/"))
            or not isinstance(classname,str)
            or not isinstance(name,str)
            or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*(?:\[[A-Za-z0-9_-]+\])?",name)):
        raise ValueError("Unsupported exact pytest identity")
    module=file[:-3].replace("/",".")
    if classname==module:
        cls="None"
    elif classname.startswith(module+".") and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*",classname[len(module)+1:]):
        cls=classname[len(module)+1:]
    else:
        raise ValueError("Pytest class does not match exact file identity")
    return raw_id(file,cls,name)

def pytest_junit(path):
    """Pytest xunit1 includes explicit file identity; setup errors fail closed."""
    root=xml_root(path)
    rows={}
    seen=set()
    for test in root.iter("testcase"):
        ident=pytest_identity(test.get("file"),test.get("classname"),test.get("name"))
        if ident in seen or len(seen)>=MAX_TESTS:
            raise ValueError("Duplicate pytest result")
        seen.add(ident)
        failure=test.find("failure") is not None
        error=test.find("error") is not None
        skipped=test.find("skipped") is not None
        if error or (failure and skipped):
            raise ValueError("Pytest collection/setup/teardown error or contradictory result")
        # The verified PolyBench parser counts passed and failed tests only.
        if not skipped:
            add(rows,ident,"FAIL" if failure else "PASS")
    if not rows:
        raise ValueError("No scored pytest results")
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

def jest(path, root, leaf=False):
    try:
        data=json.loads(read_report(path),object_pairs_hook=no_duplicates)
    except (json.JSONDecodeError,UnicodeError) as exc:
        raise ReportContractError("Invalid Jest JSON encoding or syntax",50) from exc
    if not isinstance(data,dict) or not isinstance(data.get("testResults"),list):
        raise ReportContractError("Unsupported Jest JSON envelope",39)
    rows = {}
    statuses = {"passed": "PASS", "failed": "FAIL", "pending": "SKIP",
                "skipped": "SKIP", "disabled": "SKIP", "todo": "SKIP"}
    seen_suites=set()
    assertion_count=0
    for suite in data["testResults"]:
        if not isinstance(suite,dict):
            raise ReportContractError("Invalid Jest suite object",39)
        try:
            name=relative_report_name(suite.get("name"),root)
        except (ValueError,OSError) as exc:
            raise ReportContractError("Jest report path outside checkout",40) from exc
        if name in seen_suites or len(seen_suites)>=MAX_TESTS:
            raise ReportContractError("Duplicate Jest suite",41)
        seen_suites.add(name)
        assertions=suite.get("assertionResults")
        if not isinstance(assertions, list):
            raise ReportContractError("Invalid Jest assertions",39)
        if leaf:
            # Multi-SWE-Bench Day.js parser records both suite status and
            # the verbose reporter's leaf title; it ignores skipped tests.
            if not isinstance(suite.get("status"),str):
                raise ReportContractError("Invalid Jest suite status",42)
            suite_state=statuses.get(suite["status"])
            if suite_state not in ("PASS","FAIL","SKIP"):
                raise ReportContractError("Invalid Jest suite status",42)
            if suite_state=="SKIP":
                # The upstream verbose parser ignores skipped suites.
                # A skipped suite cannot contain a scored assertion.
                assertion_count+=len(assertions)
                if assertion_count>MAX_TESTS or any(
                        not isinstance(test,dict)
                        or not isinstance(test.get("status"),str)
                        or statuses.get(test["status"])!="SKIP" for test in assertions):
                    raise ReportContractError("Skipped Jest suite contains scored assertions",42)
                continue
            if not assertions:
                # A load/transform/setup failure is not a scored test.
                raise ReportContractError("Jest suite did not execute assertions",43)
            add(rows,raw_id(name),suite_state)
        elif not assertions:
            raise ValueError("Jest suite produced no assertions")
        scored=0
        failed=0
        for test in assertions:
            assertion_count+=1
            if assertion_count>MAX_TESTS or not isinstance(test,dict):
                raise ReportContractError("Invalid Jest assertion object or count",39)
            if not isinstance(test.get("status"),str):
                raise ReportContractError("Invalid Jest assertion status",42)
            state=statuses.get(test.get("status"))
            if state is None:
                raise ReportContractError("Unknown Jest assertion status",42)
            if leaf and state=="SKIP":
                continue
            if leaf:
                scored+=1
                failed+=state=="FAIL"
                if state=="FAIL" and suite_state!="FAIL":
                    raise ReportContractError("Jest assertion contradicts suite status",42)
            field="title" if leaf else "fullName"
            # Distinguish malformed JSON shape without logging any raw
            # assertion name or accepting a fabricated identity.
            if field not in test:
                raise ReportContractError("Missing Jest assertion identity field",52)
            title=test[field]
            # Jest 22 preserves Jasmine description arrays in its JSON,
            # while the verbose reporter concatenates them as JS strings.
            # Only the four independently reviewed numeric fixture titles
            # in this suite are supported; no generic object coercion.
            if (leaf and name=="test/plugin/arraySupport.test.js"
                    and isinstance(title,list) and 1<=len(title)<=7
                    and all(type(item) is int for item in title)
                    and tuple(title) in DAYJS_ARRAY_TITLES):
                title=",".join(str(item) for item in title)
            if title is not None and not isinstance(title,str):
                code=53 if type(title) in (int,float,bool) else 54
                raise ReportContractError("Non-string Jest assertion identity",code)
            # Upstream's verbose regex cannot identify an empty leaf title.
            # Count it for suite/exit consistency, but never manufacture an ID.
            if leaf and isinstance(title,str):
                # The original verbose parser works line-by-line. Extremely
                # long parameterized titles cannot match any pinned ID
                # (catalog limit 2000 chars); they remain represented by the
                # suite outcome and actual exit status, not invented leaf IDs.
                # Do not reject the entire suite over an unscorable extra.
                if not title.strip() or len(title)>4096:
                    continue
            try:
                ident=raw_id(name,title)
            except ValueError as exc:
                raise ReportContractError("Invalid Jest assertion identity",51) from exc
            if leaf and ident in rows:
                # The upstream Day.js verbose parser stores sets of
                # file:leaf-title IDs; nested describes may repeat a title.
                # Only collapse identical outcomes. Ambiguity never passes.
                if rows[ident]!=state:
                    raise ReportContractError("Conflicting repeated Jest leaf outcomes",44)
                continue
            add(rows,ident,state)
        if leaf and (not scored or (suite_state=="FAIL")!=(failed>0)):
            raise ReportContractError("Jest suite status lacks matching scored assertions",43)
    if not rows:
        raise ReportContractError("No scored Jest assertions",43)
    return rows

def merge(reports, kind, root, allow_identical_repeats=False):
    rows = {}
    total = 0
    for report in reports:
        total += report.stat().st_size
        if total > MAX_BYTES:
            raise ReportContractError("Aggregate report budget exceeded",45)
        if kind not in ("junit","pytest-junit","jest","jest-leaf"):
            raise ValueError("Unknown test report format")
        if kind=="junit":
            parsed=junit(report)
        elif kind=="pytest-junit":
            parsed=pytest_junit(report)
        else:
            parsed=jest(report,root,leaf=kind=="jest-leaf")
        for name,status in parsed.items():
            if allow_identical_repeats and name in rows:
                if rows[name]!=status:
                    raise ReportContractError("Conflicting test states across reviewed phases",44)
                continue
            add(rows,name,status)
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
