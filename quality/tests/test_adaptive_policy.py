"""Regression tests for adaptive quality policy and resumable batching."""
from pathlib import Path
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import adaptive_policy as p
import run


def cohort(suite, language="python"):
    return [{"suite": suite, "id": str(i), "language": language} for i in range(15)]


def put(records, tasks, results):
    for t, status in zip(tasks, results):
        records[(t["suite"], t["id"])] = {"status": status}


class AdaptiveQualityTests(unittest.TestCase):
    def test_initial_suspension_and_bounds(self):
        a = cohort("evalplus")
        records = {}
        put(records, a, ["FAIL"]*5)
        d = p.decide(a, records)
        self.assertEqual(d["decision"], "SUSPENDED_ZERO_FIRST_BLOCK")
        self.assertEqual(d["lower_bound"], 0)
        self.assertAlmostEqual(d["upper_bound"], 10/15)
        self.assertEqual(p.next_batch(a, records), [])

    def test_mathematical_stop_and_shortened_batch(self):
        a = cohort("evalplus")
        records = {}
        put(records, a, ["PASS"]+["FAIL"]*4)
        self.assertEqual(len(p.next_batch(a, records)), 4)
        put(records, a[5:], ["FAIL"]*4)
        self.assertEqual(p.decide(a, records)["decision"], "STOPPED_MAXIMUM_BELOW_FLOOR")
        self.assertEqual(p.next_batch(a, records), [])

    def test_round_robin_and_related_rescue(self):
        a, b, c = cohort("evalplus"), cohort("aider-polyglot"), cohort("multipl-e", "javascript")
        tasks = a+b+c
        records = {}
        self.assertEqual(p.next_batch(tasks, records), a[:5])
        put(records, a, ["FAIL"]*5)
        self.assertEqual(p.next_batch(tasks, records), b[:5])
        put(records, b, ["PASS"]*3+["FAIL"]*2)
        self.assertEqual(p.next_batch(tasks, records), c[:5])
        put(records, c, ["FAIL"]*5)
        self.assertTrue(p.decisions(tasks, records)["evalplus"]["rescue_available"])
        self.assertEqual(p.next_batch(tasks, records), a[5:8])
        put(records, a[5:], ["FAIL"]*3)
        self.assertEqual(p.decisions(tasks, records)["evalplus"]["decision"], "STOPPED_MAXIMUM_BELOW_FLOOR")
        self.assertEqual(p.decisions(tasks, records)["multipl-e"]["decision"], "SUSPENDED_ZERO_FIRST_BLOCK")

    def test_infrastructure_not_a_candidate_failure(self):
        a = cohort("evalplus")
        with self.assertRaises(ValueError):
            p.decide(a, {("evalplus", "0"): {"status": "INFRASTRUCTURE_ERROR"}})

    def test_full_cohort_has_exact_score(self):
        a = cohort("evalplus")
        records = {}
        put(records, a, ["PASS"]*8+["FAIL"]*7)
        d = p.decide(a, records)
        self.assertEqual(d["decision"], "COMPLETE")
        self.assertEqual(d["lower_bound"], d["upper_bound"])
        self.assertEqual(run.summarize(a, records, adaptive=True)["evalplus"]["pass_at_1"], 8/15)

    def test_batch_checkpoint_resume_and_unload_before_execution(self):
        a = cohort("evalplus")
        records = {}
        events = []
        args = SimpleNamespace(model="mock:1b", generation_timeout=1, evaluation_timeout=1)
        generated = {"answer": "def inc(x): return x+1", "done_reason": "stop"}
        def generate(*args, **kwargs):
            self.assertEqual(kwargs["keep_alive"], "5m")
            events.append("generate")
            return generated
        def evaluate(*args):
            self.assertEqual(events[-1], "unload" if events.count("evaluate") == 0 else "evaluate")
            events.append("evaluate")
            return {"status": "FAIL"}
        with tempfile.TemporaryDirectory() as temp, \
                patch.object(run, "require_idle"), patch.object(run, "require_memory"), \
                patch.object(run, "installed_digest", return_value="a"*64), \
                patch.object(run, "running_owned", return_value=True), \
                patch.object(run, "unload_owned", side_effect=lambda *a: events.append("unload")), \
                patch.object(run, "generate", side_effect=generate), \
                patch.object(run, "evaluate", side_effect=run.InfrastructureError("mock sandbox failure")):
            root = Path(temp)
            with self.assertRaises(run.InfrastructureError):
                run.adaptive_batches(a, records, root, {"test": 1}, args, {}, "a"*64, [], {"evalplus": "mock"},
                                     time.monotonic()+500, lambda: None)
            self.assertEqual(events, ["generate"]*5+["unload"])
            self.assertEqual(len(list(root.glob("*.generated.json"))), 5)
            self.assertFalse(records)
            with patch.object(run, "evaluate", side_effect=evaluate), \
                    patch.object(run, "generate", side_effect=AssertionError("regenerated saved answer")):
                self.assertEqual(run.adaptive_batches(a, records, root, {"test": 1}, args, {}, "a"*64, [], {"evalplus": "mock"},
                                                      time.monotonic()+500, lambda: None), 0)
            self.assertEqual(len(records), 5)
            self.assertEqual(events.count("generate"), 5)

    def test_foreign_runner_not_unloaded(self):
        with patch.object(run, "api", return_value={"models": [{"name": "foreign", "digest": "b"*64}]}) as api:
            with self.assertRaises(run.InfrastructureError):
                run.unload_owned("mock:1b", "a"*64)
            api.assert_called_once_with("/api/ps")


if __name__ == "__main__":
    unittest.main()
