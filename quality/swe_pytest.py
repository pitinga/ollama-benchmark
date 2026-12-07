"""Reviewed PolyBench Python preparation and exact pytest XML identity mapping."""
import re

import swe_results

REVIEW={
    "suite":"swe-polybench-python",
    "repo":"yt-dlp/yt-dlp",
    "id":"yt-dlp__yt-dlp-4841",
    "base_commit":"07a1250e0e90515ff8142161536f9dafa6eaba1b",
    "pinned_reference":"ghcr.io/timesler/swe-polybench.eval.x86_64.yt-dlp__yt-dlp-4841@sha256:607882829dbc136fc4930a2382dc97343ca2ad6a5fb397b87d4d870fafb3a9e5",
    "issue":"https://github.com/yt-dlp/yt-dlp/issues/4187",
    # The issue reports a signed media URL failing with HTTP 403.
    # The exact base contains URL helpers that truncate an ampersand path.
    "context_paths":["yt_dlp/utils.py"],
    "context_ranges":{"yt_dlp/utils.py":[2476,2497]},
    "layout":"pytest",
    "workdir":"/testbed",
}
REVIEWS={REVIEW["id"]:REVIEW}
REPORT=".quality-pytest.xml"

def recipe(row):
    mapping={}
    files=set()
    for ident in sorted(row["baseline"]):
        parts=ident.split(":")
        if len(parts)!=3:
            raise ValueError("Unrecognized exact PolyBench pytest identifier")
        file,cls,name=parts
        if not file.startswith("test/"):
            raise ValueError("Unreviewed yt-dlp test location")
        classname=file[:-3].replace("/",".")+("."+cls if cls!="None" else "")
        raw=swe_results.pytest_identity(file,classname,name)
        if raw in mapping:
            raise ValueError("Ambiguous exact pytest identity")
        files.add(file)
        mapping[raw]=ident
    if not files or len(files)>64:
        raise ValueError("Pytest file selection exceeds reviewed budget")
    # Run every test in every expected file, not just known failing cases.
    # The exact base setup.cfg defines the download marker and excludes it
    # in the tox test command. Network remains disabled in the sandbox.
    argv=["python3","-m","pytest","-p","no:cacheprovider","-o","junit_family=xunit1",
          "--junitxml="+REPORT,"-m","not download","--",*sorted(files)]
    return {"schema":1,"argv":argv,"report_format":"pytest-junit",
            "report_globs":[REPORT],"test_ids":mapping}

def dockerfile(pin):
    if pin!=REVIEW["pinned_reference"]:
        raise ValueError("Unreviewed pytest image")
    return (
        f"FROM {pin} AS upstream\n"
        "FROM upstream\n"
        "USER 0:0\n"
        'SHELL ["/bin/sh","-c"]\n'
        "WORKDIR /\n"
        "COPY base-git /opt/quality-repo/.git\n"
        "COPY swe_results.py swe_recipe_runner.py recipe.json /opt/quality/\n"
        "COPY swe-recipe-tests.sh /opt/quality/run-tests.sh\n"
        "RUN rm -rf /testbed /home/fix.patch /home/test.patch "
        "&& chmod -R a+rX /opt/quality-repo /opt/quality "
        "&& chmod 755 /opt/quality/run-tests.sh\n"
        "USER 65534:65534\n"
    )
