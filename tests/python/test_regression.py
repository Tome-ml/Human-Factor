import contextlib
import io
import json
import os
import shutil
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.analysis.replay import frame_values, history, native_interval, recorded
from human_factor.analysis.validation import session as validation
from human_factor.analysis.validation.learning import combat_step, native_outcome
from human_factor.reference.behavior import combat_timing, proposal, task_performance
from human_factor.reference.bridge import frame
from human_factor.reference.character import Mind
from human_factor.reference.engine import run
from human_factor.reference.learning import DIRECTION, PAUSE_TARGETS, WITNESS
from human_factor.reference.observations import index_tick
from human_factor.reference.preferences import load_preferences
from human_factor.reference.settings import DEFAULTS, GAMEPLAY
from human_factor.resources import MOD


def event(name, seq, **fields):
    return dict(
        session="1-2-3", seq=seq, utc="2026-01-01T00:00:00Z", event=name, gameSeconds=seq, **fields
    )


class Gameplay(unittest.TestCase):
    @staticmethod
    def encounter(role, seed, settings, *, social=False, quiet=0):
        mind = Mind(str(seed), role, "sensitive", DEFAULTS | settings)
        stage = "combat" if role == "suspect" else "alert"
        mind.process(event("character", 1, stage=stage, eligible=True, cowerActivities=1), 1, 1)
        if social:
            cue = event(
                "socialSignal",
                2,
                episode=1,
                expression="flight",
                sense="sight",
                eligible=True,
                influenced=False,
                sender=2,
                hesitating=False,
            )
            mind.process(cue, 2, 1, "peer")
        else:
            mind.process(event("encounter", 2, eligible=True, stage=stage), 2, 1)
        now = 2 + quiet
        return proposal(mind, now, mind.character.emotion_at(now))

    def test_independent_behavior_controls(self):
        def compare(role, key, field, direction=1, **options):
            with self.subTest(key=key, field=field):
                values = [
                    sum(
                        self.encounter(role, seed, {key: value}, **options)[field]
                        for seed in range(40)
                    )
                    * direction
                    for value in (0, 2, 4)
                ]
                self.assertLess(values[0], values[1], values)
                self.assertLess(values[1], values[2], values)

        compare("suspect", "aggression", "turn")
        compare("suspect", "aggression", "willingness", -1)
        compare("suspect", "preservation", "pause", -1)
        compare("suspect", "preservation", "willingness")
        compare("suspect", "stress", "blend")
        compare("suspect", "surrender", "willingness")
        compare("suspect", "reaction", "settle")
        compare("suspect", "hesitation", "pause")
        compare("suspect", "morale", "willingness", -1)
        compare("suspect", "morale", "recovery")
        compare("civilian", "compliance", "willingness")
        compare("civilian", "panic", "blend")
        compare("civilian", "flight", "cower", -1)
        compare("civilian", "influence", "blend", social=True)
        compare("civilian", "recovery", "blend", -1, quiet=20)
        self.assertIsNone(self.encounter("civilian", 0, {"social": 0}, social=True))
        self.assertIsNotNone(self.encounter("civilian", 0, {"social": 1}, social=True))

    def test_learning_and_recall_have_independent_effects_on_later_responses(self):
        def respond(learning, memory, hesitating):
            settings = DEFAULTS | {"learning": learning, "memory": memory}
            mind = Mind("repeat", "civilian", "default", settings)
            mind.process(event("character", 1, stage="alert", eligible=True), 1, 1)
            cue = event("visualContact", 2, eligible=True, localPlayer=True, hesitating=False)
            mind.process(cue, 2, 1)
            response = event("earlyResponse", 3, cueSeq=2, eligible=True, hesitating=hesitating)
            mind.process(response, 3, 1)
            mind.process(dict(cue, seq=4, gameSeconds=4), 4, 1)
            return proposal(mind, 4, mind.character.emotion_at(4))["pause"]

        self.assertEqual(respond(0, 0, True), respond(0, 0, False))
        self.assertGreater(respond(1, 0, True), respond(1, 0, False))
        self.assertNotEqual(respond(0, 1, True), respond(0, 0, True))

    def test_presets_character_differences_and_squad_pace(self):
        def spread(settings):
            turns = [self.encounter("suspect", i, settings)["turn"] for i in range(64)]
            return max(turns) - min(turns)

        normal, realistic, unpredictable, aggressive = GAMEPLAY["presets"]
        self.assertLess(spread({"variation": 0}), spread(normal))
        self.assertLess(spread(normal), spread(unpredictable))
        self.assertEqual(spread(unpredictable), spread({"variation": 4}))
        baseline = self.encounter("suspect", 1, normal)
        self.assertLess(self.encounter("suspect", 1, aggressive)["settle"], baseline["settle"])
        self.assertLess(
            self.encounter("suspect", 1, aggressive)["willingness"], baseline["willingness"]
        )
        self.assertGreater(self.encounter("suspect", 1, realistic)["settle"], baseline["settle"])
        self.assertNotEqual(self.encounter("suspect", 1, realistic)["pause"], baseline["pause"])
        speeds = []
        for level in (0, 2, 4):
            officer = Mind("officer", "swat", "default", DEFAULTS | {"spacing": level})
            officer.process(event("character", 1, stage="calm", officerKind="squad"), 1, 1)
            speeds.append(int(frame(officer, 1, 1).splitlines()[1].split()[4]))
        self.assertLess(speeds[0], speeds[1])
        self.assertLess(speeds[1], speeds[2])

    def test_officer_suitability_uses_current_attention_without_requiring_learning(self):
        def scores(mind, time):
            data = frame_values(frame(mind, 1, time))
            return {kind: data[kind] for kind in ("restrain", "report", "collect", "scout")}

        for learning in (0, 1):
            officers = [
                Mind(str(i), "swat", "default", DEFAULTS | {"learning": learning}) for i in range(8)
            ]
            for m in officers:
                m.process(event("character", 1, stage="calm", eligible=True), 1, 1)
            baseline = [scores(m, 1) for m in officers]
            self.assertGreater(len({s["scout"] for s in baseline}), 1)
            self.assertEqual(baseline, [scores(m, 1) for m in officers])
            for m in officers:
                m.process(event("encounter", 2, eligible=True, stage="combat"), 2, 1)
            stressed = [scores(m, 2) for m in officers]
            for m in officers:
                m.process(event("change", 3, eligible=True, stage="calm"), 3, 1)
                m.integrate(183)
            rested = [scores(m, 183) for m in officers]
            self.assertLess(sum(s["scout"] for s in stressed), sum(s["scout"] for s in baseline))
            self.assertGreater(sum(s["scout"] for s in rested), sum(s["scout"] for s in stressed))
            for s in baseline + stressed + rested:
                self.assertTrue(all(-20 <= value <= 20 for value in s.values()))
        legacy = frame_values("1 default 0 0\nJ 1 2 3 4")
        self.assertEqual(legacy, dict(restrain=2, report=3, collect=4))


class SessionReplay(unittest.TestCase):
    def test_invalid_headers_cannot_advance_the_session(self):
        from human_factor.reference.session import Session

        state = Session(["default"])
        for row in (
            event("", 1),
            event("lost", True),
            event("lost", 2**31),
            event("lost", 1) | {"session": "1-1-" + "2" * 61},
        ):
            self.assertFalse(state.accept(row))
        self.assertTrue(state.accept(event("character", 1)))
        self.assertEqual(state.targets(event("character", 1, role="swat", id=2**31)), ((), None))
        self.assertTrue(state.accept(event("snapshot", 1) | {"session": "1-1-" + "2" * 60}))

    def test_tick_membership_is_local_to_the_sample(self):
        m = Mind("1", "civilian", "default")
        row = event("shadowTick", 1, eligibleIds=[2, 1, 1], contactIds=[1], travel=[1])
        m.process(index_tick(row), 1, 1)
        self.assertEqual(row["eligibleIds"], [2, 1, 1])
        self.assertEqual((m.eligible, m.contact_until, m.travelling), (True, 4, True))
        m.process(index_tick(event("shadowTick", 2, eligibleIds=[True, 1.0])), 2, 1)
        self.assertEqual((m.eligible, m.contact_until, m.travelling), (False, float("-inf"), False))
        m.process(event("shadowTick", 3), 3, 1)
        self.assertIsNone(m.eligible)

    def test_polling_and_censoring(self):
        samples = []
        for step in (0.25, 1, 3):
            m = Mind("z", "civilian", "default")
            m.process(event("character", 1, stage="alert", eligible=True), 0, 1)
            for i in range(int(60 / step) + 1):
                m.process(
                    event("shadowTick", i + 2, stages={"1": "alert"}, eligibleIds=[1]), i * step, 1
                )
            samples.append((m.pressure, m.character.emotion_at(60).arousal))
            self.assertEqual(m.accepted, 0)
        for series in zip(*samples):
            self.assertLess(max(series) - min(series), 0.0005)

    def test_restored_sampling(self):
        actor = Mind("1", "civilian", "default")
        actor.process(event("character", 1, eligible=True, stage="calm"), 1, 1)
        actor.process(
            event(
                "responseAttempt",
                2,
                action="FocusTurnSpeed",
                proposalSeq=1,
                callOk=True,
                confirmed=True,
            ),
            2,
            1,
        )
        actor.process(
            event("responseEnd", 3, field="FocusTurnSpeed", proposalSeq=1, result="restored"), 3, 1
        )
        actor.process(event("cleanBaseline", 4, quietSeconds=8), 4, 1)
        self.assertTrue(actor.influenced)
        actor.process(event("shadowTick", 10, stages={"1": "calm"}, eligibleIds=[1]), 10, 1)
        actor.process(event("cleanBaseline", 11, quietSeconds=8), 11, 1)
        self.assertFalse(actor.influenced)
        actor.process(event("stressAdjustment", 12, confirmed=True), 12, 1)
        actor.process(event("cleanBaseline", 21, quietSeconds=8), 21, 1)
        self.assertTrue(actor.influenced)

    def test_episode_and_social_replay(self):
        for i in (1, 2):
            actor = Mind(str(i), "civilian", "default")
            actor.process(event("character", i), i, i)
            row = event(
                "socialSignal",
                i + 2,
                sender=3,
                episode=1,
                expression="flight",
                sense="sight",
                influenced=False,
            )
            self.assertTrue(actor.process(row, i + 2, i, "3")[2]["updated"])
            self.assertFalse(actor.process(row, i + 2, i, "3")[2]["updated"])
            self.assertEqual(actor.character.expectation(WITNESS, witnessed=True).observations, 1)

    def test_decision_details_do_not_change_replay(self):
        from human_factor.reference.bridge import frame

        full, replay = (Mind("1", "civilian", "default") for _ in range(2))
        rows = [
            event("character", 1, stage="alert", eligible=True),
            event("encounter", 2, stage="alert", eligible=True),
            event(
                "socialSignal",
                3,
                sender=2,
                episode=1,
                expression="flight",
                sense="sight",
                influenced=False,
            ),
        ]
        for row in rows:
            now = row["gameSeconds"]
            _, decision, update = full.process(row, now, 1, "2")
            _, omitted, actual = replay.process(row, now, 1, "2", details=False)
            if row["event"] != "character":
                self.assertIsNotNone(decision)
            if row["event"] == "encounter":
                self.assertNotIn("adaptation_id", decision["inputs"])
            self.assertIsNone(omitted)
            self.assertEqual(actual, update)
            self.assertEqual(replay.evidence_seq, full.evidence_seq)
            self.assertEqual(frame(replay, 1, now), frame(full, 1, now))
        self.assertTrue(update["updated"])


class Recording(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))

    def trace(self, *events):
        validation.begin(
            self.home, self.home, dict(sha256="fixture", build="fixture", summary={}), False
        )
        path = self.home / validation.LOGS[0]
        path.write_text("".join(json.dumps(item) + "\n" for item in events))
        (self.home / validation.LOGS[1]).write_text('{"source":"runtimeStart","locked":true}\n')
        return path

    def report(self, **kwargs):
        return validation.analyze(self.home, self.home, **kwargs)

    def test_failed_report_write_leaves_previous_result_intact(self):
        path = self.home / "analysis.json"
        path.write_bytes(b"{}")
        with self.assertRaises(ValueError):
            validation.write(path, [1, float("nan")], allow_nan=False)
        self.assertEqual(path.read_bytes(), b"{}")
        self.assertEqual(list(self.home.iterdir()), [path])

    def test_history_keeps_adjusted_samples_with_their_lifetime(self):
        rows = [
            event("character", 1, stress=1),
            event("moraleHistory", 2, kind="damage", reasonKey="Yell", stress=1),
            event("change", 3, stress=2, adjustmentSeq=2, postAdjustmentStress=2),
            event("lost", 4),
            event("character", 5, stress=5),
        ]
        path = self.home / "history.jsonl"
        path.write_text("".join(json.dumps(dict(row, id=1)) + "\n" for row in reversed(rows)))
        with contextlib.redirect_stdout(io.StringIO()) as output:
            history([str(path)])
        text = output.getvalue()
        self.assertIn("stress: no observed change, 0/1 comparable steps", text)
        self.assertIn("last state: 1s", text)
        self.assertIn("recorded stress 5.000 -> 5.000", text)

    def test_preference_after_actor(self):
        rows = [
            event("character", 1, id=1, role="civilian"),
            event("commandChoice", 2, source="player", action="explicit", team="red", style="left"),
            event("shadowTick", 3, eligibleIds=[1], stages={"1": "alert"}),
            None,
        ]
        run(self.home / "input", ["default"], "0" * 16, stream=iter(rows))
        saved = self.home / "semblance-preferences.json"
        self.assertEqual(load_preferences(saved, None)[0].predict("red", "stackUp").observations, 1)
        old = json.loads(saved.read_text())
        saved.write_text(json.dumps(dict(old, version=1)))
        self.assertEqual(load_preferences(saved, None)[0].predict("red", "stackUp").observations, 0)
        self.assertIn("1-2-3 3", (self.home / "semblance-shadow.txt").read_text())
        original = saved.read_bytes()
        run(self.home / "input", ["default"], "1" * 16, stream=iter(rows))
        self.assertEqual(saved.read_bytes(), original)

    def test_priority_requires_explicit_available_choices(self):
        rows = [
            event(
                "adminChoice", i, team="red", choice="people", explicit=i != 1, bothVisible=i != 2
            )
            for i in range(1, 8)
        ]
        rows.append(
            event(
                "adminChoice",
                8,
                team="red",
                choice="people",
                explicit=True,
                bothVisible=True,
                automatic=True,
            )
        )
        run(self.home / "input", ["default"], "0" * 16, stream=iter([*rows, None]))
        _, _, history = load_preferences(self.home / "semblance-preferences.json", None)
        self.assertEqual(history.predict("red", "priority").observations, 5)
        self.assertEqual(history.predict("blue", "priority").observations, 0)
        run(self.home / "input", ["default"], "1" * 16, stream=iter([event("shadowTick", 8), None]))
        self.assertIn("L red people 5 ", (self.home / "semblance-shadow.txt").read_text())

    def test_temporary_edits(self):
        events = []
        cover = "CoverLandmarkEvaluationCooldown"
        for kind, action, field in (
            ("pace", "pace", "MaxWalkSpeed"),
            ("response", "FocusTurnSpeed", "FocusTurnSpeed"),
            ("response", cover, cover),
            ("reaction", "cowerDuration", "CivilianCowerActivityDuration"),
        ):
            seq = len(events) + 1
            request = {"pace": "cap", "reaction": "cowerDuration", "response": "requested"}[kind]
            events.append(event(kind + "Proposal", seq, id=1, original=12, **{request: 10}))
            events.append(
                event(
                    kind + "Attempt",
                    seq + 1,
                    proposalSeq=seq,
                    id=1,
                    action=action,
                    callOk=True,
                    after=10,
                    confirmed=True,
                )
            )
            if kind != "reaction":
                events.append(
                    event(kind + "Held", seq + 2, id=1, field=field, proposalSeq=seq, heldSeconds=1)
                )
            events.append(
                event(
                    "restoration",
                    len(events) + 1,
                    id=1,
                    field=field,
                    proposalSeq=seq,
                    result="restored",
                )
            )
        self.trace(*events)
        report = self.report(exit_code=0)
        self.assertFalse(report["issues"])
        self.assertEqual(report["execution"]["restored"], 4)
        self.assertEqual(report["execution"]["persisted"], 3)
        self.assertEqual(report["observations"]["unclosed temporary edits"], 0)

    def test_scaled_morale_requires_a_matching_later_reading(self):
        proposal = event("reactionProposal", 1, id=1, moraleDelta=-0.0115115, moraleInput=0.01)
        attempt = event(
            "reactionAttempt",
            2,
            id=1,
            action="morale",
            proposalSeq=1,
            callOk=True,
            before=0.5,
            after=0.489628,
            confirmed=True,
        )
        sample = event("change", 3, id=1, moraleProposalSeq=1, morale=0.489628)
        self.trace(proposal, attempt, sample)
        report = self.report(exit_code=0)
        self.assertEqual(report["execution"]["confirmed"], 1)
        self.assertEqual(report["execution"]["persisted"], 1)
        with contextlib.redirect_stdout(io.StringIO()) as output:
            native_interval(
                dict(seq=1, morale=0.5), [sample, event("change", 4, id=1, morale=0.489628)]
            )
        self.assertIn("morale: no observed change, 0/1 comparable steps", output.getvalue())
        self.trace(proposal, attempt | {"after": 0.48}, sample | {"morale": 0.48})
        self.assertEqual(self.report(exit_code=0)["execution"]["confirmed"], 0)

    def test_interrupt_and_recheck(self):
        path = self.trace(event("shadowTick", 1, mode="adaptive", eligibleIds=[]))
        self.report(exit_code=130, intact=False, active=True)
        report = self.report(finalize=True)
        self.assertEqual(report["issues"]["runtime exit"], 1)
        self.assertEqual(report["issues"]["installation drift"], 1)
        archive = next((self.home / "archive").glob("*.json"))
        original = archive.read_bytes()
        path.write_bytes(path.read_bytes() + b"{}\n")
        self.assertEqual(self.report(recheck=True)["issues"], report["issues"])
        path.write_bytes(path.read_bytes().replace(b"adaptive", b"xxxxxxxx"))
        self.assertTrue(self.report(recheck=True)["issues"]["modified archive input"])
        self.assertEqual(original, archive.read_bytes())

    def test_finalize_recovers_an_archived_launch(self):
        path = self.trace(event("character", 1, role="civilian", id=1))
        session = self.home / "session.json"
        pending = session.read_bytes()
        result = self.report(finalize=True)
        archive = next((self.home / "archive").glob("*.json"))
        session.write_bytes(pending)
        self.report(finalize=True)
        self.assertEqual(json.loads(session.read_bytes()), result["launch"])
        original = archive.read_bytes()
        for field in ("hashes", "ends"):
            damaged = json.loads(original)
            del damaged["launch"][field][path.name]
            archive.write_text(json.dumps(damaged))
            with self.assertRaisesRegex(ValueError, "Incomplete archived evidence"):
                self.report(recheck=True)

    def test_administration(self):
        self.trace(
            event("shadowTick", 1, mode="adaptive"),
            event("adminOrder", 2, kind="report"),
            event("adminDispatched", 3, kind="report", orderSeq=2),
            event("adminUnverified", 4, kind="report", orderSeq=2),
            event("adminLateVerified", 5, kind="report", orderSeq=2),
        )
        report = self.report(exit_code=0)
        self.assertEqual(report["state"], "verified target state")
        self.assertEqual(report["administration"]["unresolved orders"], 0)

    @unittest.skipUnless(shutil.which("lua"), "Lua is required for the adapter trace")
    def test_coordinator_trace(self):
        trace = subprocess.check_output(
            ["lua", Path(__file__).resolve().parents[1] / "lua/assistance.lua"],
            env={**os.environ, "HF_SCRIPTS": str(MOD / "Scripts"), "HF_TRACE": "1"},
        )
        rows = [
            dict(json.loads(line), utc="2026-01-01T00:00:00Z", session="1-2-3")
            for line in trace.splitlines()
        ]
        path = self.trace(*rows)
        run(path, ["default"], "0" * 16, stream=iter(rows + [None]))
        report = self.report(exit_code=0)
        self.assertFalse(report["issues"])
        admin = report["administration"]
        self.assertEqual(
            [
                admin[k]
                for k in (
                    "tasks completed",
                    "tasks reassigned",
                    "confirmed recoveries",
                    "player overrides",
                    "remaining unfinished work",
                )
            ],
            [3, 1, 1, 1, 1],
        )
        self.assertEqual(report["measurements"]["adminCompletionSeconds"]["n"], 3)
        self.assertIn("J 1 ", (self.home / "semblance-shadow.txt").read_text())
        steps = [
            json.loads(line) for line in (self.home / validation.LOGS[1]).read_text().splitlines()
        ]
        forecasts = [s for s in steps if s["source"] == "adminForecast"]
        officer = [s for s in forecasts if s["id"] == 1]
        self.assertEqual(len(officer), 4)
        self.assertEqual(officer[1]["probability"], officer[0]["probability"])
        self.assertGreater(officer[-1]["probability"], officer[0]["probability"])
        self.assertEqual(admin["linked officer outcomes"], 4)

    def test_frame_linkage(self):
        stream = [event("character", i, id=i, role="civilian", eligible=True) for i in (1, 2)]
        stream.extend(
            event(
                "socialSignal",
                i,
                id=1,
                role="civilian",
                eligible=True,
                sender=2,
                episode=i - 2,
                sense="sight",
                expression="flight",
                influenced=False,
            )
            for i in (3, 4, 5)
        )
        path = self.trace(*stream)
        run(path, ["default"], "0" * 16, stream=iter(stream + [None]))
        proposal = event(
            "reactionProposal", 6, id=1, frameSeq=5, decisionSeq=5, face=4, blend=0.6, duration=1.0
        )
        attempt = event(
            "reactionAttempt",
            7,
            id=1,
            action="face",
            proposalSeq=6,
            confirmed=True,
            callOk=True,
            before=0,
            after=4,
        )
        with path.open("a") as output:
            for row in (proposal, attempt):
                print(json.dumps(row), file=output)
        report = self.report()
        self.assertEqual(report["execution"]["confirmed"], 1)
        self.assertEqual(report["learning"]["accepted"], 3)
        path.write_text(path.read_text().replace('"callOk": true', '"callOk": false'))
        bad = self.report()
        self.assertEqual(bad["execution"]["confirmed"], 0)
        self.assertEqual(bad["issues"]["unconfirmed readback"], 1)

    def test_update_must_match_native_window_and_prior(self):
        rows = [
            event("character", 1, id=1, role="civilian", eligible=True),
            event("playerNoise", 2, id=1, role="civilian", localPlayer=True, aggressive=True),
        ]
        path = self.trace(*rows)
        run(path, ["default"], "0" * 16, stream=iter([*rows, None]))
        self.assertEqual(self.report()["learning"]["accepted"], 1)
        log = self.home / validation.LOGS[1]
        data = [json.loads(line) for line in log.read_text().splitlines()]
        update = next(r["learning"]["update"] for r in data if r.get("source") == "playerNoise")

        def check_rejection(reason):
            # Pad edits so a shorter record does not look like log rotation
            log.write_text("".join(json.dumps(r).ljust(4096) + "\n" for r in data))
            result = self.report()
            self.assertFalse(result["learning"].get("accepted"))
            self.assertTrue(result["issues"][reason])

        for key in ("posterior", "elapsed", "evidence"):
            original = update[key]
            update[key] = 42
            check_rejection(
                "invalid prediction order" if key == "elapsed" else "unmatched prediction"
            )
            update[key] = original
        first = next(r["learning"]["update"] for r in data if r.get("source") == "character")
        first["forecasts"][update["target"]]["p"] = 1.0
        check_rejection("unmatched prediction")

    def test_recording_boundaries(self):
        path = self.trace(event("character", 1, id=1))
        with path.open("ab") as stream:
            stream.write(json.dumps(event("shadowTick", 2)).encode())
        self.report(incremental=True)
        delta = self.home / "incremental.json"
        self.assertEqual(json.loads(delta.read_bytes())["newRecords"][path.name], {"character": 1})
        with path.open("ab") as stream:
            stream.write(b"\n")
        self.report(incremental=True)
        self.assertEqual(json.loads(delta.read_bytes())["newRecords"][path.name], {"shadowTick": 1})
        final = self.report(finalize=True)
        with path.open("ab") as stream:
            stream.write(b"unrelated next launch\n")
        self.assertEqual(self.report(recheck=True)["observations"], final["observations"])
        path.write_bytes(path.read_bytes().replace(b"character", b"alternate"))
        self.assertEqual(self.report(recheck=True)["issues"]["modified archive input"], 1)
        path.write_bytes(b"")
        self.assertEqual(self.report(recheck=True)["issues"]["rotated " + path.name], 1)

    def test_incomplete_run(self):
        self.trace(
            event("responseProposal", 1, id=1, field="FocusTurnSpeed", requested=105),
            event(
                "responseAttempt",
                2,
                id=1,
                action="FocusTurnSpeed",
                proposalSeq=1,
                callOk=True,
                confirmed=True,
                after=105,
            ),
            event("responseHeld", 3, id=1, field="FocusTurnSpeed", proposalSeq=1, heldSeconds=0),
            event("restoration", 4, id=1, result="restored"),
            event("adminOrder", 5, kind="report"),
            event("adminDispatched", 6, kind="report", orderSeq=5),
            event("adminVerified", 7, kind="report", orderSeq=5),
            event("adminOrder", 8, kind="collect"),
        )
        report = self.report(exit_code=0)
        self.assertEqual(report["state"], "issues detected")
        self.assertEqual(report["verdicts"]["cleanup"], "unresolved edits")
        self.assertEqual(report["verdicts"]["assistance"], "partially verified")
        self.assertEqual(report["execution"]["persisted"], 0)

    def test_manual_cleanup_in_shadow(self):
        self.trace(
            event(
                "stressAdjustment",
                1,
                id=1,
                source="manual",
                confirmed=True,
                callOk=True,
                originalStress=0.6,
                observedStress=0.5,
            ),
            event("modeChanged", 2, mode="shadow", manual=True),
            event(
                "stressAdjustment",
                3,
                id=1,
                source="restore",
                confirmed=True,
                callOk=True,
                originalStress=0.5,
                observedStress=0.6,
                trialSeq=1,
            ),
        )
        self.assertFalse(self.report(exit_code=0)["issues"])

    def test_merged_captures(self):
        a, b = self.home / "a", self.home / "b"
        a.write_text("\n" + json.dumps(event("snapshot", 1)))
        b.write_text(a.read_text() + "\n" + json.dumps(event("character", 2, id=1)))
        self.assertEqual([r["seq"] for r in recorded([b, a]) if r], [1, 2])
        a.write_text(json.dumps(event("character", 1, id=1)))
        with self.assertRaises(ValueError):
            list(recorded([b, a]))

    def test_regrouping_does_not_train_a_failed_pickup(self):
        target = dict(kind="collect", targetId=8)
        owner = dict(officer=1, selectedTeam=True, **target)
        rows = [
            event("character", 1, id=1, role="swat"),
            event("adminOrder", 2, doneBefore=False, **target),
            event("adminDispatched", 3, orderSeq=2, **target),
            event("adminOwner", 4, orderSeq=2, **owner),
            event("adminInterrupted", 5, orderSeq=2, reason="regrouping", **owner),
            event("adminUnverified", 6, orderSeq=2, **target),
            event("adminOrder", 7, doneBefore=False, previousOrder=2, **target),
            event("adminDispatched", 8, orderSeq=7, **target),
            event("adminOwner", 9, orderSeq=7, **owner),
            event("adminVerified", 10, orderSeq=7, observedOwner=1, **target),
        ]
        run(self.home / "input", ["default"], "0" * 16, stream=iter([*rows, None]))
        steps = [
            json.loads(line) for line in (self.home / validation.LOGS[1]).read_text().splitlines()
        ]
        forecasts = [s["orderSeq"] for s in steps if s["source"] == "adminForecast"]
        outcomes = [s["orderSeq"] for s in steps if s["source"] == "adminOutcome"]
        self.assertEqual(forecasts, [2, 7])
        self.assertEqual(outcomes, [7])

    def test_only_unassisted_native_outcomes_train_the_observed_owner(self):
        from human_factor.reference.learning import work_outcome
        from human_factor.reference.session import Session

        for learning in (0, 1):
            state = Session(["default"])
            self.assertTrue(state.accept(event("character", 1, gameplay={"learning": learning})))
            state.register(1, "swat")
            character = state.actors[1].character
            cases = [
                ("adminInterrupted", dict(reason="obstructed", engaged=True), None),
                ("adminInterrupted", dict(reason="activity released"), None),
                (
                    "adminInterrupted",
                    dict(reason="activity released", engaged=True, intervened=True),
                    None,
                ),
                ("adminVerified", dict(observedOwner=None), None),
                ("adminVerified", dict(observedOwner=1, intervened=True), None),
                ("adminVerified", dict(observedOwner=1), "workResolved"),
                (
                    "adminInterrupted",
                    dict(reason="activity released", engaged=True),
                    "workInterrupted",
                ),
            ]
            count = 0
            for last, fields, expected in cases:
                order = state.seq + 1
                for name in ("adminOrder", "adminDispatched", "adminOwner", last):
                    row = event(
                        name,
                        state.seq + 1,
                        targetId=order,
                        orderSeq=order,
                        doneBefore=False,
                        kind="report",
                        officer=1,
                        selectedTeam=True,
                        **(fields if name == last else {}),
                    )
                    self.assertTrue(state.accept(row))
                    outcome = work_outcome(state, row)
                    if name != last:
                        self.assertIsNone(outcome)
                self.assertEqual(outcome and outcome["event"], expected)
                self.assertFalse(state.assignments)
                if expected and learning:
                    count += 1
                self.assertEqual(character.expectation("interruption report").observations, count)

    def test_duplicate_dispatch_cancels_attribution(self):
        rows = [
            event("character", 1, id=1, role="swat"),
            event("adminOrder", 2, kind="report", targetId=2, doneBefore=False),
        ]
        for seq, name in enumerate(
            ("adminDispatched", "adminDispatched", "adminOwner", "adminVerified"), 3
        ):
            rows.append(
                event(
                    name,
                    seq,
                    kind="report",
                    targetId=2,
                    orderSeq=2,
                    officer=1,
                    selectedTeam=True,
                    observedOwner=1,
                )
            )
        run(self.home / "input", ["default"], "0" * 16, stream=iter([*rows, None]))
        trace = (self.home / validation.LOGS[1]).read_text()
        self.assertNotIn("adminForecast", trace)
        self.assertNotIn("adminOutcome", trace)

    def test_native_rejection_does_not_imply_an_officer_failed(self):
        target = dict(kind="report", targetId=1)
        self.trace(
            event("adminOrder", 1, doneBefore=False, **target),
            event("adminDispatchFailed", 2, orderSeq=1, **target),
            event("adminUnverified", 3, orderSeq=1, reason="dispatch failed", **target),
        )
        result = self.report(exit_code=0)
        self.assertFalse(result["issues"])
        self.assertEqual(result["administration"]["rejected requests"], 1)
        self.assertEqual(result["administration"]["verified targets"], 0)

    def test_undispatched_order(self):
        self.trace(
            event("adminOrder", 1, kind="report", targetId=1, doneBefore=False),
            event("adminVerified", 2, kind="report", targetId=1, orderSeq=1),
        )
        report = self.report(exit_code=0)
        self.assertEqual(report["issues"]["undispatched administrative result"], 1)
        self.assertEqual(report["administration"]["verified targets"], 0)


class CharacterBehavior(unittest.TestCase):
    @staticmethod
    def start(seed, kind="Common", world=None, learning=0):
        mind = Mind(str(seed), "suspect", "default", DEFAULTS | {"learning": learning})
        leaf = f"Suspect_{kind}"
        path = f"/Game/Blueprints/AI/Archetypes/Core/{leaf}.{leaf}"
        row = event(
            "character",
            1,
            stage="combat",
            eligible=True,
            world=world,
            nativeArchetype=dict(source="Archetype", asset=path),
        )
        mind.process(row, 0, 1)
        return mind

    def test_mixed_suspects_before_any_experience(self):
        gas = "ron_gas_barricadedsuspects_core"
        tower = "ron_penthouse_barricadedsuspects_core"
        turns = []
        for seed in range(32):
            ordinary = self.start(seed, world=gas)
            prepared = self.start(seed, "Professional", gas)
            anxious = self.start(seed, "Cowardly", gas)
            other = self.start(seed, world=tower)
            self.assertEqual(ordinary.weapon_skill, other.weapon_skill)
            self.assertEqual(ordinary.character.experience_count, 0)
            learning = self.start(seed, world=gas, learning=1)
            self.assertEqual(frame(ordinary, 1, 0), frame(learning, 1, 0))
            custom = self.start(seed, world="/Game/Mods/" + gas)
            self.assertEqual(frame(custom, 1, 0), frame(self.start(seed), 1, 0))
            for mind in (ordinary, other):
                control, uncertainty = mind.starting_context(mind.scene_weight(7200))
                self.assertAlmostEqual(control, 0)
                self.assertAlmostEqual(uncertainty, 0)
            first, trained, startled, guarded = [
                frame_values(frame(m, 1, 0)) for m in (ordinary, prepared, anxious, other)
            ]
            turns.append(first["turn"])
            self.assertGreater(trained["turn"], startled["turn"])
            self.assertLess(trained["settle"], startled["settle"])
            self.assertGreater(guarded["turn"], first["turn"])
        self.assertGreater(max(turns) - min(turns), 5)

    def test_pressure_and_witnessed_compliance_without_learning(self):
        def response(role, cue, health=1):
            mind = Mind("42", role, "default", DEFAULTS | {"learning": 0})
            start = event("character", 1, stage="alert", eligible=True, cowerActivities=1)
            mind.process(start, 0, 1)
            if cue:
                signal = event(
                    "socialSignal",
                    2,
                    sender=2,
                    episode=1,
                    expression=cue,
                    influenced=False,
                    sense="sight",
                    squad=True,
                )
                mind.process(signal, 1, 1, "ally")
                count = mind.character.experience_count
                mind.process(signal | {"seq": 3}, 1, 1, "ally")
                self.assertEqual(count, mind.character.experience_count)
            mind.process(event("officerPressure", 4, eligible=True), 2, 1)
            tick = event(
                "shadowTick", 5, stages={"1": "alert"}, eligibleIds=[1], health={"1": health}
            )
            mind.process(tick, 2, 1)
            self.assertFalse(mind.accepted)
            return proposal(mind, 2, mind.character.emotion_at(2))

        baseline = response("suspect", None)["willingness"]
        self.assertGreater(response("suspect", "cooperation")["willingness"], baseline)
        self.assertGreater(response("suspect", None, 0.5)["willingness"], baseline)
        alarm = response("civilian", "downed")
        reassurance = response("civilian", "cooperation")
        self.assertGreater(alarm["pause"], reassurance["pause"])
        self.assertGreater(alarm["cower"], reassurance["cower"])
        self.assertLess(alarm["willingness"], reassurance["willingness"])

    def test_fractional_changes_survive_the_combat_frame(self):
        mind = Mind("contact", "suspect", "default", DEFAULTS | {"learning": 0})
        path = "/Game/Blueprints/AI/Archetypes/Core/Suspect_Common.Suspect_Common"
        native = dict(source="Archetype", asset=path)
        row = event("character", 1, stage="combat", eligible=True, nativeArchetype=native)
        mind.process(row, 0, 1)
        values = frame_values(frame(mind, 1, 0))
        cost = task_performance(mind, 0, mind.character.emotion_at(0))
        self.assertAlmostEqual(
            values["tracking"], -18 * (1 - cost.attention_stability), delta=0.005
        )
        self.assertTrue(-3 < values["tracking"] < 0)
        load = 0.55 * cost.load + 0.25 * (1 - cost.attention_stability)
        load += 0.20 * (1 - mind.character.emotion_at(0).composure)
        expected = 60 * load * (1 - 0.5 * mind.weapon_skill)
        self.assertAlmostEqual(values["cone"], expected, delta=0.005)
        self.assertTrue(0 < values["cone"] < 10)
        self.assertEqual(combat_step(values["cone"], 0, 10), values["cone"])
        self.assertEqual(combat_step(-0.25, -1, 6), -0.25)

    def test_injury_uses_remaining_acquisition_delay_only(self):
        mind = Mind("injured", "suspect", "default", DEFAULTS | {"learning": 0})
        mind.process(event("character", 1, stage="combat", eligible=True), 0, 1)

        def sample(seq, health):
            tick = event("shadowTick", seq, stages={"1": "combat"}, eligibleIds=[1], health=health)
            mind.process(tick, 1, 1)
            return combat_timing(mind, 1, mind.character.emotion_at(1))

        fit = sample(2, {})
        injured = sample(3, {"1": 0.5})
        cost = task_performance(mind, 1, mind.character.emotion_at(1))
        self.assertAlmostEqual(injured["settle"] - fit["settle"], 18 * (1 - cost.latency_cost))
        self.assertEqual(fit | {"settle": injured["settle"]}, injured)
        self.assertEqual(sample(4, {"1": -1}), fit)
        self.assertEqual(sample(5, {}), fit)
        self.assertFalse(mind.accepted)

    def test_officer_readiness_recovers_without_suspect_tuning(self):
        def exercise(settings):
            mind = Mind("officer", "swat", "default", DEFAULTS | settings)
            row = event("character", 1, stage="combat", officerKind="squad", eligible=True)
            mind.process(row, 0, 1)
            initial = frame_values(frame(mind, 1, 0))
            for t in range(1, 61):
                tick = event("shadowTick", t + 1, stages={"1": "combat"}, eligibleIds=[1])
                mind.process(tick, t, 1)
            loaded = frame_values(frame(mind, 1, 60))
            for t in (60, 240):
                mind.process(event("shadowTick", t + 2, stages={"1": "calm"}), t, 1)
            recovered = frame_values(frame(mind, 1, 240))
            self.assertNotIn("cone", loaded)
            for other in (initial, recovered):
                self.assertLess(loaded["turn"], other["turn"])
                self.assertGreater(loaded["settle"], other["settle"])
                self.assertLess(loaded["tracking"], other["tracking"])
            return loaded

        self.assertEqual(exercise({}), exercise(GAMEPLAY["presets"][3]))

    def test_combat_sampling_and_recovery(self):
        results = []
        for step in (0.25, 1, 3):
            m = Mind("same", "suspect", "default")
            m.process(event("character", 1, stage="combat", eligible=True), 0, 1)
            m.process(event("encounter", 2, stage="combat", eligible=True), 0, 1)
            initial = task_performance(m, 0, m.character.emotion_at(0))
            for i in range(1, int(60 / step) + 1):
                m.process(
                    event("shadowTick", i + 2, stages={"1": "combat"}, eligibleIds=[1]), i * step, 1
                )
            peak = task_performance(m, 60, m.character.emotion_at(60))
            self.assertLess(peak.motor_stability, initial.motor_stability)
            self.assertGreater(peak.latency_cost, initial.latency_cost)
            results.append(tuple(vars(peak).values()))
            self.assertEqual(m.character.experience_count, 1)
            self.assertEqual(m.accepted, 0)
            self.assertIsNone(combat_timing(m, 64, m.character.emotion_at(64)))
            m.process(event("shadowTick", 300, stages={"1": "calm"}, eligibleIds=[1]), 60, 1)
            m.process(event("shadowTick", 301, stages={"1": "calm"}, eligibleIds=[1]), 240, 1)
            recovered = task_performance(m, 240, m.character.emotion_at(240))
            self.assertLess(peak.motor_stability, recovered.motor_stability)
            self.assertLess(recovered.motor_stability, 1)
        for samples in zip(*results):
            self.assertLess(max(samples) - min(samples), 0.0005)

    def test_suspect_cone(self):
        def run(
            key="common", practice=None, identity="same", recall=True, learn=True, override=None
        ):
            m = Mind(identity, "suspect", "default")
            if practice is not None:
                m.practice = practice
            m.recall, m.character.learning = recall, learn
            path = f"/Game/Blueprints/AI/Archetypes/Core/Suspect_{key}.Suspect_{key}"
            native = dict(
                source="Archetype",
                asset=path,
                bAccuracyOverride=override is not None,
                Accuracy=override,
            )
            m.process(
                event(
                    "character", 1, stage="combat", eligible=True, nativeArchetype=native, stress=0
                ),
                0,
                1,
            )
            m.process(event("encounter", 2, stage="combat", eligible=True), 0, 1)

            def cone(t):
                return combat_timing(m, t, m.character.emotion_at(t))["cone"]

            proposals = [cone(0)]
            for t in range(1, 61):
                if t % 4 == 0:
                    m.process(
                        event("aggressiveStimulus", 2 * t + 1, eligible=True, stress=1 + t / 4),
                        t,
                        1,
                    )
                m.process(
                    event(
                        "shadowTick",
                        2 * t + 2,
                        stages={"1": "combat"},
                        exposed=[1],
                        eligibleIds=[1],
                    ),
                    t,
                    1,
                )
                proposals.append(cone(t))
            for t in range(61, 241):
                m.process(
                    event("shadowTick", 2 * t + 2, stages={"1": "calm"}, eligibleIds=[1]), t, 1
                )
            m.process(event("shadowTick", 483, stages={"1": "combat"}, eligibleIds=[1]), 241, 1)
            return m, proposals, cone(241)

        novice, high, recovered = run(practice=0.1)
        professional, trained, _ = run("professional", 0.9)
        self.assertEqual(novice.resilience, professional.resilience)
        self.assertGreater(high[-1], trained[-1])
        self.assertGreater(trained[-1], trained[0])
        self.assertLess(recovered, high[-1])
        self.assertTrue(all(0 <= v <= 60 for v in high + trained))
        self.assertEqual(run("terrorist", 0.1)[0].weapon_skill, novice.weapon_skill)
        self.assertGreater(run("twitchy", 0.1, override=0.5)[0].weapon_skill, novice.weapon_skill)
        self.assertEqual(set(run("unknown")[1]), {-1})
        ordinary, full, _ = run()
        self.assertEqual(run()[1], full)
        self.assertNotEqual(run(identity="s3")[0].weapon_skill, ordinary.weapon_skill)
        self.assertNotEqual(run(practice=0.1, identity="s3")[1], high)
        memory, recalled, _ = run(learn=False)
        self.assertFalse(memory.accepted)
        self.assertTrue(ordinary.accepted)
        self.assertNotEqual(run(recall=False, learn=False)[1], recalled)
        self.assertNotEqual(recalled, full)

    def test_visual_contact_reaches_alert_timing_before_the_next_tick(self):
        for learning in (0, 1):
            mind = Mind("contact", "suspect", "default", DEFAULTS | {"learning": learning})
            mind.process(event("character", 1, stage="alert", eligible=True), 1, 1)
            self.assertNotIn("\nK ", frame(mind, 1, 1))
            mind.process(event("visualContact", 2, localPlayer=True), 1.5, 1)
            self.assertIn("\nK 1 ", frame(mind, 1, 1.5))
            tick = event("shadowTick", 3, stages={"1": "alert"}, eligibleIds=[1])
            mind.process(tick, 2, 1)
            self.assertNotIn("\nK ", frame(mind, 1, 2))

    def test_contact_requires_current_evidence(self):
        m = Mind("safe", "suspect", "default")
        for i, (stage, contact, eligible, valid) in enumerate(
            (
                ("combat", False, True, True),
                ("alert", False, True, False),
                ("alert", True, True, True),
                ("alert", True, False, False),
                ("combat", False, False, False),
                (None, True, True, False),
                ("surrendered", True, True, False),
                ("inactive", True, True, False),
            )
        ):
            m.process(
                event(
                    "shadowTick",
                    i + 1,
                    stages={"1": stage},
                    engaged=[1],
                    eligibleIds=[1] if eligible else [],
                    contactIds=[1] if contact else [],
                ),
                i,
                1,
            )
            self.assertEqual(combat_timing(m, i, m.character.emotion_at(i)) is not None, valid)
        m.process(event("character", 10, stage="combat", eligible=True, protected=True), 10, 1)
        self.assertIsNone(combat_timing(m, 10, m.character.emotion_at(10)))

    def test_stress_forecast_requires_numeric_history_and_a_known_stage(self):
        for before, stage in ((True, "combat"), (1, [])):
            m = Mind("forecast", "suspect", "default")
            m.process(event("character", 1, stage="combat", eligible=True, stress=1), 1, 1)
            m.process(event("shadowTick", 2, stages={"1": "combat"}, eligibleIds=[1]), 2, 1)
            self.assertIn(DIRECTION, m.forecasts)
            row = event(
                "change",
                3,
                stage=stage,
                eligible=True,
                stressSource="native",
                previousStress=before,
                stress=2,
            )
            m.process(row, 3, 1)
            self.assertNotIn(DIRECTION, m.forecasts)
            self.assertEqual(m.accepted, 0)
            self.assertIsNone(native_outcome(1, row, DIRECTION, 2, {}, {"anchor": 1}))

    def test_pre_event_expectations_and_intervention_censoring(self):
        m = Mind("forecast", "suspect", "default")
        m.process(event("character", 1, stage="combat", eligible=True, stress=3), 0, 1)
        history = []
        for j, (before, after) in enumerate(((3, 4), (4, 5), (5, 4), (4, 3))):
            t = 3 * j + 1
            m.process(event("shadowTick", t + 1, stages={"1": "combat"}, eligibleIds=[1]), t, 1)
            prior = m.strain
            m.process(
                event(
                    "change",
                    t + 2,
                    stage="combat",
                    eligible=True,
                    stressSource="native",
                    previousStress=before,
                    stress=after,
                ),
                t + 1,
                1,
            )
            self.assertEqual(prior, m.strain)
            m.process(event("encounter", t + 3, stage="combat", eligible=True), t + 2, 1)
            history.append(m.strain)
        self.assertGreater(history[1], history[0])
        self.assertLess(history[-1], 0)
        self.assertGreater(m.decision[2].appraisal.familiarity, 0)
        estimate = m.character.expectation(DIRECTION)
        self.assertEqual(estimate.observations, 4)
        m.process(
            event(
                "responseAttempt",
                14,
                action="FocusTurnSpeed",
                proposalSeq=12,
                callOk=True,
                confirmed=True,
            ),
            13,
            1,
        )
        m.process(
            event(
                "change",
                15,
                stage="combat",
                eligible=True,
                stressSource="native",
                previousStress=3,
                stress=4,
            ),
            14,
            1,
        )
        self.assertEqual(estimate, m.character.expectation(DIRECTION))

    def test_recovery_requires_witness(self):
        mind = Mind("1", "civilian", "default")
        mind.process(event("character", 1), 1, 1)

        def cue(seq, expression, prior=None):
            row = event(
                "socialSignal",
                seq,
                sender=2,
                episode=seq,
                expression=expression,
                priorEpisode=prior,
                influenced=False,
                sense="sight",
            )
            return mind.process(row, seq, 1, "2")[1]

        self.assertIsNone(cue(2, "settledFace", 1))
        self.assertIsNotNone(cue(3, "distressFace"))
        self.assertIsNotNone(cue(4, "settledFace", 3))
        self.assertIsNone(cue(5, "settledFace", 3))

    def test_unknown_hesitation_does_not_select_onset(self):
        actor = Mind("1", "civilian", "default")
        actor.process(event("character", 1, stage="alert"), 1, 1)
        actor.character.learn(PAUSE_TARGETS["visualContact"][0], True)
        actor.process(event("visualContact", 2, eligible=True, hesitating=False), 2, 1)
        self.assertGreater(actor.pause_prior, 0)
        actor.process(event("visualContact", 3, eligible=True), 3, 1)
        self.assertEqual(actor.pause_prior, 0)
        actor.process(event("shadowTick", 4, stages={"1": "unknown"}), 4, 1)
        actor.process(event("shadowTick", 5), 5, 1)
        self.assertEqual(actor.stage, "unknown")

    def test_same_scan_cannot_resolve_a_forecast(self):
        actor = Mind("1", "civilian", "default")
        actor.process(event("character", 1), 1, 1)
        row = event(
            "socialSignal",
            2,
            sender=3,
            episode=1,
            expression="flight",
            sense="sight",
            influenced=False,
        ) | {"gameSeconds": 1}
        self.assertFalse(actor.process(row, 1, 1, "3")[2]["updated"])
        self.assertEqual(actor.character.expectation(WITNESS, witnessed=True).observations, 0)

    def test_witnessed_cue_predicts_independent_response(self):
        agent = Mind("a", "civilian", "default")
        agent.process(event("character", 1, eligible=True, stage="alert"), 1, 1)
        cue = event(
            "socialSignal",
            2,
            sender=2,
            sense="sight",
            expression="flight",
            influenced=False,
            episode=1,
            hesitating=False,
            eligible=True,
        )
        _, _, start = agent.process(cue, 2, 1, "b")
        key = PAUSE_TARGETS["socialSignal"][0]
        self.assertIn(key, start["forecasts"])
        sample = event("earlyResponse", 3, cueSeq=2, eligible=True, hesitating=True)
        _, _, update = agent.process(sample, 3, 1)
        self.assertEqual(
            (update["target"], update["forecastSeq"], update["witnessed"]), (key, 2, False)
        )
        self.assertTrue(native_outcome(1, sample, key, 2, cue, {}))
        self.assertIsNone(native_outcome(1, sample, key, 2, dict(cue, sender=1), {}))
        self.assertTrue(native_outcome(1, cue, WITNESS, 1, {}, {}))
        for invalid in (dict(cue, influenced=True), dict(cue, sense="sound"), dict(cue, sender=1)):
            self.assertIsNone(native_outcome(1, invalid, WITNESS, 1, {}, {}))
        self.assertGreater(agent.pause_prior, 0)
        self.assertFalse(agent.process(sample, 3, 1)[2]["updated"])
        agent.process(dict(cue, seq=4, gameSeconds=4, episode=2), 4, 1, "b")
        self.assertFalse(
            agent.process(dict(sample, cueSeq=4, seq=5, gameSeconds=5, eligible=False), 5, 1)[2][
                "updated"
            ]
        )


if __name__ == "__main__":
    unittest.main()
