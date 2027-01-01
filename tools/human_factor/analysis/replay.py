import argparse
import json
from collections import Counter, defaultdict
from itertools import chain, pairwise
from math import hypot
from pathlib import Path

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
    sessions = defaultdict(dict)
    duplicates = 0
    for path in paths:
        with path.open(encoding="utf-8-sig") as source:
            for line in source:
                if not line.strip():
                    continue
                row = json.loads(line)
                if not obs.valid_header(row):
                    raise ValueError(f"Invalid replay observation in {path.name}")
                events = sessions[row["session"]]
                seq = row["seq"]
                if seq in events:
                    if events[seq] != row:
                        raise ValueError(f"Conflicting records for {row['session']} sequence {seq}")
                    duplicates += 1
                events[seq] = row
    print("Distinct observations", sum(map(len, sessions.values())), "Duplicates", duplicates)

    def start(world):
        events = sessions[world]
        first = obs.timestamp(events[min(events)].get("utc"))
        return first if first is not None else float("inf"), tuple(map(int, world.split("-")))

    for world in sorted(sessions, key=start):
        events = sessions.pop(world)
        for seq in sorted(events):
            row = events.pop(seq)
            yield row
            if row["event"] == "shadowTick":
                yield None
        yield None


def trajectory(values):
    low = high = None
    for i, value in enumerate(values):
        if i == 0:
            first = value
        if obs.reading(value):
            if low is None or value < low:
                low = value
            if high is None or value > high:
                high = value
    if low is None:
        return "unavailable"
    start, end = (f"{v:.3f}" if obs.reading(v) else "?" for v in (first, value))
    return f"{start} -> {end} [{low:.3f}, {high:.3f}]"


def native_interval(start, samples):
    if not samples:
        return
    print(f"  native samples after #{start['seq']} through #{samples[-1]['seq']}")
    for field in obs.native_fields(start):
        changes = steps = 0
        for prior, row in pairwise(chain((start,), samples)):
            if field == "morale" and "moraleProposalSeq" in row:
                continue
            before = prior.get(field)
            if field == "stress" and "adjustmentSeq" in row:
                before = row.get("postAdjustmentStress")
            if obs.reading(before) and obs.reading(row.get(field)):
                steps += 1
                changes += before != row[field]
        flag = "CHANGING" if changes else "no observed change" if steps else "unavailable"
        values = trajectory(row.get(field) for row in chain((start,), samples))
        print(f"    {field}: {flag}, {changes}/{steps} comparable steps, {values}")


def report(session, actor, rows, totals):
    observations = []
    samples = []
    ignored = []
    gaps = Counter()
    buckets = defaultdict(list)
    mapped = {}
    intervals = []
    approximate = 0
    clock = obs.ObservationClock()
    previous_seq = last_sample = longest = None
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
        if event != "moraleHistory":
            if last_sample is not None:
                gap = observed - last_sample
                if longest is None or gap > longest:
                    longest = gap
            last_sample = observed
            samples.append(row)
            if intervals:
                intervals[-1][1].append(row)
            for field in obs.native_fields(row):
                if not obs.reading(row.get(field)):
                    gaps[field] += 1
            continue

        if row.get("role") == "swat":
            continue
        buckets[observed].append(row)
        experience = obs.translate(row, observed)
        if experience is None:
            ignored.append((row, "unmapped"))
            continue
        if observations and experience.time_seconds < observations[-1].time_seconds:
            ignored.append((row, "skipped"))
            gaps["unusable event time"] += 1
            continue
        approximate += obs.timestamp(row.get("eventTime")) is None
        mapped[row["seq"]] = len(observations)
        observations.append(experience)
        intervals.append((row, []))

    role = rows[0].get("role") or "unknown"
    total = len(mapped) + len(ignored)
    print(
        f"\n{session} / {actor} ({role})  replayed {len(mapped)}/{total} history rows, "
        f"approximate {approximate}"
    )
    spacing = f"{longest:g}s" if longest is not None else "unknown"
    print(
        f"  {len(samples)} state rows, longest interval between records {spacing}, gaps {dict(gaps)}"
    )
    for field in obs.native_fields(rows[0]):
        print(f"  recorded {field} {trajectory(row.get(field) for row in samples)}")
    for row in samples:
        if role != "swat" and "moraleProposalSeq" in row:
            print(
                f"  morale adjustment from proposal #{row['moraleProposalSeq']} before #{row['seq']}"
            )
        if "adjustmentSeq" in row:
            print(
                f"  stress adjustment #{row['adjustmentSeq']} "
                f"({row.get('stressSource', 'unknown')}) before #{row['seq']}"
            )
    for row, status in ignored:
        print(f"  {status} #{row['seq']} {row.get('utc')} {row.get('kind')}/{row.get('reasonKey')}")

    clusters = []
    for observed, group in buckets.items():
        if len(group) > 1:
            labels = [f"#{r['seq']} {r.get('reasonKey')}" for r in group]
            print(f"  same observation time {observed}: {', '.join(labels)}")
            indices = [mapped[r["seq"]] for r in group if r["seq"] in mapped]
            if len(indices) > 1:
                clusters.append(indices)
    if not observations:
        return

    for start, interval in intervals:
        native_interval(start, interval)

    last = observations[-1].time_seconds
    end = last_sample if intervals[-1][1] else None
    later = end is not None and end > last
    elapsed = f"{end - last:g}s" if later else "no later timed state"
    print(f"  elapsed since last mapped experience to last state: {elapsed}")
    clustered = set(chain.from_iterable(clusters))
    for name, personality in obs.PROFILES.items():
        character = Character(f"{session}/{actor}", personality)
        states = {}
        peak = 0.0
        counts = Counter(events=len(observations))
        for i, event in enumerate(observations):
            before = character.emotion_at(event.time_seconds)
            state = character.observe(event)
            peak = max(peak, hypot(state.valence, state.arousal))
            if i in clustered:
                states[i] = state
            for field, limit in obs.LIMITS:
                if getattr(state, field) == limit:
                    counts[field, limit] += 1
                    if getattr(before, field) != limit:
                        counts[field, limit, "new"] += 1
        totals[name].update(counts)
        print(f"  {name} peak distance {peak:.3f}, {bounds(counts)}")
        for indices in clusters:
            steps = [
                f"#{intervals[j][0]['seq']} ({states[j].valence:.3f}, {states[j].arousal:.3f})"
                for j in indices
            ]
            print("    " + " -> ".join(steps))
        if later:
            final = character.emotion_at(end)
            print(
                f"    modeled decay ({state.valence:.3f}, {state.arousal:.3f})"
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
            for field in ("diagnostic", "model", "nativeArchetype"):
                row.pop(field, None)
            groups[session, actor].append(row)

    print(f"{len(groups)} character records, {skipped} malformed or unidentified rows skipped")
    print("Native first -> last [min, max]. Record spacing does not establish missed polls.")
    print("Semblance (valence, arousal), post-input bounds and peak distance from neutral.")
    print(
        "History keys can miss repeated stimuli. Modeled decay assumes no further inputs; recovery is unverified."
    )
    totals = defaultdict(Counter)
    for session, actor in list(groups):
        rows = groups.pop((session, actor))
        rows.sort(key=lambda row: row["seq"])
        lifetime = []
        for row in rows:
            lifetime.append(row)
            if row["event"] == "lost":
                report(session, actor, lifetime, totals)
                lifetime = []
        if lifetime:
            report(session, actor, lifetime, totals)
    for name, counts in totals.items():
        print(f"Overall {name} {bounds(counts)}")


def replay(args, parser):
    paths = [args.file, *args.merge]
    if not all(p.is_file() for p in paths) or args.output.exists():
        parser.error("Replay requires input files and a new output directory")
    capture = recorded(paths)
    try:
        first = next(capture, None)
    except ValueError as error:
        parser.error(str(error))

    args.output.mkdir(parents=True)
    run(
        args.output / "human-factor.jsonl",
        args.profiles,
        "0000000000000000",
        args.retention,
        stream=chain([first], capture),
        seed=args.seed,
    )


FRAME_FIELDS = {
    "H": ("hesitationMs", "help", "orientation"),
    "R": ("turn", "settle", "tracking"),
    "K": ("turn", "settle", "tracking", "cone"),
    "J": (*obs.DUTIES, "scout"),
}
THRESHOLDS = dict(stress=0.05, blend=0.05, duration=0.05, cooperation=0.05, hesitationMs=50)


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
            if parts[0] == "swat":
                out["pace"] = float(parts[2])
            else:
                out["cower"] = float(parts[-1])
        elif fields := FRAME_FIELDS.get(tag):
            out.update(zip(fields, map(float, parts[-len(fields) :])))
    if out.get("cone") == -1:
        del out["cone"]
    return out


def differences(a, b):
    return {
        k: [a[k], b[k]]
        for k in a
        if k in b and a[k] != b[k] and abs(a[k] - b[k]) >= THRESHOLDS.get(k, 0)
    }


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
        tick = row["event"] == "shadowTick"
        if tick:
            row = obs.index_tick(row)
        model = row.get("model")
        frames = [{}, {}, {}] if tick or model is not None else None
        for i, state in enumerate(states):
            if not state.accept(row):
                continue
            event = learning.work_outcome(state, row)
            if not event:
                continue
            actors, source = state.targets(event)
            for actor in actors:
                mind = state.actors[actor]
                mind.recall = i > 0 and bool(state.settings["memory"])
                mind.character.learning = i == 2 and bool(state.settings["learning"])
                _, _, update = mind.process(event, state.clock.now, actor, source, details=False)
                if i == 2 and update and update.get("rejection"):
                    result["rejections"][update["rejection"]] += 1
                if tick or model:
                    frames[i][actor] = bridge.frame(mind, actor, state.clock.now)
        if tick:
            result["actorTicks"] += len(frames[2])
            samples = {int(k): v for k, v in (row.get("diagnostic") or {}).items()}
            result["missing"] += len(frames[2].keys() - samples.keys())
        elif model is not None:
            samples = {row.get("modelActor", row.get("id")): model}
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
            first, second = frames[0][actor], frames[1][actor]
            b = recorded if second == sample["proposal"] else frame_values(second)
            ab = {} if first == second else differences(frame_values(first), b)
            bc = {} if b is recorded else differences(b, recorded)
            if legacy:
                ab.pop("cone", None)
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
    enabled = True
    for row in rows:
        if "gameplay" in row:
            enabled = row["gameplay"].get("enabled") and row["gameplay"].get("learning")
        if not enabled:
            continue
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
