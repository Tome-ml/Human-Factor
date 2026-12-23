import argparse
import json
from collections import Counter, defaultdict
from io import StringIO
from itertools import pairwise
from math import hypot
from pathlib import Path

from human_factor.data.psychology import EFFECTS
from semblance import Character, PreferenceLearner

from human_factor.reference import bridge, learning
from human_factor.reference import observations as obs
from human_factor.reference.engine import run
from human_factor.reference.preferences import (
    PRIORITIES,
    STYLES,
    TEAMS,
    score_priority,
    score_stack,
    show_team,
)
from human_factor.reference.session import Session


def recorded(paths):
    sessions = {}
    duplicates = 0
    for path in paths:
        with path.open(encoding="utf-8-sig") as source:
            for line in source:
                if not line.strip():
                    continue
                row = json.loads(line)
                if not obs.valid_header(row):
                    raise ValueError(f"Invalid replay observation in {path.name}")
                events = sessions.setdefault(row["session"], {})
                seq = row["seq"]
                if seq in events:
                    if events[seq] != row:
                        raise ValueError(f"Conflicting records for {row['session']} sequence {seq}")
                    duplicates += 1
                events[seq] = row
    print("Distinct observations", sum(map(len, sessions.values())), "Duplicates", duplicates)

    # Files can record player decisions out of order
    def start(world):
        events = sessions[world]
        first = obs.timestamp(events[min(events)].get("utc"))
        return first if first is not None else float("inf"), tuple(map(int, world.split("-")))

    for world in sorted(sessions, key=start):
        events = sessions[world]
        for seq in sorted(events):
            yield events[seq]
            if events[seq]["event"] == "shadowTick":
                yield None
        yield None


def trajectory(values):
    valid = [v for v in values if obs.reading(v)]
    if not valid:
        return "unavailable"
    first, last = (f"{v:.3f}" if obs.reading(v) else "?" for v in (values[0], values[-1]))
    return f"{first} -> {last} [{min(valid):.3f}, {max(valid):.3f}]"


def native_interval(start, samples):
    if not samples:
        return
    print(f"  native samples after #{start['seq']} through #{samples[-1]['seq']}")
    for field in obs.native_fields(start):
        values = [start.get(field)] + [row.get(field) for row in samples]
        pairs = []
        for before, row in zip(values, samples):
            if field == "morale" and "moraleProposalSeq" in row:
                continue
            if field == "stress" and "adjustmentSeq" in row:
                before = row.get("postAdjustmentStress")
            if obs.reading(before) and obs.reading(row.get(field)):
                pairs.append((before, row[field]))
        changes = sum(a != b for a, b in pairs)
        flag = "CHANGING" if changes else "no observed change" if pairs else "unavailable"
        print(f"    {field}: {flag}, {changes}/{len(pairs)} comparable steps, {trajectory(values)}")


def report(session, actor, rows, totals):
    observations = []
    samples = []
    histories = []
    gaps = Counter()
    buckets = defaultdict(list)
    mapped = {}
    intervals = []
    approximate = 0
    clock = obs.ObservationClock()
    previous_seq = None
    for row in rows:
        if previous_seq is not None and row["seq"] <= previous_seq:
            gaps["duplicate sequence skipped"] += 1
            continue
        previous_seq = row["seq"]
        event = row["event"]
        if event == "lost":
            gaps["lost contact"] += 1
            continue
        observed = clock.read(row)
        if observed is None:
            gaps["observation time"] += 1
            continue
        row = dict(row, observed=observed)
        if event != "moraleHistory":
            samples.append(row)
            if intervals:
                intervals[-1].append(row)
            for field in obs.native_fields(row):
                if not obs.reading(row.get(field)):
                    gaps[field] += 1
            continue

        if row.get("role") == "swat":
            continue
        histories.append(row)
        buckets[observed].append(row)
        key = row.get("kind"), row.get("reasonKey")
        if key not in EFFECTS:
            continue
        experience = obs.translate(row, observed)
        if experience is None or (
            observations and experience.time_seconds < observations[-1].time_seconds
        ):
            gaps["unusable event time"] += 1
            continue
        approximate += obs.timestamp(row.get("eventTime")) is None
        mapped[row["seq"]] = len(observations)
        observations.append(experience)
        intervals.append([])

    role = rows[0].get("role") or "unknown"
    print(
        f"\n{session} / {actor} ({role})  replayed {len(mapped)}/{len(histories)} history rows, approximate {approximate}"
    )
    times = [row["observed"] for row in samples]
    longest = max((b - a for a, b in pairwise(times)), default=None)
    spacing = f"{longest:g}s" if longest is not None else "unknown"
    print(
        f"  {len(samples)} state rows, longest interval between records {spacing}, gaps {dict(gaps)}"
    )
    for field in obs.native_fields(rows[0]):
        print(f"  recorded {field} {trajectory([row.get(field) for row in samples])}")
    for row in samples:
        if role != "swat" and "moraleProposalSeq" in row:
            print(
                f"  morale adjustment from proposal #{row['moraleProposalSeq']} before #{row['seq']}"
            )
        if "adjustmentSeq" in row:
            print(
                f"  stress adjustment #{row['adjustmentSeq']} ({row['stressSource']}) before #{row['seq']}"
            )
    for row in histories:
        if row["seq"] not in mapped:
            status = (
                "unmapped" if (row.get("kind"), row.get("reasonKey")) not in EFFECTS else "skipped"
            )
            print(
                f"  {status} #{row['seq']} {row.get('utc')} {row.get('kind')}/{row.get('reasonKey')}"
            )

    clusters = []
    for group in buckets.values():
        if len(group) > 1:
            labels = [f"#{r['seq']} {r.get('reasonKey')}" for r in group]
            print(f"  same observation time {group[0]['observed']}: {', '.join(labels)}")
            indices = [mapped[r["seq"]] for r in group if r["seq"] in mapped]
            if len(indices) > 1:
                clusters.append(indices)
    if not observations:
        return

    inputs = [row for row in histories if row["seq"] in mapped]
    for start, interval in zip(inputs, intervals):
        native_interval(start, interval)

    last = observations[-1].time_seconds
    end = intervals[-1][-1]["observed"] if intervals[-1] else None
    later = end is not None and end > last
    elapsed = f"{end - last:g}s" if later else "no later timed state"
    print(f"  elapsed since last mapped experience to last state: {elapsed}")
    for name, personality in obs.PROFILES.items():
        character = Character(f"{session}/{actor}", personality)
        states = []
        counts = Counter(events=len(observations))
        for event in observations:
            before = character.emotion_at(event.time_seconds)
            state = character.observe(event)
            states.append(state)
            for field, limit in obs.LIMITS:
                if getattr(state, field) == limit:
                    counts[field, limit] += 1
                    if getattr(before, field) != limit:
                        counts[field, limit, "new"] += 1
        peak = max(hypot(s.valence, s.arousal) for s in states)
        totals[name].update(counts)
        print(f"  {name} peak distance {peak:.3f}, {bounds(counts)}")
        for indices in clusters:
            steps = [
                f"#{inputs[j]['seq']} ({states[j].valence:.3f}, {states[j].arousal:.3f})"
                for j in indices
            ]
            print("    " + " -> ".join(steps))
        if later:
            final = character.emotion_at(end)
            print(
                f"    modeled decay ({states[-1].valence:.3f}, {states[-1].arousal:.3f})"
                f" -> ({final.valence:.3f}, {final.arousal:.3f})"
            )


def bounds(counts):
    hits = [
        f"{field}={limit} {counts[field, limit]}/{counts['events']} ({counts[field, limit, 'new']} new)"
        for field, limit in obs.LIMITS
        if counts[field, limit]
    ]
    return ", ".join(hits) or f"no bounds reached over {counts['events']} inputs"


def history(argv):
    parser = argparse.ArgumentParser(
        prog="human-factor history",
        description="Replay Human Factor JSONL with local Semblance profiles.",
    )
    parser.add_argument("file", type=Path)
    parser.add_argument("--session")
    parser.add_argument("--id", type=int)
    args = parser.parse_args(argv)
    groups = defaultdict(list)
    skipped = 0
    with args.file.open(encoding="utf-8-sig") as stream:
        for line in stream:
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                skipped += 1
                continue
            if not isinstance(row, dict) or row.get("event") not in (
                "character",
                "change",
                "moraleHistory",
                "lost",
            ):
                continue
            session, actor = row.get("session"), row.get("id")
            if (
                not isinstance(session, str)
                or not session
                or type(actor) is not int
                or type(row.get("seq")) is not int
            ):
                skipped += 1
                continue
            if args.session is not None and args.session != session:
                continue
            if args.id is not None and args.id != actor:
                continue
            groups[session, actor].append(row)

    print(f"{len(groups)} character records, {skipped} malformed or unidentified rows skipped")
    print("Native first -> last [min, max]. Record spacing does not establish missed polls.")
    print("Semblance (valence, arousal), post-input bounds and peak distance from neutral.")
    print(
        "History keys can miss repeated stimuli. Modeled decay assumes no further inputs; recovery is unverified."
    )
    totals = defaultdict(Counter)
    for (session, actor), rows in groups.items():
        lifetime = []
        for row in sorted(rows, key=lambda row: row["seq"]):
            lifetime.append(row)
            if row["event"] == "lost":
                report(session, actor, lifetime, totals)
                lifetime = []
        if lifetime:
            report(session, actor, lifetime, totals)
    for name, counts in totals.items():
        print(f"Overall {name} {bounds(counts)}")


def replay(args, parser):
    if not all(p.is_file() for p in [args.file, *args.merge]) or args.output.exists():
        parser.error("Replay requires input files and a new output directory")
    capture = recorded([args.file, *args.merge])
    try:
        first = next(capture, None)
    except ValueError as error:
        parser.error(str(error))
    from itertools import chain

    args.output.mkdir(parents=True)
    run(
        args.output / "human-factor.jsonl",
        args.profiles,
        "0000000000000000",
        args.retention,
        stream=chain([first], capture),
        seed=args.seed,
    )


def frame_values(frame):
    lines = frame.splitlines()
    first = lines[0].split()
    out = {}
    if len(first) == 11:
        out.update(
            zip(("stress", "face", "blend", "duration", "cooperation"), map(float, first[6:]))
        )
    for line in lines[1:]:
        tag, _, *parts = line.split()
        if tag == "M":
            out["pace" if parts[0] == "swat" else "cower"] = float(
                parts[2] if parts[0] == "swat" else parts[-1]
            )
        elif tag in ("H", "R", "K", "J"):
            fields = {
                "H": ("hesitationMs", "help", "orientation"),
                "R": ("turn", "settle", "tracking"),
                "K": ("turn", "settle", "tracking", "cone"),
                "J": obs.DUTIES,
            }[tag]
            out.update(zip(fields, map(float, parts[-len(fields) :])))
            if out.get("cone") == -1:
                del out["cone"]
    return out


def differences(a, b):
    thresholds = dict(stress=0.05, blend=0.05, duration=0.05, cooperation=0.05, hesitationMs=50)
    return {k: [a[k], b[k]] for k in a if k in b and abs(a[k] - b[k]) >= thresholds.get(k, 1)}


def reconstruct(rows):
    states = [Session(tuple(obs.PROFILES)) for _ in range(3)]
    result = dict(
        matched=0,
        mismatched=0,
        missing=0,
        compared=0,
        actorTicks=0,
        calculated=Counter(),
        differences=[],
        rejections=Counter(),
        performance=dict(compared=0, AB=0, BC=0, coneAB=0, coneBC=0),
    )
    for row in rows:
        frames = []
        if row.get("event") == "shadowTick":
            row = obs.index_tick(row)
        for i, state in enumerate(states):
            model = {}
            frames.append(model)
            if not state.accept(row):
                continue
            event = (
                learning.work_outcome(state, row, StringIO())
                if row["event"].startswith("admin")
                else row
            )
            if not event:
                continue
            actors, source = state.targets(event)
            for actor in actors:
                mind = state.actors[actor]
                mind.recall, mind.character.learning = i > 0, i == 2
                _, decision, update = mind.process(event, state.clock.now, actor, source)
                if i == 2 and update and update.get("rejection"):
                    result["rejections"][update["rejection"]] += 1
                if decision or row["event"] == "shadowTick" or row.get("model"):
                    model[actor] = bridge.frame(mind, actor, state.clock.now)
        if row["event"] == "shadowTick":
            result["actorTicks"] += len(frames[2])
            samples = {int(k): v for k, v in (row.get("diagnostic") or {}).items()}
            result["missing"] += len(frames[2].keys() - samples.keys())
        elif row.get("model") is not None:
            samples = {row.get("modelActor", row.get("id")): row["model"]}
        else:
            continue
        for actor, sample in samples.items():
            proposal = frames[2].get(actor)
            if not isinstance(sample, dict) or not sample.get("proposal"):
                result["missing"] += 1
                continue
            if not proposal:
                result["mismatched"] += 1
                continue
            # Older K records omit the final cone value
            legacy = "\nK " in proposal and sample["proposal"] == proposal.rsplit(" ", 1)[0]
            if sample["proposal"] != proposal and not legacy:
                result["mismatched"] += 1
                continue
            result["matched"] += 1
            recorded = frame_values(sample["proposal"])
            result["calculated"].update(recorded.keys())
            if sample.get("eligible") is not True or any(actor not in f for f in frames):
                continue
            result["compared"] += 1
            a, b = frame_values(frames[0][actor]), frame_values(frames[1][actor])
            ab, bc = (
                differences(a, b),
                differences(b, frame_values(proposal) if legacy else recorded),
            )
            if legacy:
                ab.pop("cone", None)
                bc.pop("cone", None)
            if "\nK " in sample["proposal"]:
                effects = result["performance"]
                effects["compared"] += 1
                for name, delta in (("AB", ab), ("BC", bc)):
                    effects[name] += bool(delta.keys() & {"turn", "settle", "tracking"})
                    effects["cone" + name] += "cone" in delta
            if ab or bc:
                result["differences"].append(dict(seq=row["seq"], id=actor, AB=ab, BC=bc))
    return result


def preferences(rows, display):
    stacks = PreferenceLearner(STYLES, retention=1.0)
    duties = PreferenceLearner(PRIORITIES, retention=learning.RETENTION)
    recent, choices = {}, []
    for row in rows:
        if row["event"] == "commandChoice":
            choice = score_stack(row, stacks, recent)
        elif row["event"] == "adminChoice":
            choice = score_priority(row, duties)
        else:
            continue
        if choice:
            choices.append(choice)
    if display:
        print("\nSWAT PREFERENCES   Reconstructed from this launch")
        print("Team   Next     P     N   Last  Evidence")
        for team in TEAMS:
            show_team(team, stacks, recent)
    return choices
