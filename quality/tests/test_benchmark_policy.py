import hashlib
import json
import tempfile
import unittest
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import benchmark_policy


class BenchmarkPolicyTests(unittest.TestCase):
    def test_default_and_alternate_policy(self):
        default = benchmark_policy.load_policy()
        self.assertEqual(default["Contexts"], (8192, 65536))
        self.assertEqual(default["MinimumTokensPerSecond"], 10)
        self.assertIs(default["RetrievalDecisionEnabled"], False)
        self.assertEqual(default["RamReserveBytes"], 2**30)
        self.assertEqual(default["RamEmergencyBytes"], 2**29)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "benchmark-policy.json"
            data = json.loads(benchmark_policy.DEFAULT_PATH.read_text(encoding="utf-8"))
            data.update(MinimumContext=16384, TargetContext=32768, MinimumTokensPerSecond=11)
            path.write_text(json.dumps(data), encoding="utf-8")
            changed = benchmark_policy.load_policy(path)
            self.assertEqual(changed["Contexts"], (16384, 32768))
            self.assertEqual(changed["MinimumTokensPerSecond"], 11)
            self.assertEqual(changed["PolicySha256"], hashlib.sha256(path.read_bytes()).hexdigest())
            self.assertNotEqual(default["PolicySha256"], changed["PolicySha256"])
            data["RamReserveBytes"] = 2 * 2**30
            data["RamEmergencyBytes"] = 2**30
            path.write_text(json.dumps(data), encoding="utf-8")
            changed_safety = benchmark_policy.load_policy(path)
            self.assertEqual(changed_safety["RamReserveBytes"], 2 * 2**30)
            self.assertNotEqual(changed_safety["PolicySha256"], changed["PolicySha256"])
            data["RamEmergencyBytes"] = 1
            path.write_text(json.dumps(data), encoding="utf-8")
            with self.assertRaises(ValueError):
                benchmark_policy.load_policy(path)
            data["RamEmergencyBytes"] = 2**29
            data["TargetContext"] = 8192
            path.write_text(json.dumps(data), encoding="utf-8")
            with self.assertRaises(ValueError):
                benchmark_policy.load_policy(path)
            path.unlink()
            with self.assertRaises(OSError):
                benchmark_policy.load_policy(path)
