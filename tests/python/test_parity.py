"""Run matched mission streams through the installed Python reference and the native runtime."""

import argparse
import json
import math
import subprocess
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.data.missions import SCENARIOS
from semblance import PreferenceLearner

from human_factor.reference import bridge, learning, observations
from human_factor.reference.behavior import task_performance
from human_factor.reference.preferences import STYLES, recommendations, score_priority, score_stack
from human_factor.reference.session import Session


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
                health={"2": 0.8},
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
        order = emit("adminOrder", kind="report", targetId=18, doneBefore=False)
        second = emit("adminOrder", kind="collect", targetId=19, doneBefore=False)
        emit("adminDispatched", kind="collect", orderSeq=second, targetId=19)
        for event in ("adminDispatched", "adminOwner", "adminVerified"):
            emit(
                event,
                kind="report",
                orderSeq=order,
                targetId=18,
                officer=3,
                selectedTeam=True,
                observedOwner=3,
            )
        emit("adminUnverified", orderSeq=second, targetId=19)
        order = emit("adminOrder", kind="report", targetId=1, doneBefore=False)
        for event in ("adminDispatched", "adminOwner", "adminVerified"):
            emit(
                event,
                kind="report",
                orderSeq=order,
                targetId=1.0 if malformed and event == "adminOwner" else 1,
                officer=3,
                selectedTeam=True,
                observedOwner=3,
            )
        order = emit("adminOrder", kind="report", targetId=2, doneBefore=False)
        for event in ("adminDispatched", "adminDispatched", "adminOwner", "adminVerified"):
            emit(
                event,
                kind="report",
                orderSeq=order,
                targetId=2,
                officer=3,
                selectedTeam=True,
                observedOwner=3,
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
    # The DLL needs game seconds even for UTC-only recordings
    session = Session(tuple(observations.PROFILES))
    with recording.open(encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            if session.accept(row):
                yield row | {"gameSeconds": session.clock.now}


def compare(executable, recording):
    rows = list(timeline(recording)) if recording else fixtures()
    result = subprocess.run(
        [executable],
        input="".join(json.dumps(r) + "\n" for r in rows),
        stdout=subprocess.PIPE,
        text=True,
        check=True,
    )
    state = Session(tuple(observations.PROFILES))
    preferences = PreferenceLearner(STYLES, retention=1.0)
    assistance = PreferenceLearner(("people", "evidence"), retention=learning.RETENTION)
    recent = {}
    checks = 0
    for row, output in zip(rows, result.stdout.splitlines(), strict=True):
        sample = json.loads(output)
        assert state.accept(row)
        if row["event"] == "commandChoice":
            score_stack(row, preferences, recent)
        elif row["event"] == "adminChoice":
            score_priority(row, assistance)
        else:
            event = learning.work_outcome(state, row, StringIO())
            if event:
                targets, sender = state.targets(event)
                for actor in targets:
                    state.actors[actor].process(event, state.clock.now, actor, sender)
        frames = []
        assert set(sample.get("actors", {})) == set(map(str, state.actors))
        for actor, mind in sorted(state.actors.items()):
            checks += 1
            frames.append(bridge.frame(mind, actor, state.clock.now))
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
        header, body = sample["frame"].split("\n", 1)
        assert header == f"{state.name} {state.seq}"
        team_rows = [line for line in body.splitlines() if line.startswith(("P ", "L "))]
        assert team_rows == list(recommendations(preferences, assistance))
        actual = [line for line in body.splitlines() if not line.startswith(("P ", "L "))]
        expected = "\n".join(frames).splitlines()
        assert actual == expected, (checks, actual, expected)
    if not recording:
        assert f"P red left {len(SCENARIOS)} " in body
        assert f"L blue people {len(SCENARIOS)} " in body
    print(f"{len(rows)} matched rows, {checks} character frames")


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
        data = "".join(
            json.dumps(dict(r, mode="adaptive")) + "\n"
            for r in rows
            if r["session"] == rows[0]["session"]
        )
        recording = subprocess.check_output([executable, "--record"], input=data, text=True)
        missing = "".join(
            json.dumps(dict(json.loads(line), morale=None)) + "\n" for line in data.splitlines()
        )
        replay = subprocess.check_output([executable, "--record"], input=missing, text=True)
        for original, absent in zip(recording.splitlines(), replay.splitlines(), strict=True):
            assert dict(json.loads(original), morale=None) == json.loads(absent)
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
                altered = [json.loads(line) for line in replay.splitlines()]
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
                    for row in altered[10:]:
                        row["gameSeconds"] += 120
                elif failure in ("integrity", "sufficientEvidence"):
                    tick = next(row for row in altered if row.get("diagnostic"))
                    if failure == "integrity":
                        tick["diagnostic"] = ["corrupt"]
                    else:
                        tick["diagnostic"].popitem()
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
    for development in (False, True):
        release.compile_runtime(sdk, work, args.cache.resolve(), development)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("executable", nargs="?")
    target.add_argument(
        "--build",
        type=Path,
        metavar="SEMBLANCE",
        help="Test both configurations against the installed wheels",
    )
    parser.add_argument("--work", type=Path, default=Path("native"))
    parser.add_argument("--cache", type=Path, default=Path("native cache"))
    parser.add_argument("--recording", type=Path, help="Private human-factor.jsonl")
    parser.add_argument("--diagnostics", action="store_true")
    args = parser.parse_args()
    if args.build:
        build_runtimes(args)
    elif args.diagnostics:
        diagnostics(args.executable)
    else:
        compare(args.executable, args.recording)
