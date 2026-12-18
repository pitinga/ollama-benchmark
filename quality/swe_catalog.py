"""Pinned upstream SWE data preparation. Reads data, never runs upstream code."""
import argparse
import ast
from collections import Counter
import csv
import hashlib
import json
from pathlib import Path
import re

POLY_DATASET="AmazonScience/SWE-PolyBench_Verified"
POLY_REVISION="b3fca77b637379f0c01ad86d18753a7ac1998b53"
POLY_SHA256="0c8138e73c34fa29a5276b675b146b72d78ce001fcc4560d76302c908b4808a5"
MULTI_DATASET="ByteDance-Seed/Multi-SWE-bench"
MULTI_REVISION="248f40688640af57eed4c739f2830b5ebe8877e6"
LANGUAGES=("java","javascript","typescript","python")
SUITES=tuple("swe-polybench-"+lang for lang in LANGUAGES)+tuple("multi-swe-bench-"+lang for lang in LANGUAGES[:3])
MULTI_REPOS={
    "java":("alibaba/fastjson2","elastic/logstash","mockito/mockito"),
    "javascript":("anuraghazra/github-readme-stats","axios/axios","expressjs/express","iamkun/dayjs","kong/insomnia","sveltejs/svelte"),
    "typescript":("darkreader/darkreader","mui/material-ui","vuejs/core"),
}
MAX_FILE=128*1024*1024
MAX_TOTAL=512*1024*1024
MAX_PATCH=256*1024
MAX_PROMPT=24*1024
MAX_TEST_NAMES=25000

def digest(value):
    return hashlib.sha256(json.dumps(value,sort_keys=True,ensure_ascii=True,separators=(",",":"),allow_nan=False).encode()).hexdigest()

def test_names(value):
    if isinstance(value,str):
        if len(value.encode("utf-8"))>1024*1024:
            raise ValueError("oversized test-name set")
        try:
            value=json.loads(value)
        except json.JSONDecodeError:
            # Verified PolyBench CSV stores Python-style string lists.
            # Parse only a flat list of string constants, never execute code.
            try:
                node=ast.parse(value,mode="eval").body
            except (SyntaxError,ValueError,RecursionError) as exc:
                raise ValueError("invalid test-name list") from exc
            if not isinstance(node,ast.List) or len(node.elts)>MAX_TEST_NAMES or not all(
                    isinstance(item,ast.Constant) and isinstance(item.value,str) for item in node.elts):
                raise ValueError("unsupported test-name list literal")
            value=[item.value for item in node.elts]
    if isinstance(value,dict):
        value=list(value)
    if not isinstance(value,list) or len(value)>MAX_TEST_NAMES or not all(isinstance(n,str) and n and len(n)<=2000 for n in value):
        raise ValueError("unsupported test-name set")
    return sorted(set(value))

def number(value):
    match=re.fullmatch(r"([1-9][0-9]*)(?:\.0+)?",str(value))
    if not match:
        raise ValueError("invalid PR number")
    return int(match[1])

def normalize(row, dataset, revision, file_sha256, path, language=None):
    if dataset==POLY_DATASET:
        lang=row["language"].lower()
        if lang not in LANGUAGES:
            raise ValueError("unsupported language")
        repo=row["repo"].lower()
        pr=number(row["pull_number"])
        base=row["base_commit"]
        issue=row["problem_statement"]
        gold=row["patch"]
        expected={n:"PASS" for n in test_names(row["P2P"])}
        for n in test_names(row["F2P"]):
            if n in expected:
                raise ValueError("overlapping baseline sets")
            expected[n]="FAIL"
        source_kind="issue"
        suite="swe-polybench-"+lang
    elif dataset==MULTI_DATASET:
        lang=language
        repo=(row["org"]+"/"+row["repo"]).lower()
        if lang not in MULTI_REPOS or repo not in MULTI_REPOS[lang]:
            raise ValueError("repository/language mismatch")
        pr=number(row["number"])
        base=row["base"]["sha"]
        issues=row.get("resolved_issues") or []
        issue="\n\n".join(i["title"]+"\n"+(i.get("body") or "") for i in issues if isinstance(i,dict) and isinstance(i.get("title"),str))
        source_kind="resolved-issues"
        if not issue.strip():
            issue=row["title"]+"\n"+(row.get("body") or "")
            source_kind="pr-description-fallback"
        gold=row["fix_patch"]
        expected={}
        for field,status in (("p2p_tests","PASS"),("f2p_tests","FAIL"),("s2p_tests","SKIP"),("n2p_tests","MISSING")):
            for n in test_names(row.get(field) or {}):
                if n in expected:
                    raise ValueError("overlapping baseline sets")
                expected[n]=status
        suite="multi-swe-bench-"+lang
    else:
        raise ValueError("unsupported dataset")
    if not re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+",repo) or not re.fullmatch(r"[a-f0-9]{40}",base):
        raise ValueError("invalid repository or base")
    if not isinstance(issue,str) or not issue.strip() or len(issue.encode())>MAX_PROMPT:
        raise ValueError("empty or oversized description")
    if not expected or all(status=="PASS" for status in expected.values()) or len(expected)>MAX_TEST_NAMES:
        raise ValueError("no verified positive transition")
    test_patch=row["test_patch"]
    if not all(isinstance(v,str) and v.strip() and len(v.encode())<=MAX_PATCH for v in (gold,test_patch)):
        raise ValueError("empty or oversized patch")
    instance=str(row["instance_id"])
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,200}",instance):
        raise ValueError("invalid instance ID")
    return {"suite":suite,"id":instance,"language":lang,"repo":repo,"pull_number":pr,"base_commit":base,
            "prompt":issue,"reference":gold,"test_patch":test_patch,"baseline":expected,
            "source":{"dataset":dataset,"revision":revision,"asset_path":path,"asset_sha256":file_sha256,
                      "description_kind":source_kind,"protocol":"model-only-reviewed-context-patch-v1"}}

def build_catalog(assets, skipped_assets=()):
    """Assets: ordered (dataset, revision, path, raw bytes, language)."""
    rows=[]
    excluded=Counter()
    seen=set()
    for dataset,revision,path,raw,lang in assets:
        if len(raw)>MAX_FILE:
            raise ValueError("dataset file exceeds budget")
        sha=hashlib.sha256(raw).hexdigest()
        if dataset==POLY_DATASET:
            if revision!=POLY_REVISION or sha!=POLY_SHA256 or path!="test.csv":
                raise ValueError("SWE-PolyBench dataset digest mismatch")
            import io
            csv.field_size_limit(MAX_FILE)
            source=csv.DictReader(io.StringIO(raw.decode("utf-8-sig")))
        else:
            if dataset!=MULTI_DATASET or revision!=MULTI_REVISION:
                raise ValueError("unexpected dataset revision")
            source=(json.loads(line) for line in raw.decode("utf-8").splitlines() if line.strip())
        for row in source:
            try:
                task=normalize(row,dataset,revision,sha,path,lang)
            except (KeyError,TypeError,ValueError) as exc:
                excluded[dataset+":"+str(exc).split(":")[0][:100]]+=1
                continue
            key=(task["repo"],task["pull_number"])
            if key in seen:
                excluded["overlap:repository-pr"]+=1
                continue
            seen.add(key)
            rows.append(task)
    rows.sort(key=lambda t:(SUITES.index(t["suite"]),digest([t["suite"],t["id"]])))
    counts={suite:sum(t["suite"]==suite for t in rows) for suite in SUITES}
    value={"schema":1,"status":"CANDIDATES_ONLY_NOT_EVALUATOR_READY","counts":counts,"excluded":dict(excluded),"excluded_assets":list(skipped_assets),"tasks":rows}
    value["sha256"]=digest(value)
    return value

def fetch_assets():
    # Explicit preparation step only. No arbitrary dataset loader or remote code.
    from huggingface_hub import HfApi,hf_hub_download
    api=HfApi()
    total=0
    files=[]
    skipped=[]
    for dataset,revision in ((POLY_DATASET,POLY_REVISION),(MULTI_DATASET,MULTI_REVISION)):
        info=api.dataset_info(dataset,revision=revision,token=False)
        if info.sha!=revision:
            raise ValueError("Hugging Face did not resolve the pinned revision")
        tree=list(api.list_repo_tree(dataset,repo_type="dataset",revision=revision,recursive=True,token=False))
        selected=[]
        if dataset==POLY_DATASET:
            selected=[(x,None) for x in tree if x.path=="test.csv"]
            if len(selected)!=1:
                raise ValueError("pinned PolyBench CSV missing")
        else:
            for lang,repos in MULTI_REPOS.items():
                for repo in repos:
                    target=repo.replace("/","__")+"_dataset.jsonl"
                    hits=[x for x in tree if x.path.rsplit("/",1)[-1].lower()==target.lower()]
                    if len(hits)!=1:
                        raise ValueError("Missing or ambiguous Multi-SWE asset: "+repo)
                    selected.append((hits[0],lang))
        # Smallest first, with one opportunity per language per round.
        # Do not silently replace the pinned source or exceed the budget.
        if dataset==MULTI_DATASET:
            groups={lang:sorted((x for x in selected if x[1]==lang),
                                key=lambda x:(getattr(x[0],"size",None) or MAX_TOTAL+1,x[0].path))
                    for lang in LANGUAGES[:3]}
            selected=[groups[lang][i] for i in range(max(map(len,groups.values())))
                      for lang in LANGUAGES[:3] if i<len(groups[lang])]
        for entry,lang in selected:
            size=getattr(entry,"size",None)
            if type(size) is not int or size<=0:
                raise ValueError("invalid dataset asset size: "+entry.path)
            if size>MAX_FILE or total+size>MAX_TOTAL:
                if dataset==POLY_DATASET:
                    raise ValueError("required dataset asset exceeds preparation budget: "+entry.path)
                skipped.append({"dataset":dataset,"revision":revision,"path":entry.path,
                                "language":lang,"bytes":size,"reason":"PREPARATION_BUDGET"})
                continue
            total+=size
            file=Path(hf_hub_download(dataset,entry.path,repo_type="dataset",revision=revision,token=False))
            raw=file.read_bytes()
            if len(raw)!=size:
                raise ValueError("dataset size mismatch")
            lfs=getattr(entry,"lfs",None)
            if lfs:
                if hashlib.sha256(raw).hexdigest()!=lfs.sha256:
                    raise ValueError("dataset LFS digest mismatch")
            elif hashlib.sha1(("blob "+str(len(raw))+"\0").encode()+raw).hexdigest()!=entry.blob_id:
                raise ValueError("dataset Git blob digest mismatch")
            files.append((dataset,revision,entry.path,raw,lang))
    return files,skipped

def main():
    from prepare import write_json
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--output",type=Path,default=Path("quality-data/swe-catalog.json"))
    args=p.parse_args()
    files,skipped=fetch_assets()
    value=build_catalog(files,skipped)
    # Report aggregate exclusion diagnostics even when admission fails.
    # No issue text, patches, test names or source content in CI logs.
    print(json.dumps({"counts":value["counts"],"excluded":value["excluded"],"excluded_assets":value["excluded_assets"],"sha256":value["sha256"]},sort_keys=True))
    if any(n<15 for n in value["counts"].values()):
        raise ValueError("A pinned cohort has fewer than 15 normalized candidates: "+str(value["counts"]))
    write_json(args.output,value)

if __name__=="__main__":
    main()
