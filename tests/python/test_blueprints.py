import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from human_factor.data import missions
from human_factor.data.overrides import COOLDOWN, MAPPED, WEIGHTS

from human_factor.assets import blueprints as bp
from human_factor.assets import presets, schema
from human_factor.assets.configuration import check_modes
from human_factor.assets.package import verify_blueprint
from human_factor.assets.serialization import decode, mapped_readback
from human_factor.assets.verification import APPLIED, PENDING, serialized

VEST = "Items/ArmorSuspects/SuspectExplosiveVest"


def fixture(asset):
    package = "/Game/Blueprints/" + asset
    generated = Path(asset).name + "_C"
    base = "/Script/Fixture.Parent"
    root = "/Script/CoreUObject.Object"
    imports = [
        dict(ObjectName=n, OuterIndex=i)
        for n, i in (
            ("BlueprintGeneratedClass", 0),
            ("/Script/Fixture", 0),
            ("Parent", -2),
            ("Default__Parent", -2),
        )
    ]
    exports = [
        dict(
            ObjectName=generated, ClassIndex=-1, OuterIndex=0, SuperStruct=-3, ClassDefaultObject=2
        ),
        dict(
            ObjectName="Default__" + generated,
            ClassIndex=1,
            OuterIndex=0,
            TemplateIndex=-4,
            ObjectFlags="RF_ClassDefaultObject",
            Data=[],
        ),
    ]
    objects = {
        root: dict(type="Class", super_struct=None, properties=[]),
        base: dict(
            type="Class",
            super_struct=root,
            properties=[],
            class_default_object="/Script/Fixture.Default__Parent",
        ),
        "/Script/Fixture.Default__Parent": {
            "class": base,
            "object_flags": "RF_ClassDefaultObject",
            "property_values": {},
        },
    }
    layouts = {}
    for name, fields in MAPPED[asset].items():
        if name == "CollisionCylinder":
            continue
        cls, data = generated, exports[1]["Data"]
        if name in ("Hearing Config", "Sight Config"):
            data = []
            cls = (
                "AISenseConfig_Hearing"
                if name == "Hearing Config"
                else "ReadyOrNotAISenseConfig_Sight"
            )
            imports.append(dict(ObjectName=cls, OuterIndex=-2))
            exports.append(
                dict(
                    ObjectName=name,
                    ClassIndex=-len(imports),
                    OuterIndex=2,
                    TemplateIndex=-4,
                    Data=data,
                )
            )
            objects["/Script/Fixture." + cls] = dict(type="Class", super_struct=base, properties=[])
        slots = []
        layouts[name] = dict(
            chain=[dict(name=n, module=None) for n in (cls, "Parent", "Object")], slots=slots
        )
        for i, (field, factor) in enumerate(reversed(fields.items())):
            kind = ("Bool" if type(factor) is bool else "Float") + "Property"
            prop = {
                "$type": kind + "Data",
                "Name": field,
                "ArrayIndex": 0,
                "Value": 10.0,
                "IsZero": False,
            }
            objects[base]["properties"].append(
                dict(name=field, type=kind, flags="CPF_Edit", array_dim=1)
            )
            slots.append(
                dict(
                    name=field,
                    kind=kind,
                    owner="Parent",
                    dimension=1,
                    element=0,
                    flags="CPF_Edit",
                    slot=5 + i,
                    index=len(objects[base]["properties"]) - 1,
                    prototype=json.dumps(prop),
                )
            )
            if field not in bp.OVERRIDES or field == "SightRadius":
                data.append(prop)
            else:
                objects["/Script/Fixture.Default__Parent"]["property_values"][field] = (
                    True if factor is False else 20.0
                )
    for layout in layouts.values():
        for layer in layout["chain"]:
            layer["count"] = len(objects[base]["properties"]) if layer["name"] == "Parent" else 0
    return dict(FolderName=package, Imports=imports, Exports=exports), layouts, objects


class BlueprintOverrides(unittest.TestCase):
    def test_incomplete_class_export(self):
        with TemporaryDirectory() as folder, patch("subprocess.run") as run:
            file = Path(folder) / "Actor.uasset"
            root = {"ObjectName": "Actor_C", "SuperStruct": -1}

            def export(args, **kwargs):
                args[3].write_text(json.dumps({"Exports": [root]}))
                root["ClassDefaultObject"] = 2

            run.side_effect = export
            self.assertEqual(decode(file, "editor", "map")["Exports"][0]["ClassDefaultObject"], 2)
            self.assertEqual(run.call_count, 2)
            del root["SuperStruct"]
            with self.assertRaisesRegex(ValueError, "Actor_C"):
                decode(file, "editor", "map")

    def test_native_template_without_jmap(self):
        asset = VEST
        doc, layouts, _ = fixture(asset)
        doc["Imports"][1]["ObjectName"] = "/Script/ReadyOrNot"
        doc["Imports"][2]["ObjectName"] = "ExplosiveVest"
        doc["Imports"][3]["ObjectName"] = "Default__ExplosiveVest"
        (layout,) = layouts.values()
        layout["chain"][0]["module"] = doc["FolderName"]
        layout["chain"][1].update(name="ExplosiveVest", module="/Script/ReadyOrNot")
        layout["chain"][2]["module"] = "/Script/CoreUObject"
        for field in layout["slots"]:
            field["owner"] = "ExplosiveVest"
        item = dict(input=bp.INPUTS[asset], properties=[])
        self.assertEqual(bp.tune_exports(doc, asset, 1, audit=item, schemas=layouts), 2)
        hit, delay = item["properties"]
        self.assertIs(hit["original"], False)
        self.assertEqual(delay["original"], 0.0)
        self.assertTrue(all(p["IsZero"] for p in doc["Exports"][1]["Data"]))
        doc["Exports"][1]["Data"].clear()
        doc["Imports"][3]["ObjectName"] = "Default__Other"
        with self.assertRaises(bp.DefaultsRequired):
            bp.tune_exports(doc, asset, 1, audit=item, schemas=layouts)

    def test_inherited_and_inserted(self):
        inserted = set()
        for asset in MAPPED:
            doc, layouts, objects = fixture(asset)
            item = dict(
                path=str(bp.BLUEPRINTS / asset),
                method="mapped",
                input=bp.INPUTS[asset],
                properties=[],
            )
            bp.tune_exports(doc, asset, 1, audit=item, schemas=layouts, objects=objects)
            for e in doc["Exports"]:
                if layout := layouts.get(e["ObjectName"]):
                    schema.slot_order(e["Data"], layout["slots"])
            serialized(item)
            for p in item["properties"]:
                if p["status"] != PENDING:
                    continue
                p["status"] = APPLIED
                p["readback"] = mapped_readback(doc, p)
                if not p["present"]:
                    inserted.add(p["property"])
                if p["property"] == "SightRadius":
                    self.assertEqual(p["readback"], 10.5)
                if p["property"] == "bShouldExplodeOnHit":
                    self.assertIs(p["readback"], False)
                    self.assertTrue(
                        next(f for f in doc["Exports"][1]["Data"] if f["Name"] == p["property"])[
                            "IsZero"
                        ]
                    )
            item.update(
                document="fixture",
                schemaDigest=bp.expected_schema(asset, ()),
                schemaVerified=True,
                classDefaultObject=schema.object_path(doc, 2),
                parentClass=schema.object_path(doc, -3),
            )
            audit = dict(
                blueprintVersion=3,
                mappings="fixture",
                jmap="fixture",
                probe="fixture",
                strength=1,
                options=[],
                files={item["path"] + ".uasset": "fixture"},
            )
            verify_blueprint(item, asset, audit)
            field = next(p for p in item["properties"] if p["required"])
            field.update(required=False, status="Missing")
            with self.assertRaises(ValueError):
                verify_blueprint(item, asset, audit)
        self.assertEqual(inserted, bp.OVERRIDES - {"SightRadius"})

    def test_reject_ambiguous_or_invalid_schema(self):
        for change, error in (
            ("duplicate", "ambiguous JMAP declaration"),
            ("wrong type", "incompatible reflected owner"),
            ("array", "incompatible reflected owner"),
            ("transient", "incompatible serialization flags"),
            ("unknown", "ExplosionDamageDelay"),
            ("duplicate slot", "ambiguous USMAP declaration"),
        ):
            with self.subTest(change=change):
                doc, layouts, objects = fixture(VEST)
                (layout,) = layouts.values()
                members = objects["/Script/Fixture.Parent"]["properties"]
                if change == "duplicate":
                    members.append(members[-1])
                elif change == "wrong type":
                    members[-1]["type"] = "IntProperty"
                elif change == "array":
                    members[-1]["array_dim"] = 2
                elif change == "transient":
                    members[-1]["flags"] = "CPF_Transient"
                elif change == "unknown":
                    objects["/Script/Fixture.Default__Parent"]["property_values"].clear()
                else:
                    layout["slots"].append(layout["slots"][-1])
                layout["chain"][1]["count"] = sum(p["array_dim"] for p in members)
                item = dict(input=bp.INPUTS[VEST], properties=[])
                with self.assertRaisesRegex(ValueError, error):
                    bp.tune_exports(doc, VEST, 1, audit=item, schemas=layouts, objects=objects)

    def test_missing_and_zero_are_distinct(self):
        asset = VEST
        doc, layouts, objects = fixture(asset)
        values = objects["/Script/Fixture.Default__Parent"]["property_values"]
        values["ExplosionDamageDelay"] = 0.0
        item = dict(input=bp.INPUTS[asset], properties=[])
        bp.tune_exports(doc, asset, 1, audit=item, schemas=layouts, objects=objects)
        delay = next(p for p in item["properties"] if p["property"] == "ExplosionDamageDelay")
        self.assertEqual(mapped_readback(doc, delay), 0.0)
        self.assertEqual(delay["modification"], "inserted override")

    def test_lost_sight_radius_cannot_be_smaller_than_sight_radius(self):
        asset = "Characters/AI/BP_SWAT_GOAP_Controller"
        doc, layouts, objects = fixture(asset)
        objects["/Script/Fixture.Default__Parent"]["property_values"]["LoseSightRadius"] = 9.0
        item = dict(input=bp.INPUTS[asset], properties=[])
        with self.assertRaisesRegex(ValueError, "hysteresis"):
            bp.tune_exports(doc, asset, 1, audit=item, schemas=layouts, objects=objects)

    def test_vanilla_capture(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "UE4SS.log"
            prefix = "[HF-vanilla] fixture "
            key = ("target", "parent", "field")
            reading = prefix + "default\t" + "\t".join(key)
            capture = prefix + "begin\n" + reading + "\t1\t0\n" + reading + "\t2\t0\n"
            for encoding in ("utf-8", "utf-8-sig", "utf-16"):
                path.write_text(capture, encoding=encoding)
                self.assertEqual(schema.probe_values(path, "fixture"), {key: 0})
            with self.assertRaises(ValueError):
                schema.probe_values(path, "other")
            path.write_text(capture + reading + "\t01\t0\n")
            with self.assertRaisesRegex(ValueError, "Invalid probe sample"):
                schema.probe_values(path, "fixture")
            path.write_text(capture + reading + "\t3\t42\n")
            with self.assertRaises(ValueError):
                schema.probe_values(path, "fixture")


class AssetDefinitions(unittest.TestCase):
    def test_native_options_and_pressure_weights(self):
        audit = {}
        actions = presets.inventory(audit)
        for name in ("AP_AvoidDanger", "AP_RegroupPreCombat"):
            self.assertEqual(audit["presets"][name]["references"], ["Suspect_Tactical"])
        for name in ("AP_AvoidDanger", "AP_RegroupPreCombat", "AP_Hide", "AP_FallbackToZone"):
            base = actions[name][2]
            self.assertTrue(base < WEIGHTS[name] <= 1.25 * base)
        noise = "AC_ExposedToAggressiveNoise_C"
        death = "AC_RecentFriendlyDeath_C"
        for name, fields in (
            ("AP_GiveUp", {noise: 0.5, death: 1.0}),
            ("AP_HesitateMove_Civ", {noise: 0.75}),
        ):
            vanilla = actions[name][2]
            original = dict(fields, Weight=vanilla)
            for strength in (0, 1):
                edits = dict(
                    presets.action_edits(name, vanilla, strength, original, {"properties": []})
                )
                if strength:
                    self.assertEqual(edits.keys(), original.keys())
                    for key in fields:
                        self.assertGreater(edits[key], original[key])
                else:
                    self.assertFalse(edits)

    def test_mapped_preset_checks_source_before_decoding(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        path = root / presets.PRESETS / "AP_Rally"
        path.parent.mkdir(parents=True)
        path.with_suffix(".uasset").write_bytes(b"unknown revision")
        path.with_suffix(".uexp").touch()
        with (
            patch.object(presets, "WEIGHTS", {"AP_Rally": WEIGHTS["AP_Rally"]}),
            self.assertRaisesRegex(ValueError, "source fingerprint"),
        ):
            presets.patch_assets(root, root / "out", 1, "editor", "mappings")

    def test_mapped_routine_timing(self):
        def prop(key, kind, value):
            return {"Name": key, "$type": kind + "PropertyData", "Value": value}

        for name in (
            *presets.MAPPED_ACTIONS,
            "AP_WorldAction",
            "AP_Investigate",
            "AP_InvestigateSameRoom",
            "AP_Regroup_HostileCiv",
        ):
            weight = presets.inventory()[name][2] if name in WEIGHTS else None
            cooldown = prop("Cooldown", "Float", 4.0)
            enabled = prop("bUseCooldown", "Bool", True)
            props = [cooldown, enabled, prop("bCooldownFromConfig", "Bool", False)]
            if weight or name == "AP_WorldAction":
                props.append(prop("Weight", "Float", weight or 100))
            if name == "AP_Regroup_HostileCiv":
                props.append(prop("Weight", "Float", "+0"))
            doc = dict(
                Imports=[dict(ObjectName="AIActionPresetData")],
                Exports=[
                    dict(
                        ObjectName=name,
                        OuterIndex=0,
                        ClassIndex=-1,
                        Data=[prop("Action", "Struct", props)],
                    )
                ],
            )
            self.assertGreater(presets.mapped_action(doc, name, weight, 1), 0)
            if name in COOLDOWN:
                self.assertNotEqual(cooldown["Value"], 4)
            if name == "AP_Regroup_HostileCiv":
                self.assertEqual(props[-1]["Value"], "+0")
                props[-1]["Value"] = 1
                with self.assertRaises(ValueError):
                    presets.mapped_action(doc, name, weight, 1)
            if name == "AP_WorldAction":
                self.assertEqual(props[-1]["Value"], 100)
                enabled["Value"] = False
                self.assertEqual(presets.mapped_action(doc, name, weight, 1), 0)

    def test_mission_and_export_identity(self):
        sections = {
            key: profile.key
            for key, profile in missions.SCENARIOS.items()
            if profile.key != "hotel"
        }

        def check():
            check_modes(
                dict(
                    level="Standard",
                    sections=sections,
                    missingModes=sorted(missions.SCENARIOS.keys() - sections.keys()),
                )
            )

        check()
        del sections["ron_hospital_barricadedsuspects_core"]
        with self.assertRaisesRegex(ValueError, "missing base"):
            check()
        self.assertIsNone(missions.resolve("/game/readyornot/level/other/RoN_Hotel_Raid_Core"))
        self.assertIsNone(missions.scenario("ron_gas_bombthreat"))
        self.assertEqual(missions.scenario("ron_hospital_bomb_threat_core").key, "hospital")
        for path, profile in missions.ALIASES.items():
            self.assertEqual(missions.resolve(path), profile)
        asset = next(k for k in MAPPED if k.endswith("CyberneticsSwat_V2"))
        name, fields = next(iter(MAPPED[asset].items()))
        export = dict(
            ObjectName=name,
            OuterIndex=0,
            ClassIndex=-1,
            Data=[{"Name": k, "$type": "FloatPropertyData", "Value": 20} for k in fields],
        )
        doc = dict(
            Imports=[dict(ObjectName="BlueprintGeneratedClass")],
            Exports=[export, dict(ObjectName=name[9:], OuterIndex=0, ClassIndex=-1)],
        )
        with self.assertRaises(ValueError):
            bp.tune_exports(doc, asset, 1)
        export["ClassIndex"] = 2
        self.assertEqual(bp.tune_exports(doc, asset, 1), 4)
