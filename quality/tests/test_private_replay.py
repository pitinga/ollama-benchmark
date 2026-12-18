import argparse
import hashlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import private_replay
import benchmark_policy
import run


class PrivateReplayTests(unittest.TestCase):
    def admission(self):
        rungs, probes, measurements = [], [], []
        for ctx in (2048, 4096, 8192, 16384):
            probe = {"Id": f"context-{ctx}", "Gpu": 0, "Threads": 8, "Batch": 256,
                     "Context": ctx, "Kind": "Screen" if ctx == 2048 else "Context",
                     "InputTarget": 512 if ctx == 2048 else int(ctx * .65),
                     "OutputTarget": 64 if ctx == 2048 else 192, "Repeats": 2,
                     "Retrieval": ctx != 2048, "Thinking": False, "UseMMap": False}
            sample = {"Status": "OK", "DoneReason": "length", "Rate": 12,
                      "InputTokens": probe["InputTarget"], "OutputTokens": probe["OutputTarget"]}
            measurements.append({"Id": probe["Id"], "Context": ctx, "Status": "OK",
                                 "Stable": True, "RetrievalPassed": True, "Samples": [sample, sample],
                                 "EffectiveProfile": {"Status": "VERIFIED", "EffectiveKvCache": "q4_0",
                                                      "FlashAttention": True, "MMapEnabled": False}})
            rungs.append({"Context": ctx, "Outcome": "QUALIFIED", "BestSettings": probe})
            probes.append(probe)
        q = {"Name": "benchmark-model:latest", "Digest": "a" * 64, "Prune": False,
             "QualityEligible": True, "QualityContext": 16384, "MaximumQualifiedContext": 16384,
             "QualitySettings": probes[-1], "ContextResults": rungs, "Probes": probes,
             "Measurements": measurements}
        replay = {"Schema": 1, "Protocol": "3.8", "Queue": "b" * 64,
                  "ManifestDigest": q["Digest"], "Cache": "q4_0", "Campaign": "c" * 64,
                  "PerformanceSha256": "d" * 64, "FixtureSha256": "e" * 64,
                  "Probe": q["QualitySettings"]}
        raw = json.dumps(replay, separators=(",", ":"))
        return {"schema": 2, "protocol": "3.8", "ollama": "0.40.21", "qualification": q,
                "replay_json": raw, "replay_sha256": hashlib.sha256(raw.encode()).hexdigest()}

    def test_private_admission_exact_options(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "admission.json"
            data = self.admission()
            p.write_text(json.dumps(data))
            args = argparse.Namespace(adaptive_admission=p, model="benchmark-model:latest", private_broker=True)
            options, provenance = run.adaptive_settings(args, "a" * 64)
            self.assertEqual(options["num_ctx"], 16384)
            self.assertIs(options["use_mmap"], False)
            self.assertEqual(provenance["effective_kv_cache"], "q4_0")
            args.private_broker = False
            with self.assertRaises(run.InfrastructureError):
                run.adaptive_settings(args, "a" * 64)
            args.private_broker = True
            data["qualification"]["Measurements"][0]["EffectiveProfile"]["EffectiveKvCache"] = "q8_0"
            p.write_text(json.dumps(data))
            with self.assertRaises(run.InfrastructureError):
                run.adaptive_settings(args, "a" * 64)

    def test_frontier_replay_uses_only_largest_verified_context(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "admission.json"
            args = argparse.Namespace(adaptive_admission=path, model="benchmark-model:latest", private_broker=True)
            for target in (8192, 65536):
                data = self.admission()
                q = data["qualification"]
                policy = benchmark_policy.load_policy()
                q["Methodology"] = benchmark_policy.METHODOLOGY
                q["PolicySha256"] = policy["PolicySha256"]
                q["QualityContext"] = q["MaximumQualifiedContext"] = target
                q["ContextResults"] = [q["ContextResults"][2]]
                q["Probes"] = [q["Probes"][2]]
                q["Measurements"] = [q["Measurements"][2]]
                q["Probes"][0]["PolicySha256"] = policy["PolicySha256"]
                if target == 65536:
                    from copy import deepcopy
                    probe = deepcopy(q["Probes"][0])
                    probe.update(Id="context-65536", Context=65536, InputTarget=int(65536 * .65))
                    m = deepcopy(q["Measurements"][0])
                    m.update(Id=probe["Id"], Context=65536)
                    for sample in m["Samples"]:
                        sample["InputTokens"] = probe["InputTarget"]
                    q["ContextResults"].append({"Context": 65536, "Outcome": "QUALIFIED", "BestSettings": probe})
                    q["Probes"].append(probe)
                    q["Measurements"].append(m)
                q["QualitySettings"] = q["Probes"][-1]
                replay = json.loads(data["replay_json"])
                replay["Probe"] = q["QualitySettings"]
                replay["PolicySha256"] = policy["PolicySha256"]
                raw = json.dumps(replay, separators=(",", ":"))
                data.update(replay_json=raw, replay_sha256=hashlib.sha256(raw.encode()).hexdigest())
                path.write_text(json.dumps(data))
                options, provenance = run.adaptive_settings(args, "a" * 64)
                self.assertEqual(options["num_ctx"], target)
                self.assertEqual(provenance["qualified_context"], target)
                sample = q["Measurements"][-1]["Samples"][0]
                original_input = sample["InputTokens"]
                for invalid_input in (target, str(original_input), True, float(original_input)):
                    sample["InputTokens"] = invalid_input
                    path.write_text(json.dumps(data))
                    with self.assertRaises(run.InfrastructureError):
                        run.adaptive_settings(args, "a" * 64)
                sample["InputTokens"] = original_input
                q["PolicySha256"] = "f" * 64
                path.write_text(json.dumps(data))
                with self.assertRaises(run.InfrastructureError):
                    run.adaptive_settings(args, "a" * 64)
                q["PolicySha256"] = policy["PolicySha256"]
                q["Measurements"][-1]["Samples"][0]["Rate"] = 9.99
                path.write_text(json.dumps(data))
                with self.assertRaises(run.InfrastructureError):
                    run.adaptive_settings(args, "a" * 64)

    def test_alternate_policy_propagates_to_replay(self):
        from copy import deepcopy
        with tempfile.TemporaryDirectory() as tmp:
            policy_path = Path(tmp) / "policy.json"
            fixture = json.loads(benchmark_policy.DEFAULT_PATH.read_text(encoding="utf-8"))
            fixture.update(MinimumContext=16384, TargetContext=32768, MinimumTokensPerSecond=11)
            policy_path.write_text(json.dumps(fixture), encoding="utf-8")
            with mock.patch.object(benchmark_policy, "DEFAULT_PATH", policy_path):
                policy = benchmark_policy.load_policy()
                data = self.admission()
                q = data["qualification"]
                q["Methodology"] = benchmark_policy.METHODOLOGY
                q["PolicySha256"] = policy["PolicySha256"]
                original_probe = deepcopy(q["Probes"][-1])
                original_measurement = deepcopy(q["Measurements"][-1])
                q["Probes"], q["Measurements"], q["ContextResults"] = [], [], []
                for ctx in (16384, 32768):
                    probe = deepcopy(original_probe)
                    probe.update(Id=f"context-{ctx}", Context=ctx, InputTarget=int(ctx * .65),
                                 PolicySha256=policy["PolicySha256"])
                    m = deepcopy(original_measurement)
                    m.update(Id=probe["Id"], Context=ctx)
                    for sample in m["Samples"]:
                        sample.update(InputTokens=probe["InputTarget"], Rate=12)
                    q["Probes"].append(probe)
                    q["Measurements"].append(m)
                    q["ContextResults"].append({"Context": ctx, "Outcome": "QUALIFIED", "BestSettings": probe})
                q.update(QualityContext=32768, MaximumQualifiedContext=32768, QualitySettings=q["Probes"][-1])
                replay = json.loads(data["replay_json"])
                replay.update(Probe=q["QualitySettings"], PolicySha256=policy["PolicySha256"])
                raw = json.dumps(replay, separators=(",", ":"))
                data.update(replay_json=raw, replay_sha256=hashlib.sha256(raw.encode()).hexdigest())
                path = Path(tmp) / "admission.json"
                path.write_text(json.dumps(data), encoding="utf-8")
                args = argparse.Namespace(adaptive_admission=path, model=q["Name"], private_broker=True)
                options, provenance = run.adaptive_settings(args, q["Digest"])
                self.assertEqual(options["num_ctx"], 32768)
                self.assertEqual(provenance["benchmark_policy_sha256"], policy["PolicySha256"])
                q["Measurements"][-1]["Samples"][0]["Rate"] = 10.5
                path.write_text(json.dumps(data), encoding="utf-8")
                with self.assertRaises(run.InfrastructureError):
                    run.adaptive_settings(args, q["Digest"])

    def test_speculative_replay_requires_effective_usage(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "admission.json"
            data = self.admission()
            q = data["qualification"]
            replay = json.loads(data["replay_json"])
            for i, probe in enumerate(q["Probes"]):
                probe["DraftNumPredict"] = 4
                q["ContextResults"][i]["BestSettings"]["DraftNumPredict"] = 4
                q["Measurements"][i]["EffectiveProfile"].update(
                    {"DraftTokens": 4, "DraftState": "USED", "SpecType": "draft-mtp",
                     "DraftCache": "q4_0", "DraftObservations": 2, "DraftGenerated": 100, "DraftAccepted": 50})
                for sample in q["Measurements"][i]["Samples"]:
                    sample.update({"DraftObservations": 1, "DraftGenerated": 50, "DraftAccepted": 25})
            q["QualitySettings"]["DraftNumPredict"] = 4
            replay["Probe"] = q["QualitySettings"]
            raw = json.dumps(replay, separators=(",", ":"))
            data["replay_json"] = raw
            data["replay_sha256"] = hashlib.sha256(raw.encode()).hexdigest()
            path.write_text(json.dumps(data))
            args = argparse.Namespace(adaptive_admission=path, model="benchmark-model:latest", private_broker=True)
            options, provenance = run.adaptive_settings(args, "a" * 64)
            self.assertEqual(options["draft_num_predict"], 4)
            self.assertEqual(provenance["draft_num_predict"], 4)
            q["Measurements"][0]["Samples"][0]["DraftGenerated"] = 0
            path.write_text(json.dumps(data))
            with self.assertRaises(run.InfrastructureError):
                run.adaptive_settings(args, "a" * 64)
            q["Measurements"][0]["Samples"][0]["DraftGenerated"] = 50
            q["Measurements"][0]["EffectiveProfile"]["DraftCache"] = "f16"
            path.write_text(json.dumps(data))
            with self.assertRaises(run.InfrastructureError):
                run.adaptive_settings(args, "a" * 64)

    def test_external_draft_replay_binds_both_blobs(self):
        for kind, spec in (("EXTERNAL_STANDARD", "draft-simple"), ("EXTERNAL_EAGLE3", "draft-eagle3")):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "admission.json"
                data = self.admission()
                q = data["qualification"]
                replay = json.loads(data["replay_json"])
                for i, probe in enumerate(q["Probes"]):
                    n = 0 if i == 0 else 4
                    probe.update({"DraftNumPredict": n, "DraftKind": kind,
                                  "TargetBlobDigest": "f" * 64, "DraftBlobDigest": "1" * 64})
                    evidence = q["Measurements"][i]["EffectiveProfile"]
                    evidence.update({"DraftTokens": n, "TargetBlobDigest": "f" * 64,
                                     "DraftState": "USED" if n else "DISABLED",
                                     "DraftObservations": 2 if n else 0,
                                     "DraftGenerated": 100 if n else 0, "DraftAccepted": 50 if n else 0})
                    if n:
                        evidence.update({"SpecType": spec, "DraftCache": "q4_0",
                                         "DraftKind": kind, "DraftBlobDigest": "1" * 64})
                        for sample in q["Measurements"][i]["Samples"]:
                            sample.update({"DraftObservations": 1, "DraftGenerated": 50, "DraftAccepted": 25})
                replay["Probe"] = q["QualitySettings"]
                raw = json.dumps(replay, separators=(",", ":"))
                data["replay_json"] = raw
                data["replay_sha256"] = hashlib.sha256(raw.encode()).hexdigest()
                path.write_text(json.dumps(data))
                args = argparse.Namespace(adaptive_admission=path, model="benchmark-model:latest", private_broker=True)
                options, provenance = run.adaptive_settings(args, "a" * 64)
                self.assertEqual(options["draft_num_predict"], 4)
                self.assertEqual(provenance["draft_kind"], kind)
                self.assertEqual(provenance["draft_blob_digest"], "1" * 64)
                q["Measurements"][0]["EffectiveProfile"]["TargetBlobDigest"] = "2" * 64
                path.write_text(json.dumps(data))
                with self.assertRaises(run.InfrastructureError):
                    run.adaptive_settings(args, "a" * 64)
                q["Measurements"][0]["EffectiveProfile"]["TargetBlobDigest"] = "f" * 64
                q["Measurements"][1]["EffectiveProfile"]["DraftBlobDigest"] = "2" * 64
                path.write_text(json.dumps(data))
                with self.assertRaises(run.InfrastructureError):
                    run.adaptive_settings(args, "a" * 64)

    def test_transport_no_direct_http_fallback(self):
        reader = io.BytesIO(b'{"schema":1,"id":1,"ok":true,"data":{"version":"0.40.21"}}\n'
                            b'{"schema":1,"id":2,"ok":true,"data":{"done":true}}\n')
        writer = io.BytesIO()
        broker = private_replay.Broker(reader, writer)
        with mock.patch.object(run, "_PRIVATE_BROKER", broker), mock.patch.object(
                run.urllib.request, "build_opener", side_effect=AssertionError("HTTP forbidden")), mock.patch.object(
                run.subprocess, "Popen", side_effect=AssertionError("HTTP subprocess forbidden")):
            self.assertEqual(run.api("/api/version")["version"], "0.40.21")
            self.assertTrue(run.guarded_generate_request({"model": "benchmark-model:latest"}, 30)["done"])
        requests = [json.loads(line) for line in writer.getvalue().splitlines()]
        self.assertEqual([r["id"] for r in requests], [1, 2])
        self.assertEqual(requests[1]["path"], "/api/generate")

    def test_bad_response_stops_protocol(self):
        for bad in (b"", b'{"schema":1,"id":2,"ok":true,"data":{}}\n',
                    b'{"schema":1,"id":1,"ok":false,"data":{}}\n'):
            broker = private_replay.Broker(io.BytesIO(bad), io.BytesIO())
            with self.assertRaises(private_replay.BrokerError):
                broker.request("/api/version")
            with self.assertRaises(private_replay.BrokerError):
                broker.request("/api/version")
        broker = private_replay.Broker(io.BytesIO(), io.BytesIO())
        with self.assertRaises(private_replay.BrokerError):
            broker.request("/api/generate", {"model": "user-model:latest"})
        with self.assertRaises(private_replay.BrokerError):
            broker.request("/api/delete")

    def test_replay_digest(self):
        data = self.admission()
        data["replay_json"] += " "
        with self.assertRaises(private_replay.BrokerError):
            private_replay.validate_replay(data, "benchmark-model:latest", "a" * 64)


if __name__ == "__main__":
    unittest.main()
