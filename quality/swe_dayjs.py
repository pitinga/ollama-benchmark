"""Reviewed Multi-SWE-Bench Day.js preparation; no patch-derived context."""
import hashlib
from pathlib import Path
import re

import swe_catalog
import swe_recipe_runner
import swe_results

# Original issues and exact base source reviewed separately. The pinned
# upstream parser records test-file IDs and file:leaf-title IDs.
PARSER_REVISION="24f493f8a103e72312ded4f6b9c89f081d69cb09"
SHARED={
    "suite":"multi-swe-bench-javascript",
    "repo":"iamkun/dayjs",
    "layout":"dayjs",
    # Actual pinned preflight: configured WorkingDir is /home; checkout /home/dayjs.
    "workdir":"/home",
}
REVIEWS={
    "iamkun__dayjs_1008":{
        **SHARED,"id":"iamkun__dayjs_1008",
        "base_commit":"5a465cc90c0ace55268b2640512d0a4c6544ac7f",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:9473c5a88e933ff3d6d25b521f8952604a09f8dc419e79a8a6dab15983b01732",
        "issue":"https://github.com/iamkun/dayjs/issues/1007",
        "context_paths":["src/plugin/duration/index.js"],
    },
    "iamkun__dayjs_1019":{
        **SHARED,"id":"iamkun__dayjs_1019",
        "base_commit":"e1890c969122c677350af2f457b7066d1fcf787a",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:a32944dcb2cd96da15f207072461251d49ffa1fe8dd988ce1ec19094ba9910e0",
        "issue":"https://github.com/iamkun/dayjs/issues/1017",
        "context_paths":["src/plugin/localeData/index.js"],
    },
    "iamkun__dayjs_1567":{
        **SHARED,"id":"iamkun__dayjs_1567",
        "base_commit":"b5e40e6f16abeaea6a0facfa466d20aefaa8a444",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:2fb00eb523f4dff8e3fde9a642c623fecf97c6210406b0155b040273ebd55ab0",
        "issue":"https://github.com/iamkun/dayjs/issues/1533",
        "context_paths":["src/plugin/customParseFormat/index.js","src/plugin/advancedFormat/index.js"],
    },
    "iamkun__dayjs_882":{
        **SHARED,"id":"iamkun__dayjs_882",
        "base_commit":"bcea06730da2d19ddbad844de3557ee077af821c",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:6902798ce8a7f7cd8e276941653929a40fc05596fc2c7173b3c1779b7b9722fb",
        "issue":"https://github.com/iamkun/dayjs/issues/881",
        # Issue 881 concerns formatted parsing. At this pinned base utc()
        # constructs the same parse configuration and wraps proto.parse.
        # Include the independently relevant shared parsing entry point.
        "context_paths":["src/plugin/customParseFormat/index.js","src/index.js","types/index.d.ts","src/plugin/utc/index.js"],
    },
    "iamkun__dayjs_1470":{
        **SHARED,"id":"iamkun__dayjs_1470",
        "base_commit":"0fdac93ff2531542301b76952be9b084b2e2dfa0",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:16e86c9b5d263171fabd4a706cf9e039c08a7e4ace966753649bfd42cf4bfd54",
        "issue":"https://github.com/iamkun/dayjs/issues/1465",
        # The issue points to the format method's invalid-date constant.
        "context_paths":["src/index.js","src/constant.js","src/locale/en.js"],
    },
    "iamkun__dayjs_589":{
        **SHARED,"id":"iamkun__dayjs_589",
        "base_commit":"de14682fa5e5815d73ae3d377b499321648c20ba",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:187011e0a68167f1448aa120402e7f333debb00a5dd99ac130e5c931cf6dccde",
        "issue":"https://github.com/iamkun/dayjs/issues/587",
        "context_paths":["src/plugin/quarterOfYear/index.js"],
        # Exact base package.json has no America/Whitehorse phase.
        "timezone_profile":"legacy-three",
    },
    "iamkun__dayjs_957":{
        **SHARED,"id":"iamkun__dayjs_957",
        "base_commit":"14ab808a7b7e226f2eb2cbe894916a18ed5d967d",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:1b7b7871d1104ae07691855753655017bfde25d566bf9b3a21b5fb109d06584f",
        "issue":"https://github.com/iamkun/dayjs/issues/953",
        "context_paths":["src/plugin/utc/index.js","src/index.js"],
    },
    "iamkun__dayjs_872":{
        **SHARED,"id":"iamkun__dayjs_872",
        "base_commit":"62b092d9f9a3db5506ef01f798bdf211f163f53f",
        "pinned_reference":"docker.io/mswebench/iamkun_m_dayjs@sha256:f33de6e307eda8ce3b062ceee7fd3a88db7e9abe25ff6841660bff61acb4c820",
        "issue":"https://github.com/iamkun/dayjs/issues/809",
        "context_paths":["src/plugin/utc/index.js","src/index.js"],
    },
}

def test_ids(baseline):
    mapping={}
    for ident in sorted(baseline):
        path,separator,title=ident.partition(":")
        if (not re.fullmatch(r"test/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\.js",path)
                or any(p in (".","..",".git") for p in path.split("/"))
                or (separator and (not title or any(ord(c)<32 for c in title)))):
            raise ValueError("Unrecognized exact upstream Day.js test ID")
        raw=swe_results.raw_id(path,title) if separator else swe_results.raw_id(path)
        if raw in mapping:
            raise ValueError("Ambiguous upstream Day.js test ID")
        mapping[raw]=ident
    return mapping

def recipe(row,review=None):
    profile=(review or {}).get("timezone_profile","standard-four")
    reports=swe_recipe_runner.dayjs_reports(profile)
    value={"schema":1,"layout":"dayjs","argv":list(swe_recipe_runner.DAYJS_ARGV),
           "report_format":"jest-leaf","report_globs":list(reports),
           "test_ids":test_ids(row["baseline"])}
    if profile!="standard-four":
        value["timezone_profile"]=profile
    return value

def dockerfile(pin):
    if pin not in {r["pinned_reference"] for r in REVIEWS.values()}:
        raise ValueError("Unreviewed Day.js image")
    # Only the installed dependency tree is copied from the original
    # checkout. Remove the known source history and solution assets.
    # This is not an attestation against arbitrary extra upstream files.
    return (
        f"FROM {pin} AS upstream\n"
        "FROM upstream\n"
        "USER 0:0\n"
        'SHELL ["/bin/sh", "-c"]\n'
        "WORKDIR /\n"
        "COPY base-git /opt/quality-repo/.git\n"
        "COPY --from=upstream /home/dayjs/node_modules /opt/quality-node-modules\n"
        "COPY swe_results.py swe_recipe_runner.py recipe.json /opt/quality/\n"
        "COPY swe-recipe-tests.sh /opt/quality/run-tests.sh\n"
        "RUN rm -rf /home/dayjs /home/fix.patch /home/test.patch /home/prepare.sh "
        "/home/run.sh /home/test-run.sh /home/fix-run.sh /home/check_git_changes.sh "
        "/testbed && chmod -R a+rX /opt/quality-repo /opt/quality-node-modules /opt/quality "
        "&& chmod 755 /opt/quality/run-tests.sh\n"
        "USER 65534:65534\n"
    )

def fetch_catalog():
    """Fetch only Day.js's asset from the pinned Multi-SWE revision."""
    from huggingface_hub import HfApi,hf_hub_download
    dataset,revision=swe_catalog.MULTI_DATASET,swe_catalog.MULTI_REVISION
    api=HfApi()
    if api.dataset_info(dataset,revision=revision,token=False).sha!=revision:
        raise ValueError("Multi-SWE revision mismatch")
    entries=[e for e in api.list_repo_tree(dataset,repo_type="dataset",revision=revision,
                                           recursive=True,token=False)
             if e.path.rsplit("/",1)[-1].lower()=="iamkun__dayjs_dataset.jsonl"]
    if len(entries)!=1:
        raise ValueError("Missing or ambiguous pinned Day.js dataset asset")
    entry=entries[0]
    if type(entry.size) is not int or not 0<entry.size<=swe_catalog.MAX_FILE:
        raise ValueError("Day.js dataset asset exceeds budget")
    file=Path(hf_hub_download(dataset,entry.path,repo_type="dataset",revision=revision,token=False))
    if file.stat().st_size!=entry.size:
        raise ValueError("Pinned Day.js asset size mismatch")
    raw=file.read_bytes()
    lfs=getattr(entry,"lfs",None)
    if lfs:
        if hashlib.sha256(raw).hexdigest()!=lfs.sha256:
            raise ValueError("Pinned Day.js LFS digest mismatch")
    elif hashlib.sha1(("blob "+str(len(raw))+"\0").encode()+raw).hexdigest()!=entry.blob_id:
        raise ValueError("Pinned Day.js Git blob digest mismatch")
    return swe_catalog.build_catalog([(dataset,revision,entry.path,raw,"javascript")])
