"""Deterministic, resumable functional screening policy; no I/O."""
BLOCK_SIZE = 5
MINIMUM_PASS_FRACTION = 0.5
POLICY = {"block_size": BLOCK_SIZE, "minimum_pass_fraction": MINIMUM_PASS_FRACTION,
          "suspend_zero_first_block": True, "rescue_same_language_passes_first_block": 3,
          "max_rescue_blocks": 1}
NONPASS = {"FAIL", "INVALID_OUTPUT", "EVAL_TIMEOUT"}


def cohort_rows(tasks, records):
    return [records[(t["suite"], t["id"])] for t in tasks
            if (t["suite"], t["id"]) in records]


def decide(tasks, records, rescue=False):
    """Do not assign outcomes to unexecuted tasks or infrastructure failures."""
    rows = cohort_rows(tasks, records)
    n = len(tasks)
    if not n:
        raise ValueError("Empty functional cohort.")
    if any(r["status"] not in NONPASS | {"PASS"} for r in rows):
        raise ValueError("Nonterminal outcome in quality policy.")
    passed = sum(r["status"] == "PASS" for r in rows)
    attempted = len(rows)
    remaining = n - attempted
    lower = passed / n
    upper = (passed + remaining) / n
    if not remaining:
        status = "COMPLETE"
    elif upper < MINIMUM_PASS_FRACTION:
        status = "STOPPED_MAXIMUM_BELOW_FLOOR"
    elif attempted >= BLOCK_SIZE and passed == 0 and not rescue:
        status = "SUSPENDED_ZERO_FIRST_BLOCK"
    else:
        status = "CONTINUE"
    return {"decision": status, "scheduled": n, "attempted": attempted, "passed": passed,
            "unexecuted": remaining, "lower_bound": lower, "upper_bound": upper}


def cohorts(tasks):
    result = {}
    for task in tasks:
        key = task["suite"]
        group = result.setdefault(key, [])
        if group and task["language"] != group[0]["language"]:
            raise ValueError("Mixed language cohort must have a distinct suite ID.")
        group.append(task)
    return result


def first_block_rescue(group, all_groups, records):
    # A related successful track provides a limited reason to revisit zero
    # first-block performance. Fixed task ordering keeps this reproducible.
    for other in all_groups.values():
        if other is group or other[0]["language"] != group[0]["language"]:
            continue
        rows = cohort_rows(other[:BLOCK_SIZE], records)
        if len(rows) == BLOCK_SIZE and sum(r["status"] == "PASS" for r in rows) >= 3:
            return True
    return False


def decisions(tasks, records):
    groups = cohorts(tasks)
    out = {}
    first_round_finished = all(len(cohort_rows(g[:BLOCK_SIZE], records)) == min(BLOCK_SIZE, len(g))
                               for g in groups.values())
    for key, group in groups.items():
        rescue = first_round_finished and first_block_rescue(group, groups, records)
        d = decide(group, records, rescue=rescue)
        d["rescue_available"] = rescue and d["attempted"] == BLOCK_SIZE and d["passed"] == 0
        # A zero-result rescue can never trigger further rescues.
        if rescue and d["attempted"] >= 2 * BLOCK_SIZE and d["passed"] == 0 and d["unexecuted"]:
            d["decision"] = "STOPPED_MAXIMUM_BELOW_FLOOR" if d["upper_bound"] < MINIMUM_PASS_FRACTION else "SUSPENDED_ZERO_RESCUE"
        out[key] = d
    return out


def next_batch(tasks, records):
    """First 5 across every cohort, then round-robin further blocks.
    Shorten a block to the failure budget when reaching the mathematical
    stopping point is possible. A pending checkpoint never counts as failure.
    """
    groups = cohorts(tasks)
    ds = decisions(tasks, records)
    active = [(key, group, ds[key]) for key, group in groups.items()
              if ds[key]["decision"] == "CONTINUE"]
    if not active:
        return []
    key, group, d = min(active, key=lambda item: (item[2]["attempted"] // BLOCK_SIZE,
                                                 item[2]["passed"] == 1 and item[2]["attempted"] >= BLOCK_SIZE,
                                                 list(groups).index(item[0])))
    remaining = [t for t in group if (t["suite"], t["id"]) not in records]
    failures = d["attempted"] - d["passed"]
    # At 15 tasks and a 50% floor, the eighth failure is decisive.
    failure_budget = len(group) - (len(group) + 1) // 2 + 1 - failures
    block_remaining = BLOCK_SIZE - d["attempted"] % BLOCK_SIZE
    return remaining[:min(BLOCK_SIZE, block_remaining, max(1, failure_budget))]
