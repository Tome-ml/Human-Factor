"""Compare native mission replay with the installed Python reference"""

import argparse
import json
import math
import subprocess
import unittest
from contextlib import redirect_stdout
from copy import deepcopy
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.data.missions import SCENARIOS
from semblance import PreferenceLearner

from human_factor.reference import bridge, learning, observations
from human_factor.reference.behavior import task_performance
from human_factor.reference.preferences import (
    PRIORITIES,
    STYLES,
    recommendations,
    score_priority,
    score_stack,
)
from human_factor.reference.session import Session
from human_factor.reference.settings import DEFAULTS, GAMEPLAY


def fixtures(*, malformed=True):
    rows = []
    for number, world in enumerate(SCENARIOS):
        session = f"123-4-{number}"
        start = len(rows)

        def emit(event, actor=0, *, session=session, start=start, **data):
            seq = len(rows) - start + 1
            role = ("", "civilian", "suspect", "swat")[actor]
            rows.append(
                dict(
                    event=event,
                    session=session,
                    seq=seq,
                    id=actor,
                    role=role,
                    gameSeconds=0.5 * seq,
                    **data,
                )
            )
            return seq

        for actor in (1, 2, 3):
            leaf = ("", "civilian_scared", "suspect_professional", "")[actor]
            asset = f"/Game/Blueprints/AI/Archetypes/Core/{leaf}.{leaf}"
            emit(
                "character",
                actor,
                world=world,
                eligible=True,
                stage="calm",
                stress=3,
                cowerActivities=1,
                **(
                    {"officerKind": ("squad", "trailer", "other")[number % 3]} if actor == 3 else {}
                ),
                nativeArchetype={
                    "source": "GetAIArchetype",
                    "asset": asset,
                    "bAccuracyOverride": number % 3 == 0,
                    "Accuracy": 0.5,
                }
                if leaf and number % 2
                else None,
            )
        stages = {"1": "alert", "2": "combat", "3": "suspicious"}
        for episode in range(1, 4):
            emit(
                "shadowTick",
                stages=stages,
                eligibleIds=[3, 1, 2, 1],
                engaged=[1] if episode != 2 else ([True, 1.0] if malformed else []),
                contactIds=[2] if episode == 1 else [],
                exposed=[2],
                places={"1": "3/0/-1"},
                travel=[1] if episode != 2 else [],
                health=({"2": 0.8}, {"2": 0.35}, {})[episode - 1],
            )
            for actor in (1, 2):
                emit("encounter", actor, stage=stages[str(actor)])
                emit("playerNoise", actor, localPlayer=True, aggressive=episode == 1)
                cue = emit(
                    "visualContact", actor, eligible=True, localPlayer=True, hesitating=False
                )
                emit("earlyResponse", actor, cueSeq=cue, eligible=True, hesitating=episode != 2)
                emit("hesitationChoice", actor, episode=episode, eligible=True, stationary=True)
                emit("aggressiveStimulus", actor, stress=episode + 1)
                emit("nativeResponse", actor, influenced=False, expression="flight", eligible=True)
            emit(
                "socialSignal",
                1,
                sender=2,
                expression="afraidFace" if episode != 2 else "settledFace",
                influenced=False,
                episode=episode,
                priorEpisode=episode - 1,
                squad=True,
                sense="sight",
            )
            emit("conditionLoss", 3)
            emit("moraleHistory", 1, kind="damage", reasonKey="Stun")
            emit(
                "change",
                2,
                previousStress=episode + 2,
                stress=episode + 3,
                stressSource="native",
                stage="combat",
                eligible=True,
            )
        if malformed and number == 0:
            emit("character", 1, eligible=True, stage="alert", stress=1)
            for before, stage in ((True, "alert"), (1, [])):
                emit("shadowTick", stages={"1": "alert"}, eligibleIds=[1])
                emit(
                    "change",
                    1,
                    previousStress=before,
                    stress=2,
                    stressSource="native",
                    stage=stage,
                    eligible=True,
                )
                emit("change", 1, stress=1, stage="alert", eligible=True)
            emit("character", 1, stage="calm", controllerChanged=True)
            signal = dict(sender=2, influenced=False, sense="sight")
            emit("socialSignal", 1, episode=3, expression="afraidFace", **signal)
            emit("socialSignal", 1, episode=4, expression="settledFace", priorEpisode=3, **signal)
        cone = emit(
            "responseProposal",
            2,
            field="HFShotConeScale",
            combatTiming=True,
            original=1.0,
            requested=1.1,
            appliedPercent=10,
            previousPercent=0,
        )
        emit(
            "responseAttempt",
            2,
            action="HFShotConeScale",
            proposalSeq=cone,
            after=1.1,
            confirmed=True,
            callOk=True,
        )
        emit("responseHeld", 2, field="HFShotConeScale", proposalSeq=cone, heldSeconds=0.5)
        emit("responseEnd", 2, field="HFShotConeScale", proposalSeq=cone, result="restored")
        emit("responseAttempt", 2, action="rotation", proposalSeq=12, confirmed=True, callOk=True)
        emit("responseEnd", 2, proposalSeq=12, field="rotation", result="restored")
        emit("change", 2, eligible=True, stage="calm")
        emit("shadowTick", stages={"1": "calm", "2": "calm"}, eligibleIds=[1, 2])
        emit("settled", 1)

        def report(order, target, *, duplicate=False, wrong_type=False):
            fields = dict(
                kind="report", orderSeq=order, officer=3, selectedTeam=True, observedOwner=3
            )
            emit("adminDispatched", targetId=target, **fields)
            if duplicate:
                emit("adminDispatched", targetId=target, **fields)
            emit("adminOwner", targetId=float(target) if wrong_type else target, **fields)
            emit("adminVerified", targetId=target, **fields)

        order = emit("adminOrder", kind="report", targetId=18, doneBefore=False)
        second = emit("adminOrder", kind="collect", targetId=19, doneBefore=False)
        emit("adminDispatched", kind="collect", orderSeq=second, targetId=19)
        report(order, 18)
        emit("adminUnverified", orderSeq=second, targetId=19)
        order = emit("adminOrder", kind="report", targetId=1, doneBefore=False)
        report(order, 1, wrong_type=malformed)
        order = emit("adminOrder", kind="report", targetId=2, doneBefore=False)
        report(order, 2, duplicate=True)
        for target, outcome in enumerate(
            [
                dict(reason="obstructed", engaged=True),
                dict(reason="activity released", engaged=True, intervened=True),
                dict(reason="activity released", engaged=True),
                dict(observedOwner=3, intervened=True),
            ],
            20,
        ):
            order = emit("adminOrder", kind="report", targetId=target, doneBefore=False)
            fields = dict(
                kind="report", orderSeq=order, targetId=target, officer=3, selectedTeam=True
            )
            emit("adminDispatched", **fields)
            emit("adminOwner", **fields)
            emit(
                "adminInterrupted" if "reason" in outcome else "adminVerified", **fields, **outcome
            )
        emit("reactionAttempt", 1, action="face", proposalSeq=11)
        emit("expressionEnd", 1, proposalSeq=11, censored=False, endReason="neutral after request")
        emit("lost", 1)
        emit("lost", 2)
        emit("adminChoice", team="blue", explicit=True, bothVisible=True, choice="people")
        emit("adminChoice", team="blue", explicit=True, bothVisible=False, choice="evidence")
        emit(
            "adminChoice",
            team="blue",
            explicit=True,
            bothVisible=True,
            choice="evidence",
            automatic=0,
        )
        emit("commandChoice", team="red", source="player", action="explicit", style="left")
        emit(
            "commandChoice",
            team="red",
            source="player",
            action="explicit",
            style="right",
            automatic=True,
        )
    return rows


def timeline(recording):
    # The DLL requires game time even for UTC recordings
    session = Session(tuple(observations.PROFILES))
    with recording.open(encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            if session.accept(row):
                row["gameSeconds"] = session.clock.now
                yield row


def check_autonomy(executable):
    with TemporaryDirectory() as root:
        path = Path(root) / "Test 東京" / "HumanFactor" / "autonomy.txt"

        def check(expected):
            actual = subprocess.check_output([executable, "--config-test", root], text=True)
            assert actual == expected, (actual, expected)

        check("1/0")
        assert not path.exists()
        path.parent.mkdir(parents=True, exist_ok=True)
        check("1/0")
        for value, expected in (
            (b"autonomous", "2/2"),
            (b"\xef\xbb\xbfassisted\r\n", "0/0"),
            (b"player-directed", "3/3"),
            (b" \n", "3/3"),
            (b"", "3/3"),
            (b"wrong", "3/3"),
            (b"x" * 32, "3/3"),
        ):
            path.write_bytes(value)
            check(expected)
            assert path.read_bytes() == value
        path.unlink()
        path.mkdir()
        check("3/3")


def compare_settings(executable):
    templates = {}
    for row in fixtures():
        templates.setdefault(row["session"], []).append(row)
    scenarios = list(templates.values())
    settings = [DEFAULTS | {"preset": i} | preset for i, preset in enumerate(GAMEPLAY["presets"])]
    for key, (_, maximum, _) in GAMEPLAY["controls"].items():
        if key != "preset":
            settings.extend(DEFAULTS | {"preset": 4, key: value} for value in (0, maximum))
    settings.extend([{"enabled": 0}, {"mode": 0}, {"mode": 1, "explore": 0}, {"mode": 2}, None])
    rows = []
    for index, values in enumerate(settings):
        template = scenarios[index % len(scenarios)]
        mission = [dict(row, session=f"123-4-{index}") for row in template]
        if values is not None:
            mission[0]["gameplay"] = values
        rows.extend(mission)
    with subprocess.Popen(
        [executable], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1
    ) as runtime:
        compare_rows(runtime, rows)
        runtime.stdin.close()
    assert runtime.returncode == 0


def compare(executable, recording):
    if not recording:
        check_autonomy(executable)
        compare_settings(executable)
    rows = timeline(recording) if recording else fixtures()
    with subprocess.Popen(
        [executable], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1
    ) as runtime:
        count, checks, body = compare_rows(runtime, rows)
        runtime.stdin.close()
        if runtime.stdout.readline():
            raise AssertionError("Extra native response")
    if runtime.returncode:
        raise subprocess.CalledProcessError(runtime.returncode, runtime.args)
    if not recording:
        assert f"P red left {len(SCENARIOS)} " in body
        assert f"L blue people {len(SCENARIOS)} " in body
    print(f"{count} matched rows, {checks} character frames")


def check_frame(sample, prefix, frames):
    actual = sample["frame"]
    complete = "".join(frames.values())
    if len(prefix) + len(complete) <= 65400:
        assert actual == prefix + complete, (actual, prefix + complete)
        return

    # The bridge rotates actors across frames when the full snapshot exceeds the byte limit
    assert sample["complete"] == complete
    sent = [line.partition(" ")[0] for line in actual.splitlines()[1:] if line[:1].isdigit()]
    omitted = frames.keys() - set(sent)
    assert sent and omitted and len(sent) + len(omitted) == len(frames)
    payload = prefix + "".join(frames[actor] for actor in sent)
    assert actual == payload + f"C {len(sent)} {len(frames)}\n"
    assert len(actual) <= 65400
    assert len(payload) + min(len(frames[k]) for k in omitted) + len("C 512 512\n\0") > 65400


class PackedFrame(unittest.TestCase):
    def test_rotation_preserves_complete_actor_records(self):
        prefix = "1-1-1 8\n"
        frames = {str(i): f"{i} alert\nH {i} 7".ljust(127) + "\n" for i in range(1, 513)}
        complete = "".join(frames.values())
        frame = prefix + complete[256:] + "C 510 512\n"
        check_frame(dict(frame=frame, complete=complete), prefix, frames)
        for broken in (frame.replace("H 3 ", "H 2 "), frame.replace("C 510", "C 509")):
            with self.assertRaises(AssertionError):
                check_frame(dict(frame=broken, complete=complete), prefix, frames)
        with self.assertRaises(AssertionError):
            check_frame(dict(frame=frame, complete=complete[128:]), prefix, frames)


def compare_rows(runtime, rows):
    state = Session(tuple(observations.PROFILES))
    preferences = PreferenceLearner(STYLES, retention=1.0)
    assistance = PreferenceLearner(PRIORITIES, retention=learning.RETENTION)
    recent = {}
    count = checks = 0
    body = ""
    for count, row in enumerate(rows, 1):
        runtime.stdin.write(json.dumps(row) + "\n")
        output = runtime.stdout.readline()
        if not output:
            raise AssertionError(f"Missing native response at row {count}")
        sample = json.loads(output)
        assert state.accept(row)
        if row["event"] == "shadowTick":
            row = observations.index_tick(row)
        adaptive = state.settings["enabled"] and state.settings["learning"]
        if row["event"] == "commandChoice":
            if adaptive:
                score_stack(row, preferences, recent)
        elif row["event"] == "adminChoice":
            if adaptive:
                score_priority(row, assistance)
        else:
            event = learning.work_outcome(state, row)
            if event:
                targets, sender = state.targets(event)
                for actor in targets:
                    mind = state.actors[actor]
                    mind.process(event, state.clock.now, actor, sender, details=False)
        frames = {}
        assert set(sample.get("actors", {})) == set(map(str, state.actors))
        for actor, mind in sorted(state.actors.items()):
            checks += 1
            frames[str(actor)] = bridge.frame(mind, actor, state.clock.now) + "\n"
            details = sample["actors"][str(actor)]
            task = task_performance(
                mind, state.clock.now, mind.character.emotion_at(state.clock.now)
            )
            expected = [
                mind.mission.key if mind.mission else "",
                mind.accepted,
                mind.evidence_seq,
                mind.influenced,
                mind.character.experience_count,
                mind.pressure,
                mind.social,
                task.load,
                task.motor_stability,
                task.attention_stability,
                task.latency_cost,
                mind.weapon_skill,
            ]
            assert details[:5] == expected[:5] and all(
                math.isclose(x, y, abs_tol=2e-12, rel_tol=0)
                for x, y in zip(details[5:], expected[5:], strict=True)
            ), (checks, actor, details, expected)
        team_rows = recommendations(preferences, assistance) if adaptive else []
        prefix = f"{state.name} {state.seq}\n" + "".join(line + "\n" for line in team_rows)
        check_frame(sample, prefix, frames)
        body = sample["frame"].partition("\n")[2]
    return count, checks, body


def diagnostics(executable):
    from human_factor.analysis.recording import analyze_recording

    with TemporaryDirectory() as tmp:
        folder = Path(tmp)
        subprocess.run([executable, "--health-test", tmp], check=True)
        health = json.loads((folder / "health.json").read_bytes())
        assert health["state"] == "shutdown"
        assert all(health["stages"][k]["count"] == 1 for k in ("poll", "writeFailure", "writes"))
        assert health["stages"]["evaluations"]["count"] == 3
        initial, recovered, last = health["moraleHistory"]
        assert last["end"]["reason"] == "shutdown"
        assert (
            health["moraleHooks"]["Possess"]
            and health["moraleLifecycle"][0]["object"] == "morale@d"
        )
        assert initial["first"] <= initial["last"] and recovered["recovered"]
        assert not health["morale"] and recovered["end"]["reason"] == "map travel"
        rows = fixtures(malformed=False)
        mission = [dict(r, mode="adaptive") for r in rows if r["session"] == rows[0]["session"]]
        data = "".join(json.dumps(r) + "\n" for r in mission)
        recording = subprocess.check_output([executable, "--record"], input=data, text=True)
        missing = "".join(json.dumps(dict(r, morale=None)) + "\n" for r in mission)
        replay = subprocess.check_output([executable, "--record"], input=missing, text=True)
        captured = [json.loads(line) for line in replay.splitlines()]
        for original, absent in zip(recording.splitlines(), captured, strict=True):
            assert dict(json.loads(original), morale=None) == absent
        with TemporaryDirectory() as capture:
            target = Path(capture)
            (target / "human-factor.jsonl").write_text(replay, encoding="utf-8")
            stdout = StringIO()
            with redirect_stdout(stdout):
                assert analyze_recording(target, False, False) == 0
            report = json.loads((target / "analysis.json").read_bytes())
            assert "Next" not in stdout.getvalue() and "waiting for" not in stdout.getvalue()
            assert report["offline"]["matched"] and not report["offline"]["mismatched"]
            assert report["recorded"]["actorTicks"] == report["offline"]["actorTicks"] > 0
            assert report["learning"]["witnessed"] and report["memory"]["recalls"]
            assert report["learning"]["scores"] and report["social"]["counts"]["accepted"]
            assert report["recorded"]["actorFrames"] == 0
            assert report["characters"]["1"]["moraleStatus"] == "unavailable"
            assert "moraleStatus" not in report["characters"]["3"]
            assert "Morale swat #3" not in stdout.getvalue()
            assert report["combat"]["confirmedCombat"] == 1
            assert report["combat"]["actors"]["2"]["samples"] == 3
            assert report["combat"]["timingFrames"] == 3
            assert report["offline"]["performance"]["compared"] >= 3
            assert report["combat"]["cone"] == dict(
                attempted=1, confirmed=1, persisted=1, restored=1
            )
            assert report["combat"]["observedAccuracy"] is None
            for failure in (
                "replayAgreement",
                "runtime",
                "continuity",
                "integrity",
                "sufficientEvidence",
            ):
                altered = deepcopy(captured) if failure == "replayAgreement" else captured.copy()
                if failure == "runtime":
                    last = altered[-1]
                    altered.append(
                        dict(
                            event="runtimeError",
                            session=last["session"],
                            seq=last["seq"] + 1,
                            gameSeconds=last["gameSeconds"],
                        )
                    )
                elif failure == "continuity":
                    for i in range(10, len(altered)):
                        row = altered[i]
                        altered[i] = dict(row, gameSeconds=row["gameSeconds"] + 120)
                elif failure in ("integrity", "sufficientEvidence"):
                    index = next(i for i, row in enumerate(captured) if row.get("diagnostic"))
                    if failure == "integrity":
                        altered[index] = dict(captured[index], diagnostic=["corrupt"])
                    else:
                        diagnostic = captured[index]["diagnostic"].copy()
                        diagnostic.popitem()
                        altered[index] = dict(captured[index], diagnostic=diagnostic)
                else:
                    for row in altered:
                        for sample in [row.get("model"), *(row.get("diagnostic") or {}).values()]:
                            if sample and "proposal" in sample:
                                fields = sample["proposal"].split(" ")
                                fields[2] = "0.98765432"
                                sample["proposal"] = " ".join(fields)
                (target / "human-factor.jsonl").write_text(
                    "".join(json.dumps(r) + "\n" for r in altered)
                )
                with redirect_stdout(stdout):
                    assert analyze_recording(target, False, False) == 2
                failed = json.loads((target / "analysis.json").read_bytes())
                assert not failed["valid"] and failed["checks"][failure] is False
                if failure == "replayAgreement":
                    assert failed["offline"]["mismatched"] == report["offline"]["matched"]
                    assert failed["offline"]["matched"] == 0
                if failure == "sufficientEvidence":
                    assert failed["offline"]["matched"] and failed["offline"]["missing"] == 1


def build_runtimes(args):
    import os
    from importlib.metadata import version
    from importlib.resources import files

    os.environ["HF_SOURCE_ROOT"] = str(Path(__file__).resolve().parents[2])
    from human_factor.build import acquire, release

    source = acquire.inspect_semblance(args.build)
    if not source.pinned:
        raise ValueError("CI requires the pinned Semblance sources")
    if (
        version("tome-ml-semblance") != acquire.pin()["version"]
        or version("tome-ml-human-factor") != acquire.project()["project"]["version"]
    ):
        raise ValueError("Install the matching wheels before running native checks")
    for path in (source.root / "src/semblance").rglob("*.py"):
        installed = files("semblance") / path.relative_to(source.root / "src/semblance")
        if installed.read_bytes() != path.read_bytes():
            raise ValueError(f"Semblance wheel differs from the SDK source at {path.name}")
    work = args.work.resolve()
    work.mkdir(parents=True)
    sdk = release.compile_sdk(source, release.sdk_work(source, work))
    cache = args.cache.resolve()
    release.compile_runtime(sdk, work, cache)
    release.compile_runtime(sdk, work, cache, development=True)
    release.compile_runtime(sdk, work, cache, research=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("executable", nargs="?")
    target.add_argument(
        "--build",
        type=Path,
        metavar="SEMBLANCE",
        help="Test production with and without research, plus development",
    )
    parser.add_argument("--work", type=Path, default=Path("native"), help="New build directory")
    parser.add_argument(
        "--cache", type=Path, default=Path("native cache"), help="Shared dependency downloads"
    )
    parser.add_argument("--recording", type=Path, help="Private human-factor.jsonl")
    parser.add_argument("--diagnostics", action="store_true")
    args = parser.parse_args()
    if args.build:
        build_runtimes(args)
    elif args.diagnostics:
        diagnostics(args.executable)
    else:
        compare(args.executable, args.recording)
