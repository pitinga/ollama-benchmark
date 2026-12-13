"""Trusted stdio client for a parent-owned, private Ollama session.

No socket or HTTP fallback. The parent must own both campaign locks, enforce
the exact runner settings, check process/cache evidence and unload the runner.
This module does not itself attest to the parent's runtime implementation.
"""
import hashlib
import json
import re

MAX_MESSAGE = 8 * 1024 * 1024
ENDPOINTS = frozenset(("/api/version", "/api/tags", "/api/ps", "/api/show", "/api/generate"))


class BrokerError(RuntimeError):
    pass


def valid_digest(value):
    return isinstance(value, str) and re.fullmatch(r"[a-f0-9]{64}", value) is not None


def validate_replay(data, model, model_digest):
    """Validate exact local evidence reference, not a runtime attestation."""
    if data.get("schema") != 2 or data.get("protocol") != "3.8":
        raise BrokerError("Private replay requires schema 2 admission.")
    raw = data.get("replay_json")
    if not isinstance(raw, str) or len(raw.encode("utf-8")) > 64 * 1024:
        raise BrokerError("Invalid replay metadata.")
    sha = hashlib.sha256(raw.encode("utf-8")).hexdigest()
    if sha != data.get("replay_sha256"):
        raise BrokerError("Replay metadata digest mismatch.")
    replay = json.loads(raw)
    if (not isinstance(replay, dict) or replay.get("Schema") != 1
            or replay.get("Protocol") != "3.8"
            or model != "benchmark-model:latest"
            or not isinstance(model_digest, str)
            or replay.get("ManifestDigest") != model_digest.removeprefix("sha256:")
            or replay.get("Cache") not in ("q8_0", "q4_0")
            or any(not valid_digest(replay.get(k)) for k in
                   ("Queue", "ManifestDigest", "Campaign", "PerformanceSha256", "FixtureSha256"))):
        raise BrokerError("Invalid private replay identity.")
    if "QualitySourceSha256" in replay and not valid_digest(replay["QualitySourceSha256"]):
        raise BrokerError("Invalid quality source identity.")
    q = data.get("qualification")
    if not isinstance(q, dict) or replay.get("Probe") != q.get("QualitySettings"):
        raise BrokerError("Private replay settings do not match qualification.")
    return replay


class Broker:
    def __init__(self, reader, writer):
        self.reader = reader
        self.writer = writer
        self.sequence = 0
        self.failed = False

    def request(self, path, body=None, timeout=30):
        if self.failed:
            raise BrokerError("Private broker is no longer usable.")
        if (path not in ENDPOINTS or type(timeout) is not int or not 1 <= timeout <= 1800
                or body is not None and not isinstance(body, dict)):
            raise BrokerError("Invalid private broker request.")
        if path in ("/api/version", "/api/tags", "/api/ps") and body is not None:
            raise BrokerError("Unexpected read request body.")
        if path in ("/api/show", "/api/generate") and (not isinstance(body, dict)
                or body.get("model") != "benchmark-model:latest"):
            raise BrokerError("Private model identity required.")
        self.sequence += 1
        request = {"schema": 1, "id": self.sequence, "path": path, "body": body, "timeout": timeout}
        try:
            raw = json.dumps(request, ensure_ascii=True, separators=(",", ":"), allow_nan=False).encode("ascii") + b"\n"
            if len(raw) > MAX_MESSAGE:
                raise BrokerError("Private broker request exceeds limit.")
            self.writer.write(raw)
            self.writer.flush()
            line = self.reader.readline(MAX_MESSAGE + 1)
            if not line or len(line) > MAX_MESSAGE or not line.endswith(b"\n"):
                raise BrokerError("Missing or oversized private broker response.")
            response = json.loads(line)
            if (not isinstance(response, dict) or type(response.get("schema")) is not int
                    or response["schema"] != 1 or type(response.get("id")) is not int
                    or response["id"] != self.sequence or response.get("ok") is not True
                    or not isinstance(response.get("data"), dict) or response["data"].get("error")):
                raise BrokerError("Private broker rejected request or returned mismatched response.")
            return response["data"]
        except (OSError, ValueError, BrokerError) as exc:
            self.failed = True
            raise BrokerError("Private broker stopped; preserve checkpoints.") from exc
