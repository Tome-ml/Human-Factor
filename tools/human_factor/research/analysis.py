from collections import Counter, defaultdict
from math import sqrt
from statistics import median

from human_factor.reference.settings import RESEARCH


def distribution(values):
    ratings = [x for x in values if type(x) is int]
    return {
        "counts": [ratings.count(i) for i in range(1, 6)],
        "missing": values.count(None),
        "notApplicable": values.count("na"),
        "median": median(ratings) if ratings else None,
    }


def compare(groups):
    # Each player contributes one sign per version, regardless of mission count
    signs = []
    for arms in groups.values():
        if arms.get("A") and arms.get("B"):
            a, b = median(arms["A"]), median(arms["B"])
            signs.append(int(b > a) - int(a > b))
    up, down = signs.count(1), signs.count(-1)
    n = up + down
    result = {"paired": len(signs), "higher": up, "lower": down, "tied": signs.count(0)}
    if n >= 2:
        z = 1.95996398454
        center = (up + z * z / 2) / (n + z * z)
        half = z * sqrt(up * down / n + z * z / 4) / (n + z * z)
        result.update(higherShare=up / n, wilson95=[max(0, center - half), min(1, center + half)])
    return result


def group():
    return defaultdict(lambda: defaultdict(list))


def mission_rates(mission):
    counts = mission["counts"]
    for name, numerator, denominator in (
        ("verifiedPerOrder", "verifiedOrders", "automaticOrders"),
        ("rejectedPerMove", "rejectedMoves", "moves"),
        ("progressPerRecovery", "restoredProgress", "recoveries"),
    ):
        if counts[denominator]:
            yield name, counts[numerator] / counts[denominator]
    for name, (count, milliseconds) in mission["intervals"].items():
        if count:
            yield name + "Ms", milliseconds / count


def analyze(pairs):
    people, positions, duplicates = set(), set(), set()
    deviations = Counter()
    completed = failed = surveys = 0
    linked = due = missing = orphan = 0
    records = []
    first = {}
    inconsistent = set()
    for pair in pairs:
        mission = pair["mission"]["record"] if pair["mission"] else None
        survey = pair["survey"]["record"] if pair["survey"] else None
        row = mission or survey
        user = row["participant"]
        people.add(user)
        if mission:
            deviations[mission["deviation"]] += 1
            completed += mission["outcome"] == "completed"
            failed += mission["outcome"] == "failed"
            due += mission["surveyDue"]
            linked += bool(survey)
            missing += mission["counts"] is None
        elif survey["linked"]:
            orphan += 1
        if survey:
            surveys += 1
        if row["position"]:
            if first.setdefault(user, row["first"]) != row["first"]:
                inconsistent.add(user)
            index = (user, row["position"])
            if index in positions:
                duplicates.add(index)
            positions.add(index)
        records.append((mission, survey))

    answers = defaultdict(list)
    ratings = defaultdict(group)
    measures = defaultdict(group)
    by_order = defaultdict(group)
    by_map = defaultdict(group)
    outcomes = Counter()
    by_version = defaultdict(list)
    calibration = [[0] * 4 for _ in range(5)]
    exposure = defaultdict(set)
    by_person = group()
    for mission, survey in records:
        row = mission or survey
        user, arm = row["participant"], row["condition"]
        version = (row["protocol"], row["mod"], row["semblance"])
        key = user, version
        trial = arm != "observational"
        eligible_for_pairing = (
            trial and (user, row["position"]) not in duplicates and user not in inconsistent
        )
        if trial:
            exposure[user].add(arm)
        if mission:
            outcomes[(arm, mission["outcome"])] += 1
            if mission["counts"] is not None:
                for i, bucket in enumerate(mission["calibration"]):
                    for j, n in enumerate(bucket):
                        calibration[i][j] += n
                if (
                    eligible_for_pairing
                    and mission["outcome"] != "interrupted"
                    and mission["deviation"] == "none"
                ):
                    for name, value in mission_rates(mission):
                        measures[name][key][arm].append(value)
        if not survey:
            continue
        answers[arm].append(survey["answers"])
        overall = survey["answers"]["overall"]
        by_version[("/".join(map(str, version)), arm)].append(overall)
        if type(overall) is int:
            by_person[arm][user].append(overall)
        if not eligible_for_pairing:
            continue
        for question, value in survey["answers"].items():
            if type(value) is int:
                ratings[question][key][arm].append(value)
        if type(overall) is int:
            by_order[row["first"]][key][arm].append(overall)
            if mission:
                by_map[mission["map"]][key][arm].append(overall)

    missions = deviations.total()
    known = completed + failed
    total = sum(b[0] for b in calibration)
    return {
        "participants": len(people),
        "missions": missions,
        "surveys": surveys,
        "surveyOnly": surveys - linked - orphan,
        "unmatchedLinkedSurveys": orphan,
        "missionsWithoutSurvey": missions - linked,
        "missingMeasurements": missing,
        "surveyOffersDue": due,
        "linkedResponseRate": linked / due if due else None,
        "knownResults": known,
        "completionRate": completed / known if known else None,
        "outcomes": {"/".join(k): v for k, v in sorted(outcomes.items())},
        "ratings": {
            arm: {q: distribution([survey[q] for survey in rows]) for q in RESEARCH["questions"]}
            for arm, rows in sorted(answers.items())
        },
        "participantMedians": {
            arm: sorted(median(scores) for scores in users.values())
            for arm, users in sorted(by_person.items())
        },
        "primary": compare(ratings["overall"]),
        "secondary": {q: compare(ratings[q]) for q in RESEARCH["questions"][:-1]},
        "behavior": {k: compare(g) for k, g in sorted(measures.items())},
        "firstCondition": {k: compare(g) for k, g in sorted(by_order.items())},
        "sameMap": {k: compare(g) for k, g in sorted(by_map.items())},
        "versions": {"/".join(k): distribution(v) for k, v in sorted(by_version.items())},
        "singleConditionParticipants": sum(len(arms) == 1 for arms in exposure.values()),
        "duplicatePositions": len(duplicates),
        "inconsistentOrder": len(inconsistent),
        "deviations": dict(deviations),
        "resolvedPredictions": total,
        "brier": sum(bucket[3] for bucket in calibration) / (1e6 * total) if total else None,
        "calibration": [
            {
                "n": count,
                "observed": positives / count if count else None,
                "expected": predicted / (1e6 * count) if count else None,
            }
            for count, positives, predicted, _ in calibration
        ],
    }


def summary(report):
    primary = report["primary"]
    lines = [
        "# Human Factor research",
        "",
        f"{report['participants']} participants contributed {report['missions']} mission records "
        f"and {report['surveys']} surveys.",
        "",
    ]
    if "higherShare" in primary:
        low, high = primary["wilson95"]
        lines += [
            f"Of {primary['paired']} paired comparisons, {primary['higher']} had a higher "
            f"median realism rating with learning on. {primary['lower']} had a lower rating "
            f"and {primary['tied']} were tied.",
            "Each comparison uses one player's ratings within a single version. "
            f"Excluding ties, {primary['higherShare']:.1%} favored learning "
            f"(95% Wilson interval {low:.1%} to {high:.1%}).",
        ]
    else:
        lines.append("Too few paired, non-tied ratings to estimate a direction.")
    lines += [
        "",
        "Participation and survey completion were optional. Mission mix and repeated play "
        "can affect ratings. Observational records cannot identify a causal effect. "
        "Task rates alone do not measure realism.",
    ]
    return "\n".join(lines) + "\n"
