"""Deterministic loopback Ollama API fixture; no models or network downloads."""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MODEL = "mock:3b"
state = {"loaded": False, "ctx": 8192, "gpu": 0, "calls": 0, "downloaded": False, "pull_attempts": 0, "ps_failures": 0, "stream_failures": 0, "external": False, "external_on_inference": False, "short_output": False, "tags_failures": 0, "delay_inference": 0, "bad_ps": False, "malformed_failures": 0, "missing_reason": False, "missing_pulls": 0, "pull_counts": {}, "runner_failures": 0, "runner_health_failure": False}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_json(self, data, status=200):
        payload = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if self.path == "/api/version":
            self.send_json({"version": "mock-1"})
        elif self.path == "/api/tags":
            if state["tags_failures"] > 0:
                state["tags_failures"] -= 1
                self.send_json({"error": "temporary outage"}, 503)
                return
            tags = [{"name": MODEL, "digest": "mock-digest", "size": 2 * 1024**3, "details": {"parameter_size": "3B"}}]
            if state["downloaded"]:
                tags.append({"name": "download:3b", "digest": "download-digest", "size": 1024**3, "details": {"parameter_size": "3B"}})
            self.send_json({"models": tags})
        elif self.path == "/api/ps":
            if state["bad_ps"]:
                self.send_json({"unexpected": []})
                return
            if state["ps_failures"] > 0:
                state["ps_failures"] -= 1
                self.send_json({"error": "temporary outage"}, 503)
                return
            models = [{"name": MODEL, "context_length": state["ctx"], "size": 3 * 1024**3, "size_vram": state["gpu"]}] if state["loaded"] else []
            if state["external"]:
                models.append({"name": "external:3b", "context_length": 8192, "size": 1024**3, "size_vram": 0})
            self.send_json({"models": models})
        elif self.path == "/calls":
            self.send_json({"calls": state["calls"], "pull_attempts": state["pull_attempts"], "missing_pulls": state["missing_pulls"], "pull_counts": state["pull_counts"]})
        else:
            self.send_json({"error": "unknown endpoint"}, 404)

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/control":
            for key, value in data.items():
                if key not in state:
                    self.send_json({"error": "unknown control"}, 400)
                    return
                state[key] = value
            self.send_json({"ok": True})
            return
        if self.path == "/api/pull":
            name = data.get("model", "")
            state["pull_counts"][name] = state["pull_counts"].get(name, 0) + 1
            if name.startswith("http-"):
                status = int(name.split("-")[1].split(":")[0])
                self.send_json({"error": "request rejected"}, status)
                return
            errors = {
                "missing-model:3b": "model not found",
                "missing-quoted:3b": "model 'missing-quoted:3b' not found",
                "missing-double:3b": 'model "missing-double:3b" does not exist',
                "missing-manifest:3b": "manifest unknown: missing-manifest:3b",
                "missing-file:3b": "pull model manifest: file does not exist",
                "missing-prefixed:3b": "pull model manifest: manifest unknown: missing-prefixed:3b",
                "local-file:3b": "file does not exist",
                "local-blob:3b": "blob file not found",
                "other-model:3b": "model 'different:3b' not found",
                "stream-forbidden:3b": "unauthorized: access denied",
                "stream-transient:3b": "registry temporarily unavailable",
            }
            if name in errors:
                raw = (json.dumps({"error": errors[name]}) + "\n").encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/x-ndjson")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            if data.get("model") == "slow-pull-headers:3b":
                time.sleep(3)
                try:
                    self.send_json({"status": "success"})
                except ConnectionError:
                    pass
                return
            if data.get("model") in ("silent-pull:3b", "heartbeat-pull:3b", "progress-pull:3b"):
                self.send_response(200)
                self.send_header("Content-Type", "application/x-ndjson")
                self.end_headers()
                self.wfile.flush()
                try:
                    if data["model"] == "silent-pull:3b":
                        time.sleep(3)
                    else:
                        for i in range(5):
                            completed = i + 1 if data["model"] == "progress-pull:3b" else 1
                            self.wfile.write((json.dumps({"status": "pulling", "total": 5, "completed": completed}) + "\n").encode())
                            self.wfile.flush()
                            time.sleep(0.35)
                        self.wfile.write(b'{"status":"success"}\n')
                        self.wfile.flush()
                except ConnectionError:
                    pass
                return
            if data.get("model") == "missing:3b":
                state["missing_pulls"] += 1
                self.send_json({"error": "model not found"}, 404)
            else:
                state["pull_attempts"] += 1
                if state["pull_attempts"] == 1:
                    self.send_json({"error": "temporary failure"}, 503)
                    return
                state["downloaded"] = True
                raw = b'{"status":"pulling","total":100,"completed":50}\n{"status":"success"}\n'
                self.send_response(200)
                self.send_header("Content-Type", "application/x-ndjson")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
            return
        if self.path == "/api/show":
            self.send_json({"model_info": {"general.architecture": "mock", "mock.block_count": 32, "mock.context_length": 32768}, "capabilities": ["completion", "thinking"]})
            return
        if self.path != "/api/generate":
            self.send_json({"error": "unknown endpoint"}, 404)
            return
        state["calls"] += 1
        if data.get("keep_alive") == 0:
            if data.get("model") == MODEL:
                state["loaded"] = False
            elif data.get("model") == "external:3b":
                state["external"] = False
            self.send_json({"done": True})
            return
        opts = data.get("options", {})
        state["loaded"] = True
        state["ctx"] = opts.get("num_ctx", 8192)
        state["gpu"] = 3 * 1024**3 if opts.get("num_gpu") == -1 else int(3 * 1024**3 * max(0, opts.get("num_gpu", 0)) / 32)
        prompt = data.get("prompt", "")
        if not prompt:
            self.send_json({"done": True})
            return
        if prompt == "slow-headers":
            time.sleep(3)
            try:
                self.send_json({"done": True})
            except ConnectionError:
                pass
            return
        if prompt == "silent-stream":
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Content-Length", "1024")
            self.end_headers()
            self.wfile.flush()
            time.sleep(3)
            return
        if "FAIL_CONFIGURATION" in prompt:
            self.send_json({"error": "unsupported configuration"}, 400)
            return
        if prompt == "http-error":
            self.send_json({"error": "simulated failure"}, 500)
            return
        if state["delay_inference"] > 0:
            time.sleep(state["delay_inference"])
        if state["external_on_inference"]:
            state["external"] = True
            state["external_on_inference"] = False
        if state["runner_failures"] > 0:
            state["runner_failures"] -= 1
            if state["runner_health_failure"] and state["runner_failures"] == 0:
                state["tags_failures"] = 1
            self.send_json({"error": "an error was encountered while running the model: connection forcibly closed by remote host"}, 500)
            return
        if state["stream_failures"] > 0:
            state["stream_failures"] -= 1
            self.close_connection = True
            return
        if state["malformed_failures"] > 0:
            state["malformed_failures"] -= 1
            raw = b'{"broken":\n'
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        if "policyCode: POLICY-" in prompt:
            import re
            policy = re.search(r"policyCode: (POLICY-[a-f0-9]+)", prompt).group(1)
            last = re.search(r"lastCode: (LAST-[a-f0-9]+)", prompt).group(1)
            chunks = [{"response": policy + " " + last, "done": False},
                      {"done": True, "done_reason": "stop", "prompt_eval_count": 1000, "prompt_eval_duration": 2000000000, "eval_count": 20, "eval_duration": 1000000000, "load_duration": 5000000}]
        elif "INVALID_QUALITY" in prompt:
            chunks = [{"response": '{"issues":"unsafe paths","patch":"unsafe paths","tests":[]}', "done": False},
                      {"done": True, "done_reason": "stop", "prompt_eval_count": 300, "prompt_eval_duration": 2000000000, "eval_count": 30, "eval_duration": 1000000000, "load_duration": 5000000}]
        elif "Return only a JSON object" in prompt:
            chunks = [{"response": json.dumps({"issues": ["unsafe paths"], "patch": "Write-Host 'ok'", "tests": ["verify"]}), "done": False},
                      {"done": True, "done_reason": "stop", "prompt_eval_count": 300, "prompt_eval_duration": 2000000000, "eval_count": 30, "eval_duration": 1000000000, "load_duration": 5000000}]
        elif prompt == "stream-error":
            chunks = [{"error": "simulated stream error"}]
        elif prompt == "malformed-stream":
            raw = b'{"broken":\n'
            self.send_response(200)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        elif prompt == "missing-done":
            chunks = [{"response": "incomplete", "done": False}]
        else:
            count = opts.get("num_predict", 96)
            reason = "length"
            if state["short_output"]:
                count = max(1, count - 1)
                reason = "stop"
            chunks = [{"response": "First ", "done": False},
                      {"response": "text.", "done": False},
                      {"done": True, "done_reason": reason, "prompt_eval_count": 1000, "prompt_eval_duration": 2000000000, "eval_count": count, "eval_duration": 8000000000, "load_duration": 5000000}]
        if state["missing_reason"]:
            for chunk in chunks:
                chunk.pop("done_reason", None)
        raw = ("\n".join(json.dumps(x) for x in chunks) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
ready = Path(sys.argv[1])
ready_temp = ready.with_suffix(".tmp")
ready_temp.write_text(str(server.server_port), encoding="ascii")
ready_temp.replace(ready)
server.serve_forever()
