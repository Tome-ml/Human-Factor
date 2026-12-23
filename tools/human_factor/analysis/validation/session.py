import hashlib
import json
import re
from collections import Counter, defaultdict
from pathlib import Path
from tempfile import NamedTemporaryFile
from uuid import uuid4

from human_factor.reference.observations import TICK_LISTS, valid_index

from .behavior import Behavior
from .learning import Learning
from .report import SCHEMA, Metrics, display, finite, report

LOGS = ("human-factor.jsonl", "semblance-shadow.jsonl")


def write(path, value, archive=False):
    with NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temp.write(json.dumps(value, indent=2).encode())
    source = Path(temp.name)
    try:
        if archive:
            path.hardlink_to(source)
        else:
            source.replace(path)
    finally:
        source.unlink(missing_ok=True)


def begin(win, home, audit, shadow, *, mode=None, adapter=None):
    session = home / "session.json"
    if session.exists():
        prior = json.loads(session.read_text(encoding="utf-8"))
        if prior.get("id") and not prior.get("finalized"):
            raise ValueError("Unfinished session. Close the game and run analyze --finalize first.")
    offsets = {}
    for name in LOGS:
        path = win / name
        if path.is_file():
            info = path.stat()
            offsets[name] = [info.st_ino, info.st_size]
    presets = {}
    for group in audit.get("assets", []):
        if "/ActionPresets/" not in group["path"]:
            continue
        name = Path(group["path"]).name
        for prop in group["properties"]:
            if "readback" not in prop:
                continue
            if prop["path"] in ("Action.Weight", "Action.CommitTime", "Action.Cooldown"):
                key = prop["path"].split(".")[1]
                presets.setdefault(name, {})[key[0].lower() + key[1:]] = prop["readback"]
            elif slot := re.match(r"Action\.Considerations\[(\d+)\]\.Weight", prop["path"]):
                presets.setdefault(name, {})["consideration." + slot[1]] = prop["readback"]
    run = dict(
        id=uuid4().hex,
        target=audit.get("target"),
        mode=mode,
        adapter=adapter,
        directory=str(win.resolve()),
        offsets=offsets,
        presets=presets,
        options=audit.get("options"),
        package=audit["sha256"],
        coverage=audit["summary"],
        build=audit["build"],
        requested="shadow" if shadow else "adaptive",
    )
    if adapter:
        run["installed"] = True
    write(session, run)


def rows(win, name, run, errors, positions, incremental):
    path = win / name
    if not path.is_file():
        run["ends"][name] = 0
        errors["missing " + name] += 1
        return
    inode, start = run["offsets"].get(name, (None, 0))
    info = path.stat()
    old_inode, cursor = positions.get(name, (inode, start))
    if (old_inode is not None and info.st_ino != old_inode) or info.st_size < max(start, cursor):
        errors["rotated " + name] += 1
        return
    if incremental:
        start = cursor
    hasher = hashlib.sha256() if run["finalized"] else None
    with path.open("rb") as stream:
        stream.seek(start)
        end = run.get("limits", {}).get(name, info.st_size)
        if not start <= end <= info.st_size:
            errors["invalid archived bounds"] += 1
            return
        run["ends"][name] = start
        while stream.tell() < end:
            line = stream.readline(end - stream.tell())
            if not line.endswith(b"\n"):
                if run["finalized"]:
                    hasher.update(line)
                    run["ends"][name] = stream.tell()
                    errors["truncated " + name] += 1
                break
            if hasher:
                hasher.update(line)
            run["ends"][name] = stream.tell()
            positions[name] = [info.st_ino, run["ends"][name]]
            try:
                row = json.loads(line)
                if isinstance(row, dict):
                    yield row
                    continue
            except ValueError:
                pass
            errors["invalid " + name] += 1
    if hasher:
        actual = hasher.hexdigest()
        expected = run.setdefault("hashes", {}).setdefault(name, actual)
        if actual != expected:
            errors["modified archive input"] += 1


def read_native(stream, requested, native, metrics):
    current, last, seq = None, None, 0
    current_mode, mode_recorded = requested, False
    errors = metrics.errors
    for row in stream:
        event, actor, index = row.get("event"), row.get("id"), row.get("seq")
        if not isinstance(row.get("session"), str) or not row["session"] or type(index) is not int:
            errors["invalid sequence"] += 1
            continue
        if (
            not isinstance(event, str)
            or actor is not None
            and type(actor) is not int
            or any(
                row.get(k) is not None and not isinstance(row[k], str)
                for k in (
                    "mode",
                    "action",
                    "field",
                    "result",
                    "kind",
                    "operation",
                    "state",
                    "expression",
                    "endReason",
                )
            )
            or row.get("heldSeconds") is not None
            and not finite(row["heldSeconds"])
            or any(
                row.get(k) is not None and (type(row[k]) is not int or not 0 <= row[k] <= 2**31 - 1)
                for k in (
                    "proposalSeq",
                    "targetId",
                    "officer",
                    "observedOwner",
                    "orderSeq",
                    "previousOrder",
                    "cowerActivities",
                    "frameSeq",
                    "decisionSeq",
                    "sender",
                    "episode",
                    "cueSeq",
                    "priorEpisode",
                    "moraleProposalSeq",
                    "adjustmentSeq",
                )
            )
            or event == "shadowTick"
            and any(
                not isinstance(row[k], list) or not all(map(valid_index, row[k]))
                for k in TICK_LISTS
                if k in row
            )
        ):
            errors["invalid native observation"] += 1
            continue
        if current != row["session"]:
            native.close_intervals(last, metrics)
            if row["session"] in native.worlds:
                errors["retired world"] += 1
                continue
            native.worlds.add(row["session"])
            current_mode, mode_recorded = requested, False
            current, last, seq = row["session"], None, 0
            metrics.counts["worlds"] += 1
            native.close_world(metrics)
        if index <= seq:
            errors["duplicate or unordered"] += 1
            continue
        if seq and index > seq + 1:
            errors["dropped events"] += index - seq - 1
            native.recent.clear()
            native.readbacks.clear()
            native.started.clear()
            native.close_intervals(last, metrics)
            native.break_at = index
        seq = index
        now = row.get("gameSeconds")
        if now is None and last is not None:
            errors["invalid game clock"] += 1
            native.break_at = index
            continue
        if now is not None:
            if (
                type(now) not in (float, int)
                or not 0 <= now < float("inf")
                or last is not None
                and now < last
            ):
                errors["invalid game clock"] += 1
                continue
            last = now
        if event in ("modeChanged", "shadowTick") and row.get("mode") in ("shadow", "adaptive"):
            current_mode = row["mode"]
            native.manual_switch |= row.get("manual") is True
            mode_recorded |= event == "modeChanged"
        elif (
            not mode_recorded
            and event.endswith("Proposal")
            and row.get("mode") in ("shadow", "adaptive")
            and (requested == "adaptive" or row["mode"] == "shadow")
        ):
            current_mode = row["mode"]
        native.observe(row, current_mode, metrics)
    native.close_intervals(last, metrics)
    native.close_world(metrics)


def evaluate(win, run, previous):
    metrics = Metrics()
    native = Behavior(run.get("presets", {}))
    read_native(
        rows(win, LOGS[0], run, metrics.errors, previous, False), run["requested"], native, metrics
    )
    model = Learning()
    for row in rows(win, LOGS[1], run, metrics.errors, previous, False):
        model.observe(row, native, metrics)
    model.summarize()
    return report(run, metrics, native, model)


def analyze(
    win,
    home,
    exit_code=None,
    *,
    incremental=False,
    finalize=False,
    intact=None,
    active=False,
    recheck=False,
):
    session = home / "session.json"
    if not session.is_file():
        raise ValueError("No recorded launch. Start one with human-factor play.")
    run = json.loads(session.read_text(encoding="utf-8"))
    directory = str(win.resolve())
    if run.get("directory", directory) != directory:
        raise ValueError("Session belongs to another installation")
    key = run.setdefault("id", uuid4().hex)
    if not key.isalnum():
        raise ValueError("Invalid launch identifier")
    archive = home / "archive" / (key + ".json")
    destination = home / "validation.json"
    if recheck:
        if not archive.is_file() or incremental or active:
            raise ValueError("Recheck requires a finalized archive")
        run = json.loads(archive.read_text(encoding="utf-8"))["launch"]
        run["limits"] = run["ends"].copy()
        finalize = True
    elif archive.is_file():
        result = json.loads(archive.read_text(encoding="utf-8"))
        print(result["state"], result["verdicts"], "Archived report", archive)
        print(
            "Execution",
            result["execution"],
            "Learning",
            result["learning"],
            "Issues",
            result["issues"],
        )
        return result
    cursor = home / "cursor.json"
    snapshot = json.loads(cursor.read_text()) if cursor.exists() else {}
    previous = snapshot.get("positions", {}) if snapshot.get("id") == key else {}
    run.update(ends={}, finalized=not active and (finalize or exit_code is not None))
    if intact is not None:
        run["intact"] = intact
    if active:
        print("Runtime stopped with the game still open. After closing it run analyze --finalize.")
    if exit_code is not None:
        run["exitCode"] = exit_code
    if not recheck:
        write(session, {**run, "finalized": False})
    if incremental:
        errors = Counter()
        delta = defaultdict(Counter)
        for name in LOGS:
            for row in rows(win, name, run, errors, previous, True):
                delta[name][str(row.get("event") or row.get("source") or "other")] += 1
        write(home / "incremental.json", dict(id=key, newRecords=delta, issues=errors))
        write(cursor, dict(id=key, positions=previous))
        print("New complete records", dict(delta), "Issues", dict(errors))
        return
    result = evaluate(win, run, previous)
    if recheck:
        destination = home / f"validation-{key}-v{SCHEMA}.json"
    elif run["finalized"]:
        archive.parent.mkdir(exist_ok=True)
        write(archive, result, archive=True)
        write(session, run)
    else:
        write(cursor, dict(id=key, positions=previous))
        write(session, run)
    write(destination, result)
    display(result, destination)
    return result
