import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import swe_catalog as cat
import swe_plan
from test_swe import normalized
import swe

def catalog():
    rows = []
    for idx, suite in enumerate(cat.SUITES):
        for n in range(17):
            row = normalized(suite)
            row.update({"id": f"case-{idx}-{n}", "repo": f"demo/repo-{idx}",
                        "pull_number": n + 1, "base_commit": f"{idx * 100 + n + 1:040x}"})
            for key in ("image_id", "context", "editable_paths"):
                del row[key]
            rows.append(row)
    return {"tasks": rows}

class SwePlanTests(unittest.TestCase):
    def test_seven_cohorts_and_gold_free(self):
        data = catalog()
        result = swe_plan.prepare_queue(data, "a" * 64)
        self.assertEqual(len(result["tasks"]), 105)
        self.assertEqual(result, swe_plan.prepare_queue({"tasks": list(reversed(data["tasks"]))}, "a" * 64))
        self.assertEqual({p["selected_for_preparation"] for p in result["progress"].values()}, {15})
        for row in result["tasks"]:
            self.assertTrue({"reference", "test_patch", "baseline", "context", "controls", "image_id"}.isdisjoint(row))
            self.assertEqual(row["status"], "REQUIRES_REVIEWED_CONTEXT_AND_IMAGE")

    def test_verified_and_explicit_exclusion(self):
        data = catalog()
        row = data["tasks"][0]
        task = normalized(row["suite"])
        task.update(row)
        task["controls"] = {"identity": swe.key(task), "base": "FAIL",
                            "base_transitions_verified": True, "reference": "PASS",
                            "expected_tests": 2, "base_passed_tests": 1, "reference_passed_tests": 2}
        excluded = {"suite": row["suite"], "id": data["tasks"][1]["id"], "reason": "Reviewed build not compatible"}
        result = swe_plan.prepare_queue(data, "a" * 64, [task], [excluded])
        self.assertEqual(len(result["tasks"]), 104)
        self.assertEqual(result["progress"][row["suite"]]["verified"], 1)
        self.assertNotIn(row["id"], [t["id"] for t in result["tasks"]])
        self.assertNotIn(excluded["id"], [t["id"] for t in result["tasks"]])
        task["prompt"] = "changed"
        task["controls"]["identity"] = swe.key(task)
        with self.assertRaises(ValueError):
            swe_plan.prepare_queue(data, "a" * 64, [task])

    def test_duplicate_pr_rejected(self):
        data = catalog()
        data["tasks"][1]["pull_number"] = data["tasks"][0]["pull_number"]
        with self.assertRaises(ValueError):
            swe_plan.prepare_queue(data, "a" * 64)

if __name__ == "__main__":
    unittest.main()
