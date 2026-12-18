"""Explicit recovery of interrupted functional Docker ownership.

Default is inspection only. Clearing requires both benchmark locks, the exact
journal SHA-256, same Docker engine, zero session containers, and explicit
operator confirmation. Never stops containers, servers, or unrelated clients.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

import run
import verify_swe

CAMPAIGN = re.compile(r"(?:[a-f0-9]{64}|swe-preparation|functional-standalone)\Z")
TOKEN = re.compile(r"[a-f0-9]{32}\Z")
ENGINE = re.compile(r"[A-Za-z0-9:_-]{6,128}\|linux\Z")
CONTAINER = re.compile(r"[a-f0-9]{64}\Z")
CHECKSUM = re.compile(r"[a-f0-9]{64}\Z")

def require_plain(path):
    # Junctions and all reparse points on Windows, not just symlinks.
    for item in (path,*path.parents):
        if item.is_symlink():
            raise ValueError("Unsafe linked recovery path")
        if item.exists() and getattr(item.lstat(),"st_file_attributes",0)&0x400:
            raise ValueError("Unsafe recovery reparse point")

def inspect_journal(root,campaign):
    if not CAMPAIGN.fullmatch(campaign):
        raise ValueError("Invalid recovery campaign")
    path=root/"ollama-benchmark-adaptive"/campaign/"functional-ownership.json"
    require_plain(path)
    if not path.is_file() or path.stat().st_size>65536:
        raise ValueError("Missing or oversized functional journal")
    raw=path.read_bytes()
    record=json.loads(raw.decode("utf-8-sig"))
    if (not isinstance(record,dict) or record.get("Schema")!=1
            or record.get("Campaign")!=campaign
            or record.get("State")!="OWNED_INTENT"
            or not TOKEN.fullmatch(record.get("Token",""))
            or not ENGINE.fullmatch(record.get("Engine",""))):
        raise ValueError("Invalid or non-pending functional journal")
    return path,raw,record,hashlib.sha256(raw).hexdigest()

def inspect_engine(record,query=None):
    query=query or run.docker
    engine=query("info","--format","{{.ID}}|{{.OSType}}")
    if engine!=record["Engine"]:
        raise run.InfrastructureError("Docker engine identity differs from pending intent")
    ids=query("ps","-aq","--no-trunc","--filter",
              "label=ollama-benchmark.functional-session="+record["Token"]).splitlines()
    if len(ids)>128 or len(set(ids))!=len(ids) or not all(CONTAINER.fullmatch(x) for x in ids):
        raise run.InfrastructureError("Unverified Docker container list")
    return ids

def recover(root,campaign,expected=None,query=None):
    """Caller holds both benchmark locks; no automatic container removal."""
    path,raw,record,digest=inspect_journal(root,campaign)
    ids=inspect_engine(record,query)
    report={"Campaign":campaign,"JournalSha256":digest,"Engine":record["Engine"],
            "Token":record["Token"],"Containers":ids,"State":"INSPECTION_ONLY"}
    if expected is None:
        return report
    if not CHECKSUM.fullmatch(expected) or expected!=digest:
        raise ValueError("Journal changed or explicit SHA-256 does not match")
    if ids:
        raise run.InfrastructureError("Session containers remain; review and remove them explicitly")
    # Preserve original evidence, exact bytes, never overwrite a different record.
    archive=path.with_name("functional-ownership-recovered-"+digest+".json")
    require_plain(archive)
    if archive.exists():
        if not archive.is_file() or archive.read_bytes()!=raw:
            raise ValueError("Recovery archive identity differs")
    else:
        with archive.open("xb") as stream:
            stream.write(raw)
            stream.flush()
            import os
            os.fsync(stream.fileno())
    # Recheck both journal and daemon before replacing active record.
    if path.read_bytes()!=raw or inspect_engine(record,query):
        raise run.InfrastructureError("Recovery evidence changed; leave intent unresolved")
    cleared=dict(record,State="CLEARED",RecoverySha256=digest,
                 RecoveryArchive=archive.name,RecoveryMode="EXPLICIT_OPERATOR_REVIEW")
    verify_swe.durable_ownership_write(path,cleared)
    report["State"]="CLEARED"
    return report

def main():
    from contextlib import ExitStack
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--campaign",required=True)
    p.add_argument("--clear-sha256",
                   help="Exact SHA-256 from an inspection; only clears zero-container intent")
    p.add_argument("--confirm-stopped",action="store_true",
                   help="Confirm original parent and child are stopped and reviewed")
    args=p.parse_args()
    if bool(args.clear_sha256)!=args.confirm_stopped:
        p.error("Clearing requires both explicit SHA-256 and --confirm-stopped")
    root=Path(__file__).resolve().parent.parent
    with ExitStack() as stack:
        for name in ("ollama-benchmark-overnight","ollama-benchmark-adaptive"):
            lock=root/name/"benchmark.lock"
            require_plain(lock)
            stack.enter_context(run.exclusive_lock(lock))
        report=recover(root,args.campaign,args.clear_sha256)
    print(json.dumps(report,indent=2))

if __name__=="__main__":
    main()
