import csv
import io
import json
import unittest
from datetime import UTC, datetime
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.data.missions import BY_KEY

from human_factor.reference.settings import DEFAULTS, RESEARCH
from human_factor.research.__main__ import cell, columns, fields, run
from human_factor.research.analysis import analyze
from human_factor.research.records import (
    canonical,
    checked,
    dataset,
    download,
    joined,
    pair_code,
    sha,
    validate,
)


def synthetic(participant, index, rating=None, arm="observational"):
    mission = f"{index:032x}"
    position = index if arm != "observational" else 0
    header = dict(
        RESEARCH["version"],
        participant=participant * 32,
        revision="f" * 32,
        mission=mission,
        condition=arm,
        first="A" if position else "",
        position=position,
    )
    if rating is not None:
        return dict(
            header,
            kind="survey",
            id="s-" + mission,
            linked=False,
            answers=dict(suspect=1, civilian="na", swat=None, immersion=4, overall=rating),
        )
    return dict(
        header,
        kind="mission",
        id=mission,
        build=RESEARCH["build"],
        map="gas",
        gameplay={k: v for k, v in DEFAULTS.items() if k != "doorPolicy"}
        | {"learning": int(arm != "A")},
        surveyDue=True,
        durationMs=30000,
        swatKilled=None,
        outcome="failed",
        deviation="none",
        counts=dict.fromkeys(RESEARCH["counts"], 0),
        intervals=dict.fromkeys(RESEARCH["intervals"], [0, None]),
        calibration=[[0, 0, 0, 0] for _ in range(5)],
    )


class Bucket:
    def __init__(self):
        self.data = {}
        self.gets = 0
        self.fail = False

    def add(self, row):
        key = f"records/{row['participant']}/{row['mission']}/{row['kind']}.json"
        self.data[key] = canonical(
            dict(
                record=row,
                sha256=sha(canonical(row)),
                ingested=int(datetime.now(UTC).timestamp() * 1000),
            )
        )

    def get_paginator(self, name):
        return self

    def paginate(self, Bucket, Prefix):
        for k, v in self.data.items():
            if k.startswith(Prefix):
                yield {"Contents": [dict(Key=k, ETag=sha(v), Size=len(v))]}
        if self.fail and Prefix == "records/":
            raise OSError()

    def get_object(self, Bucket, Key, IfMatch):
        self.gets += 1
        assert sha(self.data[Key]) == IfMatch
        return {"Body": io.BytesIO(self.data[Key])}


class Research(unittest.TestCase):
    def test_interrupted_missions_export_without_entering_paired_rates(self):
        bucket = Bucket()
        for i, arm in enumerate(("A", "B", "A"), start=1):
            row = synthetic("a", i, arm=arm)
            row["counts"].update(moves=4, rejectedMoves=1)
            if i != 2:
                row.update(outcome="interrupted", deviation="none" if i == 1 else "gap")
                with self.assertRaises(ValueError):
                    validate(row)
                row["surveyDue"] = False
            else:
                row["outcome"] = "completed"
            bucket.add(row)
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            download(root, bucket)
            run("export", root, "csv")
            with (root / "exports" / "missions.csv").open(newline="") as file:
                partial = [r for r in csv.DictReader(file) if r["mission.outcome"] == "interrupted"]
            self.assertEqual([r["mission.counts.moves"] for r in partial], ["4", "4"])
            report = analyze(joined(dataset(root)))
            self.assertEqual(report["knownResults"], 1)
            self.assertEqual(report["completionRate"], 1)
            self.assertEqual(report["outcomes"]["A/interrupted"], 2)
            self.assertEqual(report["behavior"]["rejectedPerMove"]["paired"], 0)

    def test_flat_keys_deduplicate_moves_and_honor_withdrawals(self):
        s3 = Bucket()
        row = synthetic("a", 1)
        s3.add(row)
        s3.add(synthetic("a", 1, 4) | {"linked": True})
        participant, mission = row["participant"], row["mission"]
        code = pair_code(participant, mission)
        base = f"records/2026-12-30_18-56-06Z_gas_{code}"
        for kind in ("mission", "survey"):
            old = f"records/{participant}/{mission}/{kind}.json"
            s3.data[f"{base}_{kind}.json"] = s3.data[old]
        s3.data[f"index/{participant}-{mission}.json"] = b"{}"
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            download(root, s3)
            self.assertEqual(len(dataset(root)), 2)
            self.assertEqual(len(list(joined(dataset(root)))), 1)
            catalog = json.loads((root / "catalog.json").read_bytes())
            self.assertTrue(all(k.startswith(base) for k in catalog))
            s3.data[f"withdrawals/{participant}.json"] = b"{}"
            s3.gets = 0
            download(root, s3)
            self.assertFalse(dataset(root))
            self.assertFalse(s3.gets)
            self.assertFalse(list((root / "research-cache").iterdir()))

    def test_flat_keys_match_content_and_hide_survey_only_map(self):
        row = synthetic("b", 2, 5)
        code = pair_code(row["participant"], row["mission"])
        key = f"records/2026-12-30_18-56-06Z_survey-only_{code}_survey.json"
        s3 = Bucket()
        s3.add(row)
        data = next(iter(s3.data.values()))
        self.assertEqual(checked(key, data)["record"], row)
        for bad in (
            key.replace(code, "f" * 20),
            key.replace("survey-only", "gas"),
            key.replace("_survey.json", "_mission.json"),
            key.replace("12-30", "02-30"),
        ):
            with self.assertRaises(ValueError):
                checked(bad, data)

    def test_records_accept_only_known_fields_and_values(self):
        self.assertEqual(set(BY_KEY), set(RESEARCH["missions"]))
        row = synthetic("a", 1)
        validate(row)
        for bad in (
            dict(ip="none"),
            dict(consent=0),
            dict(gameplay=row["gameplay"] | {"social": True}),
            dict(gameplay=row["gameplay"] | {"doorPolicy": 2}),
            dict(map="unknown"),
            dict(durationMs=-1),
        ):
            with self.subTest(change=bad), self.assertRaises(ValueError):
                validate(row | bad)
        self.assertEqual(cell(" =cmd"), "' =cmd")
        self.assertEqual(cell(None), "MISSING")

    def test_old_missions_keep_their_recorded_settings(self):
        row = synthetic("a", 1, arm="A")
        gameplay = row["gameplay"]
        del gameplay["redTeam"], gameplay["blueTeam"]
        gameplay["mode"] = 0
        with self.assertRaises(ValueError):
            validate(row)
        row["schema"] = 1
        validate(row, archived=True)
        record = dict(ingested="date", sha256="hash", record=row)
        exported = dict(zip(columns("mission"), fields(record, "mission"), strict=True))
        self.assertEqual(exported["gameplay.mode"], 0)
        self.assertEqual(exported["gameplay.redTeam"], "MISSING")
        for change in ({"mode": 2}, {"blueTeam": 0}, {"mode": True}):
            with self.assertRaises(ValueError):
                validate(row | {"gameplay": gameplay | change}, archived=True)

    def test_missing_measurements_require_a_gap(self):
        row = synthetic("a", 1)
        row.update(deviation="gap", counts=None, intervals=None, calibration=None, durationMs=None)
        validate(row)
        with self.assertRaises(ValueError):
            validate(row | {"deviation": "none"})
        with self.assertRaises(ValueError):
            validate(row | {"deviation": "shutdown"})

    def test_archived_semblance_records_keep_their_version(self):
        bucket = Bucket()
        mission = synthetic("a", 1) | RESEARCH["archivedVersions"][-1]
        bucket.add(mission)
        key, data = next(iter(bucket.data.items()))
        stored = checked(key, data, archived=True)
        self.assertEqual(stored["record"], mission)
        with self.assertRaises(ValueError):
            validate(mission)
        for change in ({"semblance": "0.0.0"}, {"consent": True}, {"protocol": 0}):
            bucket.add(mission | change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                checked(key, bucket.data[key], archived=True)
        survey = synthetic("a", 1, 4) | {"linked": True}
        with self.assertRaises(ValueError):
            list(joined([stored, {"record": survey}]))

    def test_replacement_cannot_pair_ratings_across_record_schemas(self):
        earlier = synthetic("a", 1, 2, "A") | {"schema": 1}
        current = synthetic("a", 2, 4, "B")
        validate(earlier, archived=True)
        validate(current)
        result = analyze(joined([{"record": earlier}, {"record": current}]))
        self.assertEqual(result["primary"]["paired"], 0)
        self.assertEqual(len(result["versions"]), 2)

    def test_compatible_queues_keep_their_original_build_out_of_current_exports(self):
        bucket = Bucket()
        bucket.add(synthetic("a", 1) | {"schema": 1})
        for i, mod in enumerate(("0.2.0", "0.2.1", "0.3.0"), start=3):
            previous = dict(schema=1, protocol=1, consent=1, mod=mod, semblance="0.9.1")
            self.assertIn(previous, RESEARCH["compatibleVersions"])
            record = synthetic("a", i) | previous
            bucket.add(record)
            with self.assertRaises(ValueError):
                validate(record)
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            bucket.add(synthetic("a", 2))
            download(root, bucket)
            self.assertEqual([d["record"]["mission"] for d in dataset(root)], [f"{2:032x}"])

    def test_old_study_cannot_enter_current_download_or_cached_exports(self):
        bucket = Bucket()
        bucket.add(synthetic("a", 1))
        bucket.add(synthetic("b", 2) | RESEARCH["archivedVersions"][0])
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaises(ValueError):
                download(root, bucket)
            key, data = bucket.data.popitem()
            download(root, bucket)
            name = sha(data) + ".json"
            (root / "research-cache" / name).write_bytes(data)
            (root / "catalog.json").write_bytes(canonical({key: name}))
            with self.assertRaises(ValueError):
                run("export", root, "csv")

            download(root, Bucket())
            run("export", root, "jsonl")
            run("export", root, "csv")
            run("analyze", root)
            out = root / "exports"
            self.assertEqual((out / "joined.jsonl").read_bytes(), b"")
            self.assertEqual(len((out / "missions.csv").read_text().splitlines()), 1)
            manifest = out / "manifest.json"
            self.assertEqual(json.loads(manifest.read_bytes())["records"], 0)
            manifest.write_bytes(canonical({"version": RESEARCH["archivedVersions"][0]}))
            with self.assertRaises(ValueError):
                run("validate", root)

    def test_download_resumes_and_removes_withdrawn_records(self):
        s3 = Bucket()
        s3.add(synthetic("a", 1))
        s3.add(synthetic("a", 1, 4) | {"linked": True})
        s3.add(synthetic("b", 2, 3))
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            s3.fail = True
            with self.assertRaises(OSError):
                download(root, s3)
            with self.assertRaises(ValueError):
                dataset(root)
            s3.fail = False
            download(root, s3)
            self.assertEqual(s3.gets, 3)
            self.assertEqual(len(list(joined(dataset(root)))), 2)
            run("export", root, "jsonl")
            export = root / "exports"
            self.assertFalse((export / "joined.csv").exists())
            self.assertEqual(len((export / "joined.jsonl").read_text().splitlines()), 2)
            run("export", root, "csv")
            with (export / "surveys.csv").open(newline="") as file:
                surveys = list(csv.DictReader(file))
            self.assertEqual(surveys[0]["survey.answers.civilian"], "NOT_APPLICABLE")
            for row in surveys:
                self.assertTrue(row["survey.ingested"].isdigit())
                self.assertRegex(row["survey.sha256"], r"^[a-f0-9]{64}$")
            with (export / "joined.csv").open(newline="") as file:
                unpaired = list(csv.DictReader(file))[1]
            self.assertEqual(unpaired["mission.sha256"], "MISSING")
            run("analyze", root)
            original = (export / "manifest.json").read_bytes()
            run("analyze", root)
            self.assertEqual(original, (export / "manifest.json").read_bytes())
            s3.data["withdrawals/" + "a" * 32 + ".json"] = b"{}"
            download(root, s3)
            self.assertEqual(s3.gets, 3)
            self.assertFalse((export / "surveys.csv").exists())
            self.assertEqual(len(dataset(root)), 1)
            download(root, s3)
            self.assertEqual(s3.gets, 3)
            self.assertFalse(dataset(root, datetime(2099, 1, 1, tzinfo=UTC)))

    def test_unmatched_surveys_and_modified_cache_entries(self):
        s3 = Bucket()
        s3.add(synthetic("a", 2, 3) | {"linked": True})
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            download(root, s3)
            self.assertEqual(analyze(list(joined(dataset(root))))["unmatchedLinkedSurveys"], 1)
            path = next((root / "research-cache").glob("*.json"))
            data = json.loads(path.read_bytes())
            data["record"]["answers"]["overall"] = 4
            path.write_bytes(canonical(data))
            with self.assertRaises(ValueError):
                dataset(root)

    def test_each_participant_has_one_vote_regardless_of_mission_count(self):
        rows = []
        for p, start, end in (("a", 1, 4), ("b", 4, 2), ("c", 3, 3)):
            for i in range(1, 101 if p == "a" else 3):
                row = synthetic(p, i, start if i % 2 else end, "A" if i % 2 else "B")
                validate(row)
                rows.append({"record": row})
        rows.append({"record": synthetic("d", 1, 2, "A")})
        result = analyze(list(joined(rows)))
        self.assertEqual(result["primary"]["paired"], 3)
        self.assertEqual(result["primary"]["higherShare"], 0.5)
        self.assertEqual(result["singleConditionParticipants"], 1)
        self.assertIsNone(result["completionRate"])
        self.assertNotIn("higherShare", analyze([])["primary"])
