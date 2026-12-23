import csv
import re
import struct
import subprocess
from pathlib import Path

from human_factor.data.overrides import COMMIT, CONSIDERATIONS, COOLDOWN, TIMING_ONLY, WEIGHTS

from human_factor.resources import INVENTORY

from . import serialization, verification
from .serialization import package_index, property_named, single, typed
from .verification import FAILED, INHERITED, MISSING, PENDING, SAME, SKIP, UNSUPPORTED, record

PRESETS = Path("ReadyOrNot/Content/Blueprints/AI/ActionPresets")

# Unconfirmed enum ordinals require asset mappings
MAPPED_ACTIONS = {"AP_Rally", "AP_Regroup"}
# UAssetGUI writes this zero as a signed string
TIMING_PRIORITIES = {"AP_WorldAction": 100, "AP_Regroup_HostileCiv": "+0"}
ACTION_TYPES = {
    "HardCover": 3,
    "MoveToCover": 4,
    "Hide": 5,
    "HideExit": 6,
    "Surrender": 7,
    "Flee": 12,
    "Flank": 14,
    "Reposition": 18,
    "Investigate": 20,
    "Custom": 30,
}


def inventory(audit=None):
    with INVENTORY.open(encoding="utf-8-sig", newline="") as stream:
        reader = csv.DictReader(stream)
        if reader.fieldnames != [
            "preset",
            "group",
            "action",
            "class",
            "references",
            "weight",
            "package",
            "sha256",
        ]:
            raise ValueError("Unexpected action preset columns")
        rows = {}
        for row in reader:
            name = row["preset"]
            if (
                None in row
                or not name
                or name in rows
                or row["package"] != "/Game/Blueprints/AI/ActionPresets/" + name
                or not re.fullmatch("[0-9a-f]{64}", row["sha256"] or "")
            ):
                raise ValueError(f"Invalid or duplicate preset for build 155543: {name}")
            rows[name] = row
    if len(rows) != 91:
        raise ValueError("Expected 91 presets for build 155543")
    presets = {
        name: (
            None if name in MAPPED_ACTIONS else ACTION_TYPES[row["action"]],
            row["class"],
            float(row["weight"]),
            row["sha256"],
        )
        for name, row in rows.items()
        if name in WEIGHTS
    }
    if audit is not None:
        audit["presets"] = {
            name: dict(
                group=row["group"],
                sha256=row["sha256"],
                references=[x.strip() for x in row["references"].split(",") if x.strip()],
                policy="weight"
                if name in WEIGHTS
                else "explicit timing only"
                if name in TIMING_ONLY
                else "native",
            )
            for name, row in rows.items()
        }
        if (
            any(
                name not in rows or rows[name]["weight"]
                for name in TIMING_ONLY - {"AP_WorldAction"}
            )
            or "AP_WorldAction" not in rows
            or float(rows["AP_WorldAction"]["weight"]) != 100
        ):
            raise ValueError("Unexpected timing-only inventory")
    if presets.keys() != WEIGHTS.keys():
        raise ValueError("Incomplete action preset inventory")
    return presets


def action_edits(name, vanilla, strength, fields, audit, unavailable=None, indices=None):
    unavailable = unavailable or {}
    if vanilla is not None and (
        "Weight" not in fields or single(fields["Weight"]) != single(vanilla)
    ):
        record(audit, "Action.Weight", MISSING if "Weight" not in fields else FAILED, True)
        raise ValueError(f"{name}: expected explicit vanilla Action.Weight")
    considerations = CONSIDERATIONS.get(name, {})
    scales = {
        "CommitTime": COMMIT.get(name, 1),
        "Cooldown": COOLDOWN.get(name, 1),
        **considerations,
    }
    if vanilla is not None:
        scales["Weight"] = WEIGHTS[name] / vanilla
    if name == "AP_Cover_Precombat":
        for key, base in fields.items():
            if key.startswith("consideration-"):
                _, slot, kind = key.split("-", 2)
                record(
                    audit,
                    f"Action.Considerations[{slot}].Weight ({kind})",
                    SKIP,
                    original=base,
                    reason="unverified_cover_scoring",
                    export=name,
                )
        if not any(key.startswith("consideration-") for key in fields):
            record(
                audit, "Action.Considerations[].Weight", unavailable.get("Considerations", MISSING)
            )
    for field, scale in scales.items():
        if scale == 1 and field in ("CommitTime", "Cooldown"):
            continue
        path = "Action." + field
        if field in considerations:
            index = (indices or {}).get(field)
            path = (
                f"Action.Considerations[{index}].Weight ({field})"
                if index is not None
                else f"Action.Considerations[{field}].Weight"
            )
        if field not in fields:
            default = SKIP if field in ("Cooldown", "CommitTime") else MISSING
            record(audit, path, unavailable.get(field, default), export=name)
            continue
        base = fields[field]
        if type(base) not in (int, float) or not 0 <= base <= 600 or not 0.75 <= scale <= 1.25:
            raise ValueError(f"{name}: invalid {field}")
        value = single(base * (1 + strength * (scale - 1)))
        original = single(base)
        status = SAME if value == original else PENDING
        record(audit, path, status, field == "Weight", original, value, export=name, key=field)
        if status == PENDING:
            yield field, value


def patch_assets(source, stage, strength, editor=None, mappings=None, audit=None):
    catalog = audit if audit is not None else {"assets": []}
    targets = inventory(catalog)
    for name in sorted(TIMING_ONLY):
        targets[name] = (None, None, None, catalog["presets"][name]["sha256"])
    if catalog.get("inspect"):
        discover_presets(source, editor, mappings, catalog)
    for name, schema in targets.items():
        _, _, vanilla, digest = schema
        path = source / PRESETS / name
        if vanilla is None and not any(
            path.with_suffix(ext).exists() for ext in (".uasset", ".uexp")
        ):
            item = verification.asset_record(catalog, PRESETS / name, None, "unavailable")
            record(item, "Action", MISSING, reason="optional_package_absent")
            continue
        item = verification.asset_record(catalog, PRESETS / name, None, "direct")
        if not editor or not mappings:
            raise ValueError(f"{name}: preset edits require mapped verification")
        considerations = CONSIDERATIONS.get(name, {})
        omitted, indices = {}, {}
        offsets = None
        if schema[0] is not None:
            header, data, _ = serialization.asset_bytes(path, expected=digest, item=item)
            try:
                offsets = serialization.action_fields(
                    name, header, data, schema, considerations, omitted, indices
                )
            except (ValueError, struct.error, IndexError):
                pass
        if offsets is None:
            item["method"] = "mapped"
            serialization.mapped_package(
                source,
                stage,
                PRESETS / name,
                editor,
                mappings,
                lambda doc: mapped_action(doc, name, vanilla, strength, item),
                item,
                expected=digest,
            )
            continue
        fields = {key: struct.unpack_from("<f", data, pos)[0] for key, pos in offsets.items()}
        mapped = dict(properties=[])
        mapped_action(
            serialization.decode(path.with_suffix(".uasset"), editor, mappings),
            name,
            vanilla,
            strength,
            mapped,
        )
        edits = {
            field: struct.pack("<f", value)
            for field, value in action_edits(
                name, vanilla, strength, fields, item, omitted, indices
            )
        }

        def changes(plan):
            return {
                p["path"]: (p["original"], p["requested"])
                for p in plan["properties"]
                if p["status"] == PENDING
            }

        direct, decoded = changes(item), changes(mapped)
        if direct != decoded:
            item["timingReview"] = {"direct": direct, "mapped": decoded}
            raise ValueError(f"{name}: mapped and direct edit plans disagree")
        item["mappedAgreement"] = True
        changed = bytearray(data)
        for field, packed in edits.items():
            offset = offsets[field]
            changed[offset : offset + 4] = packed
        if serialization.action_fields(name, header, changed, schema, considerations) != offsets:
            raise ValueError(f"{name}: changed layout")
        target = stage / PRESETS / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.with_suffix(".uasset").write_bytes(header)
        target.with_suffix(".uexp").write_bytes(changed)
        serialization.companions(path, target)
        check = bytearray(target.with_suffix(".uexp").read_bytes())
        for field, expected in edits.items():
            pos = offsets[field]
            if check[pos : pos + 4] != expected:
                raise ValueError(f"{name}: readback failed for {field}")
            check[pos : pos + 4] = data[pos : pos + 4]

        if check != data or target.with_suffix(".uasset").read_bytes() != header:
            raise ValueError(f"{name}: unrelated bytes changed")
        for prop in item["properties"]:
            if prop["status"] in (PENDING, SAME):
                prop["offset"] = offsets[prop["key"]]
        verification.serialized(item)


def consideration_class(document, reference, owner):
    if not typed(reference, "Object"):
        return None
    index = package_index(reference["Value"])
    if not 1 <= index <= len(document["Exports"]):
        raise ValueError("Invalid consideration reference")
    entry = document["Exports"][index - 1]
    if package_index(entry["OuterIndex"]) != owner or index == owner:
        raise ValueError("Consideration outside preset")
    return serialization.imported_class(document, entry)


def action_properties(document, name):
    root = serialization.checked_export(document, name)
    if serialization.imported_class(document, root) != "AIActionPresetData":
        raise ValueError(f"{name}: unexpected preset class")
    action = property_named(root["Data"], "Action")
    if not typed(action, "Struct") or not isinstance(action["Value"], list):
        raise ValueError(f"{name}: no serialized Action struct")
    return root, action["Value"]


def discover_presets(source, editor, mappings, audit):
    audit["discovery"] = findings = {}
    for name, spec in audit["presets"].items():
        if spec["policy"] != "native":
            continue
        path = source / PRESETS / name
        try:
            if serialization.asset_bytes(path)[2] != spec["sha256"]:
                findings[name] = dict(reason="revision_mismatch")
                continue
            document = serialization.decode(path.with_suffix(".uasset"), editor, mappings)
            _, props = action_properties(document, name)
            fields = {}
            for key in (
                "Weight",
                "Cooldown",
                "CommitTime",
                "Considerations",
                "Gates",
                "ActionType",
                "ScoreThreshold",
                "bContinueBetweenAwarenessStates",
                "bCommitUntilEnd",
                "bCanInterruptAnyAction",
                "bDisableActionWhenFailedToConsider",
                "VoiceLineOnActionBegin",
            ):
                prop = property_named(props, key)
                if prop:
                    fields[key] = dict(type=prop.get("$type"))
                    value = prop.get("Value")
                    if type(value) in (int, float, bool):
                        fields[key]["value"] = value
                    elif isinstance(value, list):
                        fields[key]["count"] = len(value)
            findings[name] = dict(explicit=fields, reason="native_selection_unverified")
        except FileNotFoundError:
            findings[name] = dict(reason="optional_package_absent")
        except (ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
            findings[name] = dict(reason="unreadable_layout", detail=str(error))


def mapped_action(document, name, vanilla, strength, audit=None):
    root, props = action_properties(document, name)
    fields, unavailable, indices = {}, {}, {}
    weight = property_named(props, "Weight")
    if vanilla is None:
        if name in TIMING_PRIORITIES:
            if not typed(weight, "Float") or weight["Value"] != TIMING_PRIORITIES[name]:
                raise ValueError(f"{name}: unexpected action priority")
        elif name not in TIMING_ONLY or weight is not None:
            raise ValueError(f"{name}: unexpected explicit weight")
    elif not typed(weight, "Float") or type(weight["Value"]) not in (int, float):
        record(audit, "Action.Weight", MISSING if weight is None else UNSUPPORTED, True)
        raise ValueError(f"{name}: missing or unsupported weight")
    else:
        fields["Weight"] = weight
    for key, flags in (
        ("CommitTime", {"bCommitUntilEnd": False, "bCommitTimeFromConfig": False}),
        ("Cooldown", {"bUseCooldown": True, "bCooldownFromConfig": False}),
    ):
        prop = property_named(props, key)
        checks = [(property_named(props, flag), expected) for flag, expected in flags.items()]
        if not prop:
            unavailable[key] = MISSING
        elif (
            not typed(prop, "Float")
            or type(prop.get("Value")) not in (int, float)
            or any(
                p and (not typed(p, "Bool") or type(p.get("Value")) is not bool) for p, _ in checks
            )
        ):
            unavailable[key] = UNSUPPORTED
        elif any(not p for p, _ in checks):
            unavailable[key] = INHERITED
        elif any(p["Value"] is not expected for p, expected in checks):
            unavailable[key] = SKIP
        else:
            fields[key] = prop
    wanted = CONSIDERATIONS.get(name, {})
    if wanted or name == "AP_Cover_Precombat":
        array = property_named(props, "Considerations")
        if not typed(array, "Array") or not isinstance(array.get("Value"), list):
            unavailable.update(
                dict.fromkeys([*wanted, "Considerations"], UNSUPPORTED if array else MISSING)
            )
        else:
            owner = document["Exports"].index(root) + 1
            references = set()
            for i, item in enumerate(array["Value"]):
                path = f"Action.Considerations[{i}].Weight"
                if not typed(item, "Struct") or not isinstance(item.get("Value"), list):
                    record(audit, path, UNSUPPORTED)
                    continue
                ref = property_named(item["Value"], "Type")
                kind = consideration_class(document, ref, owner)
                if kind:
                    index = package_index(ref["Value"])
                    if index in references:
                        raise ValueError(f"{name}: repeated consideration reference")
                    references.add(index)
                weight = property_named(item["Value"], "Weight")
                if (
                    not kind
                    or not typed(weight, "Float")
                    or type(weight.get("Value")) not in (int, float)
                ):
                    record(audit, path, MISSING if not weight else UNSUPPORTED)
                    continue
                if kind in wanted:
                    if kind in fields:
                        raise ValueError(f"{name}: duplicate consideration {kind}")
                    fields[kind] = weight
                    indices[kind] = i
                elif name == "AP_Cover_Precombat":
                    fields[f"consideration-{i}-{kind}"] = weight
    edits = dict(
        action_edits(
            name,
            vanilla,
            strength,
            {k: v["Value"] for k, v in fields.items()},
            audit,
            unavailable,
            indices,
        )
    )
    for field, value in edits.items():
        fields[field]["Value"] = value
    return len(edits)
