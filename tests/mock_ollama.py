"""Deterministic loopback Ollama API fixture; no models or network downloads."""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MODEL = "mock:3b"
state = {"loaded": False, "ctx": 8192, "gpu": 0, "calls": 0}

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
            self.send_json({"models": [{"name": MODEL, "digest": "mock-digest", "size": 2 * 1024**3, "details": {"parameter_size": "3B"}}]})
        elif self.path == "/api/ps":
            self.send_json({"models": [{"name": MODEL, "context_length": state["ctx"], "size": 3 * 1024**3, "size_vram": state["gpu"]}] if state["loaded"] else []})
        elif self.path == "/calls":
            self.send_json({"calls": state["calls"]})
        else:
            self.send_json({"error": "unknown endpoint"}, 404)

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/show":
            self.send_json({"model_info": {"general.architecture": "mock", "mock.block_count": 32, "mock.context_length": 32768}, "capabilities": ["completion", "thinking"]})
            return
        if self.path != "/api/generate":
            self.send_json({"error": "unknown endpoint"}, 404)
            return
        state["calls"] += 1
        if data.get("keep_alive") == 0:
            state["loaded"] = False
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
        if prompt == "http-error":
            self.send_json({"error": "simulated failure"}, 500)
            return
        if prompt == "stream-error":
            chunks = [{"error": "simulated stream error"}]
        elif prompt == "missing-done":
            chunks = [{"response": "incomplete", "done": False}]
        else:
            count = opts.get("num_predict", 96)
            chunks = [{"response": "First ", "done": False},
                      {"response": "text.", "done": False},
                      {"done": True, "done_reason": "length", "prompt_eval_count": 1000, "prompt_eval_duration": 2000000000, "eval_count": count, "eval_duration": 8000000000, "load_duration": 5000000}]
        raw = ("\n".join(json.dumps(x) for x in chunks) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
Path(sys.argv[1]).write_text(str(server.server_port), encoding="ascii")
server.serve_forever()
