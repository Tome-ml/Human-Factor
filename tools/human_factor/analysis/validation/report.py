from collections import Counter, defaultdict
from datetime import UTC, datetime
from statistics import fmean

SCHEMA = 5


def finite(value):
    return type(value) in (int, float) and abs(value) < float("inf")


class Metrics:
    def __init__(self):
        self.errors = Counter()
        self.counts = Counter()
        self.stages = Counter()
        self.series = defaultdict(list)

    def measure(self, key, value):
        if finite(value) and value >= 0:
            self.series[key].append(value)

    def summary(self):
        timing = {}
        for name, samples in self.series.items():
            ordered = sorted(samples)
            n = len(samples)
            timing[name] = {
                "n": n,
                "max": ordered[-1],
                "p95": ordered[(95 * n - 1) // 100],
                "mean": round(sum(samples) / n, 4),
            }
        return timing


def verdicts(run, metrics, native, model, administration):
    intact = run.get("intact")
    counts, errors, stages = metrics.counts, metrics.errors, metrics.stages
    observed, effects = native.observed, native.effects
    learning, verified = model.learning, native.admin.verified
    if run.get("exitCode", 0):
        errors["runtime exit"] += 1
    if counts["runtime lock acquired"] > 1:
        errors["multiple runtime starts"] += 1
    missing = "missing evidence"
    if intact is False:
        errors["installation drift"] += 1
    if run["finalized"] and run.get("installed"):
        if not counts["runtime lock acquired"]:
            errors["missing runtime startup"] += 1
        if not counts["received frames"]:
            errors["no runtime communication"] += 1
    if not native.manual_switch:
        if (
            run["requested"] == "adaptive"
            and run["finalized"]
            and counts["received frames"]
            and not counts["adaptive ticks"]
        ):
            errors["adaptive mode not observed"] += 1
        if run["requested"] == "shadow" and counts["adaptive ticks"]:
            errors["unexpected adaptive mode"] += 1
    failed = any(
        errors[k]
        for k in (
            "runtime exit",
            "missing runtime startup",
            "no runtime communication",
            "multiple runtime starts",
            "shadow intervention",
            "adaptive mode not observed",
            "unexpected adaptive mode",
        )
    )
    degraded = any(
        errors[k]
        for k in (
            "invalid game clock",
            "dropped events",
            "duplicate or unordered",
            "unmatched model world",
            "retired world",
        )
    )
    invalid = any(
        errors[k]
        for k in (
            "invalid prediction order",
            "duplicate update",
            "unmatched prediction",
            "unmatched native outcome",
            "unverified witness",
            "invalid model observation",
        )
    )
    decisions = dict(
        assistance="partially verified"
        if verified and administration["unresolved orders"]
        else "verified target state"
        if verified
        else "dispatched without verified result"
        if administration["adminDispatched"]
        else "order proposed"
        if administration["adminOrder"]
        else missing,
        installation="changed"
        if intact is False
        else "verified before and after"
        if intact
        else "verified at launch"
        if run.get("coverage")
        else missing,
        runtime="failed"
        if counts["runtimeError"] or failed
        else "running"
        if not run["finalized"] and counts["runtime lock acquired"]
        else "clean exit"
        if run.get("exitCode") == 0 and counts["runtime lock acquired"]
        else missing,
        communication="degraded"
        if counts["staleFrame"] or counts["frameRejected"] or degraded
        else "frames received"
        if counts["received frames"]
        else missing,
        presets="mismatch"
        if errors["preset mismatch"]
        else "observed matches"
        if "matched" in observed.values()
        else missing,
        execution="failed readback"
        if errors["unconfirmed readback"]
        else "incomplete readback"
        if counts["missing readback evidence"]
        else "observation only"
        if not counts["adaptive ticks"] and run["requested"] == "shadow"
        else "confirmed execution"
        if stages["confirmed"]
        else "no eligible opportunity"
        if counts["received frames"] and not stages["eligible proposals"]
        else missing,
        learning="invalid" if invalid else "ordered updates" if learning["accepted"] else missing,
        cleanup="failed"
        if errors["cleanup"]
        else "pending"
        if not run["finalized"]
        else "unresolved edits"
        if counts["unclosed temporary edits"]
        else "incomplete restoration evidence"
        if counts["restorations without proposal ID"] or counts["unlinked manual cleanup"]
        else "restoration observed"
        if stages["restored"]
        else missing,
        consequences="later transitions observed"
        if effects["following confirmed edit"]
        else missing,
        gameplay="requires human assessment",
    )
    incomplete_run = (
        counts["unclosed temporary edits"]
        or counts["restorations without proposal ID"]
        or counts["unlinked manual cleanup"]
        or counts["missing readback evidence"]
        or administration["unresolved orders"]
    )
    state = (
        "issues detected"
        if errors or (run["finalized"] and incomplete_run)
        else "active"
        if not run["finalized"]
        else decisions["assistance"]
        if administration["adminOrder"] and not stages["confirmed"]
        else decisions["execution"]
    )
    return state, decisions


def report(run, metrics, native, model):
    administration = native.admin.summarize(metrics.errors)
    state, decisions = verdicts(run, metrics, native, model, administration)
    actions = Counter(field for _, _, _, field in native.confirmed_edits)
    observed = native.observed
    counts = metrics.counts
    if actions["face"] > 0:
        endings = sum(
            counts[k]
            for k in ("censored", "replaced", "neutral after request", "neutral between samples")
        )
        counts["face end unobserved"] = max(0, actions["face"] - endings)
    return dict(
        schema=SCHEMA,
        administration=administration,
        worlds=sorted(model.variants),
        presetCoverage=dict(
            expected=len(observed), observed=sum(v != "unobserved" for v in observed.values())
        ),
        verdicts=decisions,
        presetReadback=observed,
        swatSpacing=native.movement,
        generalMovement="unsupported",
        systems=native.systems,
        launch=run,
        state=state,
        missions=sorted(model.missions),
        distinctTraits=len(model.traits),
        observations=counts,
        execution=metrics.stages,
        confirmedByAction=actions,
        transitions=native.effects,
        learning=model.learning,
        outcomes=model.outcomes,
        measurements=metrics.summary(),
        issues=metrics.errors,
    )


def display(result, destination):
    counts = result["observations"]
    print(
        "Verdicts",
        result["verdicts"],
        "SWAT spacing",
        dict(result["swatSpacing"]),
        "Presets",
        dict(Counter(result["presetReadback"].values())),
    )
    print(
        result["state"],
        "Missions",
        result["missions"],
        "Characters",
        counts["characters"],
        "Frames",
        counts["received frames"],
    )
    print("Administration", dict(result["administration"]))
    print("Execution", dict(result["execution"]), "Native transitions", dict(result["transitions"]))
    print("Observed", dict(counts), "Confirmed", dict(result["confirmedByAction"]))
    print("Sample means", {k: x["mean"] for k, x in result["measurements"].items()})
    print("Learning", dict(result["learning"]))
    print("Issues", dict(result["issues"]), "Report", destination)
    print("Later transitions do not establish causation. Judge visible differences during play.")


STEPS = ("proposed", "eligible", "attempted", "confirmed", "persisted", "overridden", "rejected")


def utc(seconds):
    return datetime.fromtimestamp(seconds, UTC).isoformat(timespec="seconds") if seconds else None


def summary(values):
    if values:
        return dict(
            samples=len(values),
            mean=fmean(values),
            low=min(values),
            high=max(values),
            first=values[0],
            last=values[-1],
        )


def display_recording(r):
    def fmt(value):
        if value is None:
            return "unavailable"
        return f"{value:.3g}" if isinstance(value, float) else str(value)

    def means(items):
        return "   ".join(f"{k} {fmt(v['mean']) if v else 'unavailable'}" for k, v in items.items())

    recorded, health = r["recorded"], r["health"]
    if r["crash"] and not r["checks"]["runtime"]:
        print(
            "SESSION INVALID — Ready or Not crashed",
            r["crash"]["utc"],
            r["crash"]["exception"] or "",
        )
    elif r["registrationOnly"]:
        print("SESSION INVALID — Only the first NPC registration was recorded")
    elif not r["valid"]:
        print(
            "SESSION INVALID — "
            + (
                "No mission NPC observations recorded"
                if not r.get("characters")
                else "Failed or unavailable checks "
                + ", ".join(k for k, v in r["checks"].items() if not v)
            )
        )
    print(
        "SESSION  ",
        "Live snapshot" if r["live"] else "Offline recording",
        r.get("mission") or "Mission unverified",
        r.get("session", "no session"),
    )
    if r.get("sessionMode"):
        print("Access", r["sessionMode"])
    print(
        f"Recorded game time {fmt(r.get('duration'))} s   Modes {dict(r['modes']) or 'unavailable'}   "
        f"World transitions {max(0, len(r['sessions']) - 1)}"
    )
    print(
        "Launch coverage",
        r["coverage"]["recordedEvents"],
        "records across",
        fmt(r["coverage"]["recordedSeconds"]),
        "game seconds   Selected sequence coverage",
        f"{r['coverage']['sequenceFraction']:.1%}"
        if r["coverage"]["sequenceFraction"]
        else "unavailable",
    )
    if r["sessions"]:
        last = r["sessions"][-1]
        print(
            f"Last persisted submission {r['lastObservation']}  {last['lastEvent']} #{last['lastSeq']}  {last['session']}"
        )
    for demo in r["gameReplays"][-2:]:
        print(
            "Game replay",
            demo["mission"] or "unknown map",
            demo["start"],
            "through",
            demo["lastWrite"],
        )
    for gap in r["gaps"][-3:]:
        print(
            "Recording gap",
            fmt(gap["seconds"]),
            "s",
            gap.get("source", "between samples"),
            f"missing {gap['missing']} events" if gap.get("missing") else "",
        )
    stages = health.get("stages", {})
    if stages:
        print(
            "Last heartbeat",
            utc(health["updated"]),
            " world",
            health.get("state", "starting"),
            "  "
            + "  ".join(
                f"{key} {stages[key]['count']}"
                for key in (
                    "poll",
                    "unavailable",
                    "scanned",
                    "submitted",
                    "evaluations",
                    "generated",
                    "returned",
                    "accepted",
                    "rejected",
                    "writes",
                )
                if key in stages
            ),
        )
        if health.get("state") == "unavailable":
            print("Scans paused", stages.get("unavailable", {}).get("detail", "reason unavailable"))
        for item in health.get("transitions", [])[-4:]:
            print(utc(item["time"]), item["event"], item["detail"])
    else:
        print("No independent runtime heartbeat in this recording.")
    if hooks := health.get("moraleHooks"):
        missing = [name for name, enabled in hooks.items() if enabled is False]
        print(
            "Morale lifecycle events",
            len(health["moraleLifecycle"]),
            "discarded records",
            health["moraleDiscarded"],
            "hooks unavailable",
            ", ".join(missing) or "none",
        )
    for actor, person in r["characters"].items():
        if gaps := person.get("moraleGaps"):
            print(
                f"Morale {person['role']} #{actor}  last {person['moraleStatus']}  incomplete records {dict(gaps)}"
            )
    if r["lastStages"].get("shadowTick"):
        print(
            "Last recorded tick",
            r["lastStages"]["shadowTick"],
            "  Last actor frame",
            r["lastStages"].get("frameReceived") or "unavailable",
        )
    if r["runtimeErrors"]:
        print(
            "Runtime errors",
            dict(Counter(e.get("operation", "unspecified") for e in r["runtimeErrors"])),
        )
    officers = Counter(
        p.get("officerKind", "unclassified")
        for p in r.get("characters", {}).values()
        if p["role"] == "swat"
    )
    if officers:
        print("Officers observed", dict(officers))
    for warning in health.get("warnings", []):
        print("Warning", warning)
    if r["issues"]:
        print("Trace issues", dict(r["issues"]))
    if r["unavailableActions"]:
        print("Unavailable action observations", dict(r["unavailableActions"]))
    if not r.get("characters"):
        print("NPC processing, memory, learning and gameplay effects cannot be established.")
        return
    print(
        "\nNPC ACTIVITY    Characters   Active s   Observations   Decisions   Confirmed edits (NPCs)"
    )
    columns = ("characters", "activeSeconds", "observations", "decisions", "influenced")
    for role, stats in r["roles"].items():
        print(
            f"{role.upper() if role == 'swat' else role.title():<16}"
            + "".join(f"{fmt(stats[k]):>12}" for k in columns)
        )
    print(
        "Recorded adaptive ticks",
        recorded["adaptiveTicks"],
        "  Actor ticks",
        fmt(recorded["actorTicks"]),
        "  Actor frames received",
        recorded["actorFrames"],
        "  Model observations",
        fmt(recorded["modelObservations"]),
    )
    if r["registrationOnly"]:
        print(
            "The trace ends at the first NPC. Sustained processing, memory, learning and gameplay effects cannot be established."
        )
        return
    combat, offline = r["combat"], r.get("offline", {})
    print(
        f"\nCOMBAT PSYCHOLOGY   {combat['confirmedCombat']} suspects in combat   "
        f"{combat['exposureSeconds']:.1f} sampled actor-seconds   Alert contact samples {fmt(combat['contacts'])}"
    )
    print("Native aim cone", dict(combat["cone"]), "  Hit accuracy unavailable.")
    for group, stats in combat["aimErrorDeg"].items():
        print("Sampled ray error to actor origin (degrees)", group, stats)
    if combat["timingFrames"] or combat["adjustments"]["eligible"]:
        print(
            "Timing proposals at sampled ticks",
            combat["timingFrames"],
            "  Field changes",
            dict(combat["adjustments"]),
        )
        print(
            "Mean native baselines",
            means(combat["baselines"]) or "unavailable",
            "  Closure",
            dict(combat["closures"]),
        )
        if perf := offline.get("performance"):
            print(
                "Offline matched timing frames",
                perf["compared"],
                "  Memory A/B",
                perf["AB"],
                "  Learning B/C",
                perf["BC"],
            )
            print(
                "Cone proposal changes from memory A/B",
                perf["coneAB"],
                "  Learning B/C",
                perf["coneBC"],
            )
    for actor, p in combat["actors"].items():
        if p["pressure"]:
            recovery = p["recoveredMotor"]
            pressure = p["combatPressure"] or p["pressure"]
            label = "combat" if p["combatPressure"] else "contact"
            last = p["proposals"][-1] if p["proposals"] else None
            timing = (
                f"   last proposal  turn {last['turn']:+g}%  acquisition {last['settle']:+g}%  "
                f"tracking {last['tracking']:+g}%"
                if last
                else ""
            )
            print(
                f"  #{actor}   {p['seconds']:.1f}s combat   {label} pressure {pressure['first']:.2f} to peak {pressure['high']:.2f}   "
                f"lowest motor {p['motor']['low']:.2f}   attention {p['attention']['low']:.2f}   "
                f"peak latency cost {p['latency']['high']:.2f}   later motor {fmt(recovery and recovery['last'])}{timing}"
            )
    print("\nPSYCHOLOGY   Native averages   " + means(r["native"]))
    if "psychology" in r:
        print("Modeled means  " + means(r["psychology"]))
        print(
            "Values at or above 0.99",
            r["saturation"],
            "  Peak fear across NPCs",
            fmt(r["individualPeakFear"]["low"]),
            "to",
            fmt(r["individualPeakFear"]["high"]),
        )
        m, learning, social = r["memory"], r["learning"], r["social"]
        print(
            f"\nMEMORY   {m['experiences']} experiences   {m['distinctCharacterLabels']} distinct NPC/label pairs   "
            f"{m['repeated']} repeats   {m['recalls']} recall signals in {m['characters']} NPCs   "
            f"{m['duplicateRecords']} duplicate or unordered records skipped"
        )
        print(
            f"\nONLINE LEARNING   {len(learning['predictions'])} predictions   {learning['eligibleOpportunities']} issued while eligible   "
            f"{learning['accepted']} paired updates in {learning['characters']} NPCs   {learning['accepted'] - learning['witnessed']} direct   "
            f"{learning['witnessed']} witnessed   {learning['eligibleOutcomes']} eligible outcomes"
        )
        print("Recorded exclusions", dict(learning["rejections"]) or "none recorded")
        if learning["unpaired"]:
            print("Updates excluded without a unique earlier forecast", len(learning["unpaired"]))
        for name, score in learning["scores"].items():
            delta = score["meanUncertaintyChange"]
            change = f"{delta:+.3f}" if delta is not None else "unavailable"
            print(
                f"  {name}  n={score['n']}  mean expectation {score['meanPrediction']:.3f} "
                f"to {score['meanPosterior']:.3f}  mean uncertainty change {change}"
            )
        print("\nSOCIAL BEHAVIOR  ", dict(social["counts"]))
        changes = [
            e["nextHesitationChange"] for e in social["responses"] if "nextHesitationChange" in e
        ]
        if changes:
            print(
                f"Mean change in modeled hesitation at the next decision {fmean(changes):+.3f} (n={len(changes)})"
            )
    else:
        print(
            "Modeled psychology, recall, learning and social responses unavailable in this trace."
        )
    route = r["navigation"]
    tasks = route["tasks"]
    print(
        "\nSQUAD WORK   Orders",
        len(route["orders"]),
        "  Acknowledged",
        tasks["acknowledged orders"],
        "  Verified targets",
        tasks["verified targets"],
        "  Recoveries",
        tasks["confirmed recoveries"],
        "  Duplicate assignments",
        tasks["duplicate assignments"],
    )
    print("Navigation", dict(route["states"]) or "no transitions recorded")
    if not route["tracked"]:
        print("Recovery tracking unavailable in this capture.")
    if route["mode"]:
        print(
            "Autonomy",
            route["mode"],
            " free-team searches",
            tasks["adminOpportunity"],
            " route queries",
            route["queries"],
            " unknown",
            route["unknown"],
            " deferred fraction of known routes",
            fmt(route["deferredRate"]),
        )
    rec, exploration = route["recovery"], route["exploration"]
    if rec["stalls"]:
        print(
            "Stalls",
            rec["stalls"],
            " attempts",
            dict(rec["attemptsByAction"]),
            " accepted",
            dict(rec["acceptedByAction"]),
            " progress after acceptance",
            f"{rec['progress']}/{rec['accepted']}",
            " median seconds",
            fmt(rec["medianSeconds"]),
            " repeated locations",
            f"{rec['repeatedLocations']}/{rec['locatedStalls']}"
            if rec["locatedStalls"]
            else "unknown",
            " player interruptions",
            rec["preempted"],
        )
        if rec["refreshRequests"]:
            print(
                "Progress after activity refresh",
                rec["progressAfterRefresh"],
                "of",
                rec["refreshRequests"],
            )
        if rec["matchedOrders"]:
            print(
                "Same-order owner completions", rec["completedOrders"], "of", rec["matchedOrders"]
            )
        print(
            "Native order stalls",
            rec["nativeStalls"],
            " progress",
            rec["nativeProgress"],
            " same activity completed",
            rec["nativeComplete"],
            " failed recoveries (all)",
            rec["failed"],
            " additional stalls on same order",
            fmt(rec["repeatedCommandStalls"]),
        )
    if exploration["accepted"]:
        print(
            "Exploration waypoints reached",
            exploration["arrived"],
            "of",
            exploration["accepted"],
            " revisits",
            exploration["revisited"],
            " interrupted",
            exploration["interrupted"],
            " player interruptions",
            exploration["preempted"],
            " assigned by team",
            exploration["fireteams"],
            " farthest arrival from player (cm)",
            fmt(exploration["farthestArrivalCm"]),
        )
    if exploration["revisited"]:
        print(
            "Revisits adding spatial evidence",
            exploration["addedCoverage"],
            "of",
            exploration["measuredRevisits"],
            "observed (transit can be necessary)",
        )
    for session, summary in exploration["coverage"].items():
        print("Sampled spatial coverage", session, summary)
    if route["eligible"]:
        print("Eligible targets ordered", route["orderedEligible"], "of", route["eligible"])
    if route["orders"]:
        print(
            "Tasks",
            {
                key: tasks[key]
                for key in (
                    "tasks assigned",
                    "tasks completed",
                    "tasks interrupted",
                    "tasks reassigned",
                    "abandoned",
                    "duplicate assignments prevented",
                    "player overrides",
                )
            },
        )
    print(
        "Mean seconds",
        means(
            {
                k: r["timing"].get(k)
                for k in (
                    "commandToOrderSeconds",
                    "opportunityToOrderSeconds",
                    "discoveryToOrderSeconds",
                    "adminCompletionSeconds",
                    "stallSeconds",
                )
            }
        ),
    )
    if calculated := offline.get("calculated"):
        print("Calculated outputs in matched frames", dict(calculated))
    print("Observed opportunities by event", dict(r.get("opportunities", {})))
    print(
        "\nGAMEPLAY EFFECTS    Proposed / eligible / attempted / confirmed / persisted / overridden / rejected"
    )
    print(
        "Proposed counts nonzero model samples. Eligible counts requests that passed Lua checks. "
        "Rejected includes failed calls and unchanged values. A dash means unavailable."
    )
    for name, counts in r["gameplay"].items():
        print(
            f"{name:<34}"
            + " ".join(f"{counts[k] if counts[k] is not None else '-':>5}" for k in STEPS)
        )
    if r["restoration"]:
        print("Temporary edit outcomes", dict(r["restoration"]))
    if pending := r["counts"].get("unclosed temporary edits"):
        print("Temporary edits with no verified closure by the end of the trace", pending)
    print("Observed outcomes", dict(r["outcomes"]) or "none recorded")
    intervals = {
        key: value for key, value in r["counts"].items() if key.startswith("face duration ")
    }
    if intervals:
        print(
            "Observed expressions",
            intervals,
            means({"absolute blend target error": r["timing"].get("faceBlendTargetError")}),
        )
    print(
        "\nLEARNING EFFECTIVENESS   Offline A without recall, B with recall, C with recall and learning"
    )
    if offline.get("compared"):
        ab = bc = 0
        for difference in offline["differences"]:
            ab += bool(difference["AB"])
            bc += bool(difference["BC"])
        print(
            f"{offline['compared']} eligible proposals matched C   A/B {ab} changed   B/C {bc} changed   "
            f"{offline['mismatched']} mismatches excluded"
        )
        print(
            "Confirmed edits linked to a changed B/C proposal", len(offline["learningLinkedEdits"])
        )
    else:
        print("No matched eligible comparisons.", offline.get("unavailable", ""))
    print(
        "Independent behavioral attribution unavailable. Proposal changes alone cannot establish causation."
    )
    scores = r.get("learning", {}).get("scores", {})
    for target, score in scores.items():
        print(
            f"  {target}   positive {score['positive']}/{score['n']}   Brier {score['brier']:.3f}   "
            f"prior rate {score['priorRateBrier']:.3f}   neutral 0.250"
        )
    print(
        "Small or one-sided samples limit prediction comparisons."
        if scores
        else "No paired forecasts to score."
    )
    print(
        "\nPERFORMANCE   Mean ms  "
        + means(
            {k: r["timing"].get(k) for k in ("luaMeanPollMs", "meanSquadMs", "roundTripGameMs")}
        )
    )
    print(
        "Launch "
        + "  ".join(
            f"{k} {fmt(stages[k]['ms'] / stages[k]['count']) if stages.get(k, {}).get('count') else 'unavailable'} ms"
            for k in ("submitted", "generated", "telemetry", "writes")
        )
    )
    print(
        "Records/s",
        fmt(r["events"] / r["duration"] if r["duration"] else None),
        "  Runtime errors",
        len(r["runtimeErrors"]),
        "  Dropped records",
        stages.get("dropped", {}).get("count", 0 if stages else "unavailable"),
    )
    if stages.get("rejected"):
        print(
            "Rejected frames",
            stages["rejected"]["count"],
            "  Latest reason",
            stages["rejected"].get("detail"),
        )
    if r["highlights"]:
        print("\nCHARACTER HIGHLIGHTS")
        for line in r["highlights"]:
            print(" ", line)
