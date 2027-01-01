import json
import os
import re
import time
from collections import Counter, defaultdict
from datetime import datetime
from itertools import chain, pairwise
from xml.etree import ElementTree

from human_factor.data.missions import resolve
from human_factor.data.psychology import SOCIAL

from human_factor.reference import observations

from .replay import preferences, reconstruct
from .validation.administration import navigation
from .validation.behavior import RESPONSE_FIELDS, Behavior, combat_psychology, effects
from .validation.learning import ROLES, linked_edits, research
from .validation.report import Metrics, display_recording, finite, utc
from .validation.session import read_native, valid_observation, write


def valid_update(update):
    if not isinstance(update, dict) or not isinstance(update.get("target"), str):
        return False
    if "issued" in update:
        if not observations.valid_index(update["issued"]):
            return False
    elif "rejected" in update:
        return isinstance(update["rejected"], str)
    elif (
        not observations.valid_index(update.get("forecastSeq"))
        or type(update.get("witnessed")) is not bool
        or not finite(update.get("posterior"))
        or any(
            not finite(update[k]) for k in ("uncertaintyBefore", "uncertaintyAfter") if k in update
        )
    ):
        return False
    return (
        finite(update.get("prediction"))
        and 0 <= update["prediction"] <= 1
        and type(update.get("eligible")) is bool
    )


def valid_sample(data):
    if not isinstance(data, dict) or not isinstance(data.get("proposal", ""), str):
        return False
    if type(data.get("evidenceSeq", 0)) is not int:
        return False
    if not isinstance(data.get("performance", {}), dict):
        return False
    if "fear" not in data:
        return True
    decision = data.get("decision", {})
    required = ("familiarity", "rememberedAdversity", "hesitation")
    if not isinstance(decision, dict):
        return False
    if decision and (
        not isinstance(decision.get("experience"), str)
        or not all(finite(decision.get(k)) for k in required)
    ):
        return False
    updates = data.get("learning", [])
    return (
        finite(data["fear"])
        and finite(data.get("arousal"))
        and isinstance(updates, list)
        and all(map(valid_update, updates))
    )


def valid_actor_data(field, key, value):
    if not re.fullmatch(r"[1-9][0-9]{0,9}", key) or not observations.valid_index(int(key)):
        return False
    if field == "stages":
        return isinstance(value, str)
    if field == "combatNative":
        return isinstance(value, dict) and type(value.get("shotConeSeq", 0)) is int
    return valid_sample(value)


def snapshot(path, active):
    groups, issues, per_session = {}, Counter(), defaultdict(Counter)
    launch = None
    if not path.exists():
        return groups, issues, per_session
    with path.open("rb") as stream:
        remaining = os.fstat(stream.fileno()).st_size
        while remaining:
            line = stream.readline(remaining)
            remaining -= len(line)
            if not line.endswith(b"\n"):
                issues["incomplete live tail" if active else "truncated record"] += 1
                break
            try:
                row = json.loads(line, parse_constant=lambda _: None)
            except ValueError:
                issues["malformed record"] += 1
                continue
            if (
                not observations.valid_header(row)
                or not finite(row.get("gameSeconds"))
                or row["gameSeconds"] < 0
            ):
                key = row.get("session") if isinstance(row, dict) else None
                scope = per_session[key] if observations.valid_session(key) else issues
                scope["malformed record"] += 1
                continue
            session = row["session"]
            archetype = row.get("nativeArchetype")
            if archetype is not None and not isinstance(archetype, dict):
                per_session[session]["malformed record"] += 1
                del row["nativeArchetype"]
            for field in ("diagnostic", "stages", "combatNative"):
                values = row.get(field)
                if values is None:
                    continue
                if not isinstance(values, dict) or any(
                    not valid_actor_data(field, key, value) for key, value in values.items()
                ):
                    per_session[session]["malformed record"] += 1
                    del row[field]
            model = row.get("model")
            if model is not None and (
                not valid_sample(model)
                or not observations.valid_index(row.get("modelActor", row.get("id")))
                or row["event"] == "socialSignal"
                and model.get("decision")
                and (
                    not isinstance(row.get("expression"), str)
                    or row["expression"] not in SOCIAL
                    or not finite(model.get("distress"))
                )
            ):
                per_session[session]["malformed record"] += 1
                del row["model"]
            prior = row.get("ownerPrediction")
            if prior is not None and (
                not valid_update(prior)
                or "issued" not in prior
                or not observations.valid_index(prior.get("id"))
            ):
                per_session[session]["malformed record"] += 1
                del row["ownerPrediction"]
            run = session.rsplit("-", 1)[0]
            if run != launch:
                if launch is not None and "malformed record" in issues:
                    issues["earlier launches malformed record"] += issues.pop("malformed record")
                groups.clear()
                launch = run
            group = groups.setdefault(session, [])
            if group and row["seq"] <= group[-1]["seq"]:
                per_session[session]["duplicate or unordered"] += 1
                continue
            if group and row["gameSeconds"] < group[-1]["gameSeconds"]:
                per_session[session]["clock reversal"] += 1
                continue
            group.append(row)
    return groups, issues, per_session


def replay_metadata(folder, first, last, active):
    if not first or not last:
        return []
    demos = folder.parent.parent.parent / "ReadyOrNot/Saved/Demos"
    result = []
    for path in demos.glob("*.replay"):
        match = re.search(r"\[(\d{4}\.\d\d\.\d\d-\d\d\.\d\d\.\d\d)\]", path.name)
        if not match:
            continue
        try:
            start = datetime.strptime(match[1], "%Y.%m.%d-%H.%M.%S").timestamp()
            if start < first - 3 or start > last + 8:
                continue
            with path.open("rb") as file:
                package = re.search(rb"/Game/ReadyOrNot/Level/[\w/]+", file.read(4096))
            mission = resolve(package[0].decode()) if package else None
            end = path.stat().st_mtime
            result.append(
                dict(
                    start=utc(start),
                    lastWrite=utc(end),
                    mission=mission.title if mission else None,
                    secondsBeyondTrace=max(0, round(end - last)),
                    live=active,
                )
            )
        except (OSError, ValueError):
            continue
    return sorted(result, key=lambda r: r["start"])


def crash_metadata(folder, health, last):
    started = health.get("started")
    if not started:
        return
    crashes = folder.parent.parent.parent / "ReadyOrNot/Saved/Crashes"
    for path in crashes.glob("*/CrashContext.runtime-xml"):
        try:
            end = path.stat().st_mtime
            if end < max(started, last or 0, health["updated"]) - 1:
                continue
            info = ElementTree.parse(path).find("RuntimeProperties")
            if (
                info is None
                or info.findtext("GameName") != "UE-ReadyOrNot"
                or info.findtext("CrashType") != "Crash"
            ):
                continue
            if health.get("pid") and info.findtext("ProcessId") != str(health["pid"]):
                continue
            seconds = int(info.findtext("SecondsSinceStart", ""))
            # Launch time distinguishes sessions without a PID
            if abs(end - seconds - started) > (30 if health.get("pid") else 5):
                continue
            code = re.search(r"\bEXCEPTION_[A-Z_]+\b", info.findtext("ErrorMessage") or "")
            return dict(
                utc=utc(end), secondsSinceStart=seconds, exception=code[0] if code else None
            )
        except (OSError, ValueError, ElementTree.ParseError):
            continue


def read_health(path):
    def valid_time(value):
        return finite(value) and (value == 0 or value > 0 and utc(value) is not None)

    data = json.loads(path.read_bytes())
    if (
        not isinstance(data, dict)
        or not valid_time(data.get("updated"))
        or not valid_time(data.get("started", 0))
        or ("session" in data and not observations.valid_session(data["session"]))
    ):
        raise ValueError("Invalid health session")
    stages = data.get("stages", {})
    if not isinstance(stages, dict) or any(
        not isinstance(stage, dict)
        or not valid_time(stage.get("last"))
        or type(stage.get("count")) is not int
        or stage["count"] < 0
        for stage in stages.values()
    ):
        raise ValueError("Invalid health stages")
    transitions = data.get("transitions", [])
    if not isinstance(transitions, list) or any(
        not isinstance(item, dict)
        or not valid_time(item.get("time"))
        or not isinstance(item.get("event"), str)
        or not isinstance(item.get("detail"), str)
        for item in transitions
    ):
        raise ValueError("Invalid health transitions")
    if data.get("moraleHooks") and (
        not isinstance(data["moraleHooks"], dict)
        or not isinstance(data.get("moraleLifecycle"), list)
        or type(data.get("moraleDiscarded")) is not int
    ):
        raise ValueError("Invalid morale history")
    return data


def health_snapshot(folder, groups, active):
    path = folder / "health.json"
    if not path.is_file():
        return {}
    try:
        data = read_health(path)
    except (OSError, OverflowError, ValueError):
        return {"warnings": ["unreadable health snapshot"]}
    stages = data.get("stages", {})
    latest = next(reversed(groups), None)
    first = observations.timestamp(next(iter(groups.values()))[0].get("utc")) if groups else None
    if latest and not data.get("session"):
        last = observations.timestamp(groups[latest][-1].get("utc")) or first
        if last and data.get("started", 0) > last:
            groups.clear()
    if first and data["updated"] < first:
        return {}
    if (
        latest
        and data.get("session")
        and latest.rsplit("-", 1)[0] != data["session"].rsplit("-", 1)[0]
    ):
        if data.get("started", 0) > (first or 0):
            groups.clear()
        else:
            return {}
    warnings = data["warnings"] = []
    now = time.time() if active else data["updated"]
    for stage in stages.values():
        stage["ageSeconds"] = max(0, round(now - stage["last"]))
    if active and now - data["updated"] > 8:
        warnings.append("native health heartbeat stopped")
    if active and data.get("state") not in ("loading", "paused", "shutdown"):
        if stages.get("poll", {}).get("ageSeconds", 99) > 8:
            warnings.append("poll callback silent")
        if data.get("state") == "valid" and data.get("actors"):
            for key in ("scanned", "submitted", "evaluations", "ticks", "accepted", "writes"):
                if stages.get(key, {}).get("ageSeconds", 99) > 8:
                    warnings.append(key + " stalled with actors")
    for name in ("writeFailure", "healthFailure", "rejectedSubmission", "dropped", "scanError"):
        if name in stages:
            warnings.append(f"{name} {stages[name]['count']} {stages[name].get('detail', '')}")
    return data


def highlights(result):
    memory = result.get("memory", {}).get("decisions", [])
    updates = result.get("learning", {}).get("updates", [])
    offline = result.get("offline", {})
    differences = offline.get("differences", [])
    linked = offline.get("learningLinkedEdits", [])
    people = result["characters"]
    ranks = Counter()
    example, first, last = {}, {}, {}
    for decision in memory:
        key = decision["id"]
        ranks[key] += 1
        if key not in example or decision["recalled"] and not example[key]["recalled"]:
            example[key] = decision
        pair = key, decision["experience"]
        first.setdefault(pair, decision["hesitation"])
        last[pair] = decision["hesitation"]
    for key, p in people.items():
        if key in ranks:
            ranks[key] += p["recalls"] + p["updates"] + 2 * len(p["effects"])
    # Location alone can change replay results
    for key in {diff["id"] for diff in differences} & ranks.keys():
        ranks[key] += 1
    examples = []
    edits = {}
    for item in linked:
        edits.setdefault(item["id"], item)
    for key in sorted(ranks, key=lambda k: (k not in edits, -ranks[k], k))[:5]:
        p = people[key]
        e = example[key]
        role = (
            f"SWAT ({p.get('officerKind', 'unclassified')})"
            if p["role"] == "swat"
            else p["role"].title()
        )
        line = f"{role} #{key} experienced {e['experience']}."
        line += (
            " Its appraisal drew on a prior experience of the same kind."
            if e["recalled"]
            else " No recall was recorded."
        )
        edit = edits.get(key)
        update = next(
            (u for u in updates if u["id"] == key and (not edit or u["seq"] == edit["evidence"])),
            None,
        )
        if update:
            line += f" Its estimate for {update['target']} went from {update['prediction']:.0%} to {update['posterior']:.0%}."
        else:
            line += " No expectation update could be paired with a forecast."
        pair = key, e["experience"]
        if abs(first[pair] - last[pair]) >= 0.01:
            line += (
                " Across those events, modeled hesitation went from "
                f"{first[pair]:.2f} to {last[pair]:.2f}."
            )
        if edit:
            a, b = edit["BC"]
            unit = "%" if edit["field"] in RESPONSE_FIELDS else ""
            label = {
                "CallForHelpCoolDownDuration": "help cooldown",
                "RequiredTimeTrackingTarget": "target tracking time",
                "FocusTurnSpeed": "focus turn speed",
                "TurnDegreesPerSecond": "turn speed",
                "LastKnownTrackingTime": "last known position tracking time",
            }.get(edit["field"], edit["channel"])
            line += f" Offline B/C changed the {label} proposal from {a:g}{unit} to {b:g}{unit}."
            line += f" The game confirmed the {edit['field']} change"
            if finite(edit["original"]) and finite(edit["requested"]):
                line += f" from a baseline of {edit['original']:.4g} to {edit['requested']:.4g}"
            line += "."
            if edit["persisted"]:
                line += " A later sample confirmed it held."
            if edit["end"] == "restored":
                line += " The original value was restored."
            examples.append(line)
            continue
        diff = next((d for d in differences if d["id"] == key and d["seq"] >= e["seq"]), None)
        if diff:
            pair = "BC" if diff["BC"] else "AB"
            kind, (a, b) = next(iter(diff[pair].items()))
            line += f" Offline {pair[0]}/{pair[1]} changed {kind} from {a:g} to {b:g}."
        else:
            line += " No later matched proposal difference was measured."
        line += (
            " Across the session, game readback confirmed "
            + ", ".join(sorted({v["field"] for v in p["effects"]}))
            + "."
            if p["effects"]
            else " No confirmed game edit."
        )
        examples.append(line)
    return examples


def describe(rows):
    mission = next((m.title for r in rows if (m := resolve(r.get("world")))), None)
    return dict(
        session=rows[0]["session"],
        mission=mission,
        firstUtc=rows[0].get("utc"),
        lastUtc=rows[-1].get("utc"),
        sessionMode=next((r["sessionMode"] for r in rows if r.get("sessionMode")), None),
        world=next((r["world"] for r in rows if r.get("world")), None),
        duration=rows[-1]["gameSeconds"] - rows[0]["gameSeconds"],
        characters=len(
            {
                r.get("id")
                for r in rows
                if r["event"] == "character"
                and r.get("role") in ROLES
                and observations.valid_index(r.get("id"))
            }
        ),
        events=len(rows),
        lastSeq=rows[-1]["seq"],
        lastEvent=rows[-1]["event"],
    )


def recording_gaps(groups, demos, last, active, health):
    gaps = []
    for group in groups.values():
        if group[0]["seq"] > 1:
            gaps.append(
                dict(session=group[0]["session"], missing=group[0]["seq"] - 1, seconds=None)
            )
        for a, b in pairwise(group):
            delta = b["gameSeconds"] - a["gameSeconds"]
            missing = b["seq"] - a["seq"] - 1
            if missing or delta > 6:
                gaps.append(
                    dict(session=b["session"], seq=b["seq"], seconds=delta, missing=missing)
                )
    if demos and demos[-1]["secondsBeyondTrace"] > 8:
        gaps.append(
            dict(after=utc(last), seconds=demos[-1]["secondsBeyondTrace"], source="game replay")
        )
    if (
        active
        and last
        and time.time() - last > 8
        and health.get("state") not in ("loading", "unavailable", "paused")
    ):
        gaps.append(dict(after=utc(last), seconds=round(time.time() - last), source="live silence"))
    return gaps


def analyze_recording(folder, active, show_preferences):
    groups, issues, per_session = snapshot(folder / "human-factor.jsonl", active)
    health = health_snapshot(folder, groups, active)
    timeline = [describe(rows) for rows in groups.values()]
    first = observations.timestamp(timeline[0]["firstUtc"]) if timeline else None
    last = observations.timestamp(timeline[-1]["lastUtc"]) if timeline else None
    demos = replay_metadata(folder, first, last, active)
    crash = None if active else crash_metadata(folder, health, last)
    # Missions can end before any actors appear
    chosen = next((s for s in reversed(timeline) if s["mission"]), None)
    if not chosen:
        chosen = next(
            (s for s in reversed(timeline) if s["characters"]), timeline[-1] if timeline else {}
        )
    chosen = chosen.copy()
    session = chosen.get("session")
    rows = groups.get(session, [])
    for item in timeline:
        item["issues"] = per_session[item["session"]]
    issues.update(per_session[session])
    latest = session == next(reversed(groups), None)
    gaps = recording_gaps(groups, demos, last, active, health)
    stages = {name: utc(stage["last"]) for name, stage in health.get("stages", {}).items()}
    choices = []
    for row in chain.from_iterable(groups.values()):
        if row["event"] in ("shadowTick", "frameReceived", "character"):
            stages[row["event"]] = row.get("utc")
        elif row["event"] in ("commandChoice", "adminChoice"):
            choices.append(row)
    del groups

    validation, native = Metrics(), Behavior({}, index_sources=False)
    read_native(rows, "adaptive", native, validation)
    issues.update(validation.errors)
    if validation.errors["invalid native observation"]:
        rows = list(filter(valid_observation, rows))
    routes = navigation(rows, native.admin, validation)
    first_actor = None
    unavailable, restoration, modes = Counter(), Counter(), Counter()
    runtime_errors = []
    for row in rows:
        event = row["event"]
        if event == "character" and first_actor is None:
            first_actor = row
        elif event == "actionObservationUnavailable":
            unavailable[row.get("reason", "unspecified")] += 1
        elif event in ("responseEnd", "restoration"):
            restoration[row.get("result", "unknown")] += 1
        elif event == "shadowTick":
            modes[row.get("mode", "unknown")] += 1
        elif event == "runtimeError":
            runtime_errors.append(row)
    result = dict(
        schema=1,
        live=active,
        **chosen,
        sessions=timeline,
        gameReplays=demos,
        lastObservation=utc(last),
        health=health,
        crash=crash,
        registrationOnly=bool(rows and first_actor is rows[-1]),
        gaps=gaps,
        issues=issues,
        counts=validation.counts,
        unavailableActions=unavailable,
        restoration=restoration,
        timing=validation.summary(),
        navigation=routes,
        gameplay=effects(rows, native),
        opportunities=native.opportunities,
        outcomes=native.effects,
        modes=modes,
        runtimeErrors=runtime_errors,
    )
    result.update(research(rows, native, issues))
    result["combat"] = combat_psychology(rows, native)
    result["lastStages"] = stages
    result["observedEdits"] = [
        dict(
            id=actor,
            proposal=seq,
            field=field,
            persisted=(session, actor, seq, field) in native.held,
        )
        for session, actor, seq, field in sorted(native.confirmed_edits)
    ]
    missing = sum(g.get("missing", 0) for g in gaps if g.get("session") == session)
    result["coverage"] = dict(
        sequenceFraction=len(rows) / (len(rows) + missing) if rows else None,
        wallSeconds=last - first if last and first else None,
        recordedSeconds=sum(s["duration"] for s in timeline),
        recordedEvents=sum(s["events"] for s in timeline),
    )
    if chosen.get("characters"):
        try:
            result["offline"] = reconstruct(rows)
        except (ValueError, TypeError, KeyError, IndexError, ArithmeticError) as error:
            result["offline"] = {"unavailable": str(error)}
        if "differences" in result["offline"]:
            result["offline"]["learningLinkedEdits"] = linked_edits(
                rows,
                native,
                result["offline"]["differences"],
                result.get("learning", {}).get("updates", []),
            )
        result["highlights"] = highlights(result)
    offline = result.get("offline", {})
    compared = offline.get("matched") or offline.get("mismatched")
    checks = dict(
        integrity=bool(rows)
        and not any(
            issues[k]
            for k in (
                "truncated record",
                "malformed record",
                "clock reversal",
                "duplicate or unordered",
                "duplicate attempt",
                "invalid native observation",
            )
        ),
        continuity=bool(rows)
        and not any(g.get("session") == session or latest and g.get("source") for g in gaps),
        runtime=not (
            result["runtimeErrors"]
            or issues["shadow intervention"]
            or issues["cleanup"]
            or latest
            and crash
            or health.get("session", session) == session
            and health.get("warnings")
        ),
        replayAgreement=offline["mismatched"] == 0 if compared else None,
        sufficientEvidence=bool(compared and offline["actorTicks"] and not offline["missing"]),
    )
    result.update(checks=checks, valid=all(checks.values()))
    del rows, native, validation
    display_recording(result)
    result["preferenceReplay"] = preferences(choices, show_preferences)
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / "analysis.json"
    write(target, result, allow_nan=False)
    print("Analysis", target)
    return 0 if result["valid"] else 2
