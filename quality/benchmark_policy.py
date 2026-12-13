"""One packaged source of current A/B/C policy; no consumer defaults."""
import hashlib
import json
import math
from pathlib import Path

DEFAULT_PATH = Path(__file__).resolve().parents[1] / "adaptive" / "benchmark-policy.json"
METHODOLOGY = "FRONTIER_POLICY_V2"


def load_policy(path=None):
    raw = Path(path if path is not None else DEFAULT_PATH).read_bytes()
    if not 0 < len(raw) <= 16384:
        raise ValueError("Invalid benchmark policy size.")
    c = json.loads(raw.decode("utf-8-sig"))
    keys = {"MinimumContext", "TargetContext", "MinimumTokensPerSecond", "KvCaches",
            "WeightQuantizations", "DesiredWeight", "TuningAlternatives", "TtftDecisionEnabled",
            "PromptFraction", "OutputTokens", "Repeats", "RetrievalDecisionEnabled",
            "RamReserveBytes", "RamEmergencyBytes"}
    if not isinstance(c, dict) or set(c) != keys:
        raise ValueError("Invalid benchmark policy fields.")
    if any(type(c[k]) is not int for k in ("MinimumContext", "TargetContext", "TuningAlternatives",
                                           "OutputTokens", "Repeats", "RamReserveBytes", "RamEmergencyBytes")):
        raise ValueError("Invalid benchmark policy integer.")
    if any(type(c[k]) not in (int, float) or not math.isfinite(c[k])
           for k in ("MinimumTokensPerSecond", "PromptFraction")):
        raise ValueError("Invalid benchmark policy number.")
    if (not 8192 <= c["MinimumContext"] < c["TargetContext"] <= 65536
            or c["MinimumTokensPerSecond"] <= 0 or not 1 <= c["TuningAlternatives"] <= 8
            or not .5 <= c["PromptFraction"] <= .8 or c["OutputTokens"] < 64
            or c["OutputTokens"] > c["MinimumContext"] * (1 - c["PromptFraction"]) - 128
            or not 2 <= c["Repeats"] <= 10 or c["TtftDecisionEnabled"] is not False
            or type(c["RetrievalDecisionEnabled"]) is not bool
            or not 2**30 <= c["RamReserveBytes"] <= 64 * 2**30
            or not 2**29 <= c["RamEmergencyBytes"] < c["RamReserveBytes"]):
        raise ValueError("Unsupported or unsafe benchmark policy.")
    for key, allowed in (("KvCaches", ["q4_0", "q8_0"]),
                         ("WeightQuantizations", ["Q2_K", "Q3_K_M", "Q4_K_M", "Q5_K_M"])):
        values = c[key]
        if not isinstance(values, list) or not values or values != allowed[:len(values)]:
            raise ValueError("Unsupported ordered cache or weight sequence.")
    if c["DesiredWeight"] not in c["WeightQuantizations"]:
        raise ValueError("Desired weight not selected.")
    c["Contexts"] = (c["MinimumContext"], c["TargetContext"])
    c["PolicySha256"] = hashlib.sha256(raw).hexdigest()
    return c
