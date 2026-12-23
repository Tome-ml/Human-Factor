import hashlib
import json
import re
import subprocess
from functools import cache
from pathlib import Path

from human_factor.data.overrides import MAPPED

from . import schema, serialization, verification
from .serialization import imported_class, package_index, single
from .verification import DISABLED, FAILED, MISSING, PENDING, SAME

BLUEPRINTS = Path("ReadyOrNot/Content/Blueprints")
INPUTS = {
    "Characters/AI/BP_SWAT_GOAP_Controller": "b11ee4daa9ca90c3a3a3395a158c1f92ca0a6f10137a7ffe8f51840ea649c35b",
    "Characters/AI/CyberneticsSwat_V2": "c1b34e5e7b895a4c52927ebc2924917038d40c4c460c48193feddab7cdb99d5a",
    "Items/ArmorSuspects/SuspectExplosiveVest": "e2de0037bd10b1995715b09a6207b918866cf1f8641f213d99a5c83d04b40b8a",
}
ARCHIVE = "5746f753d273d902abd787eda5c3ddc7dcce5e5040add3536a383b51e4d63dd0"
# UE4SS 30afe5ff and both USMAPs agree on build 155543 layouts
LAYOUTS = {
    "Characters/AI/BP_SWAT_GOAP_Controller": "37b7ae54327a07132e9f408839111647621b66bd7d1bedb9340cc90139206003",
    "Characters/AI/CyberneticsSwat_V2": "25f0f97400b3ccb9ec7e679fbb6fa40b653caa836f4457c7eb50be9243c5ec80",
    "Items/ArmorSuspects/SuspectExplosiveVest": "b4a00a6a9155066a19f8edaeb5f9a262e33998afbaea9b4f397c2f2d1a01cc15",
}
DEFAULTS = {
    "/Script/ReadyOrNot.Default__SWATController:Sight Config": {"LoseSightRadius": 3500.0},
    "/Script/ReadyOrNot.Default__SWATCharacter": {
        "FocusTurnSpeed": 6.0,
        "TurnDegreesPerSecond": 60.0,
    },
    "/Script/ReadyOrNot.Default__ExplosiveVest": {
        "bShouldExplodeOnHit": False,
        "ExplosionDamageDelay": 0.0,
    },
}
OVERRIDES = {
    "SightRadius",
    "LoseSightRadius",
    "FocusTurnSpeed",
    "TurnDegreesPerSecond",
    "bShouldExplodeOnHit",
    "ExplosionDamageDelay",
}
OPTIONAL = {"LoSHearingRange", "ActorRotationInterpStandingSpeed", "ActorRotationInterpMovingSpeed"}


def inspect_references(source, packages, editor, mappings, audit):
    result = audit["references"] = {}
    action_lists = {
        prefix + "Actions"
        for prefix in (
            "Alert",
            "Unalert",
            "Suspicious",
            "Continuous",
            "CombatMove",
            "Trait",
            "Squad",
        )
    }
    overrides = {
        "bAccuracyOverride",
        "Accuracy",
        "bMoraleOverride",
        "MinMorale",
        "MaxMorale",
        "bOverrideHealth",
        "Health",
        "bOverrideSuspectAccuracy",
        "SuspectAccuracy",
        "bOverrideShrinkAccuracyConeAtRangeScale",
        "ShrinkAccuracyConeAtRangeScale",
        "bOverrideStressUntilWeaponRaise",
        "StressUntilWeaponRaise",
        "bCanRoam",
        "bIsUnique",
    }
    for package in sorted(packages):
        path = source / package
        try:
            doc = serialization.decode(path, editor, mappings)
            imports = doc["Imports"]
            exports = doc["Exports"]
            report = result[package] = dict(
                groups={}, overrides=[], unresolved=0, fingerprint=verification.fingerprint(path)
            )

            def walk(value, group=None, location=""):
                if isinstance(value, list):
                    for i, child in enumerate(value):
                        walk(child, group, f"{location}/{i}")
                elif isinstance(value, dict):
                    name = value.get("Name")
                    if name in action_lists:
                        group = name
                    if name in overrides and type(value.get("Value")) in (bool, int, float):
                        report["overrides"].append([location, name, value["Value"]])
                    if name in (
                        "Preset",
                        "Archetype",
                        "GameModeArchetypeOverride",
                    ) and serialization.typed(value, "Object"):
                        index = package_index(value["Value"])
                        if -len(imports) <= index < 0:
                            entry = imports[-index - 1]
                        elif 0 < index <= len(exports):
                            entry = exports[index - 1]
                        else:
                            report["unresolved"] += 1
                            return
                        refs = report["groups"].setdefault(group or name, [])
                        refs.append([location, entry["ObjectName"]])
                    for key, child in value.items():
                        if isinstance(child, (list, dict)):
                            walk(child, group, location + "/" + key)

            walk(exports)
        except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError) as error:
            result[package] = dict(unavailable=str(error))


def blueprint_owner(document, asset, export):
    name = export["ObjectName"]
    generated = asset.rsplit("/", 1)[-1] + "_C"
    defaults = "Default__" + generated
    exports = document["Exports"]

    def identity(label):
        matches = [i for i, e in enumerate(exports, 1) if e["ObjectName"] == label]
        if len(matches) != 1:
            raise ValueError(f"{asset}: expected one {label} export")
        return matches[0]

    owner = identity(generated)
    root = exports[owner - 1]
    if (
        package_index(root["OuterIndex"])
        or imported_class(document, root) != "BlueprintGeneratedClass"
    ):
        raise ValueError(f"{asset}: unverified generated class")
    default = identity(defaults)
    template = exports[default - 1]
    if package_index(template["OuterIndex"]) or package_index(template["ClassIndex"]) != owner:
        raise ValueError(f"{asset}: unrelated class default")
    if "ClassDefaultObject" in root and (
        package_index(root["ClassDefaultObject"]) != default
        or "RF_ClassDefaultObject" not in template["ObjectFlags"].split(", ")
    ):
        raise ValueError(f"{asset}: invalid class default")
    if name == defaults:
        return
    if package_index(export["OuterIndex"]) not in (owner, default):
        raise ValueError(f"{asset}: unrelated {name} owner")
    expected = {
        "Hearing Config": "AISenseConfig_Hearing",
        "Sight Config": "ReadyOrNotAISenseConfig_Sight",
        "CollisionCylinder": "CapsuleComponent",
    }
    if name not in expected or imported_class(document, export) != expected[name]:
        raise ValueError(f"{asset}: unverified {name} component class")


class DefaultsRequired(ValueError):
    pass


def adjusted(field, base, factor, strength):
    if type(factor) is bool:
        if type(base) is not bool:
            raise ValueError(f"{field}: expected boolean")
        return factor if strength >= 0.5 else base
    if type(base) not in (int, float) or not 0 <= base <= 100000:
        raise ValueError(f"{field}: expected finite nonnegative float")
    value = single(base * (1 + strength * (factor - 1)))
    if field == "CapsuleRadius" and strength and not 0 < base * 0.90 <= value < base:
        raise ValueError(f"Unsafe SWAT capsule adjustment {base} -> {value}")
    return value


def tune_exports(
    document,
    asset,
    strength,
    options=(),
    audit=None,
    *,
    schemas=None,
    objects=None,
    parent_package=None,
    readings=None,
):
    if audit is not None and audit["input"] != INPUTS[asset]:
        raise ValueError(f"{asset}: unrecognized Blueprint input for build 155543")
    total = 0
    missing = []
    for name, changes in MAPPED[asset].items():
        if name == "CollisionCylinder" and "collision" not in options:
            verification.record(audit, name + ".CapsuleRadius", DISABLED, export=name)
            continue
        export = serialization.checked_export(document, name)
        data = export["Data"]
        blueprint_owner(document, asset, export)
        if schemas is not None:
            layout = schemas[name]
            chain = schema.hierarchy(document, export, layout, objects, parent_package)
            path = schema.object_path(document, document["Exports"].index(export) + 1)
            template = package_index(export["TemplateIndex"])
            audit.setdefault("classes", {})[name] = {
                "target": path,
                "chain": list(chain.values()),
                "template": schema.object_path(document, template) if template else None,
            }
        values = {}
        for field, factor in changes.items():
            key = name + "." + field
            required = field not in OPTIONAL
            info = dict(
                path=key,
                status=FAILED,
                required=required,
                export=name,
                property=field,
                original=None,
                requested=None,
            )
            if audit is not None:
                audit["properties"].append(info)
            prop = serialization.property_named(data, field)
            info["present"] = prop is not None
            if prop is None and (not required or field not in OVERRIDES or schemas is None):
                info.update(status=MISSING, reason="not_serialized")
                if not required:
                    continue
                raise ValueError(f"{asset}: {key} is missing or has no verified schema")
            kind = "Bool" if type(factor) is bool else "Float"
            captured = None
            if schemas is not None:
                info.update(schema.declaration(layout, chain, objects, field, kind + "Property"))
                captured = (readings or {}).get((path, info["declaringClass"], field))
            if prop is not None:
                base = serialization.scalar(prop, kind)
                info["evidence"] = "serialized"
                if captured is not None and adjusted(field, captured, factor, 0) != base:
                    raise ValueError(f"{key}: vanilla probe disagrees with serialized value")
            else:
                template = audit["classes"][name]["template"]
                verified = DEFAULTS.get(template, {}).get(field)
                if captured is not None:
                    base = captured
                    info["evidence"] = "vanilla probe"
                elif objects is None:
                    base = verified
                    info.update(evidence="verified native template", templates=[template])
                else:
                    base, source, trace = schema.effective(
                        document, export, field, kind, chain, objects, parent_package, path
                    )
                    info.update(evidence=source, templates=trace)
                    if base is None and verified is not None and trace == [template]:
                        base = verified
                        info["evidence"] = "verified native template"
                if base is None:
                    info.update(status=MISSING, reason="unknown_effective_default")
                    missing.append(key)
                    continue
                if kind == "Float" and type(base) in (int, float) and 0 <= base <= 100000:
                    base = single(base)
                if verified is not None and (type(base) is not type(verified) or base != verified):
                    raise ValueError(f"{key}: default disagrees with the build 155543 template")
            value = adjusted(field, base, factor, strength)
            values[field] = (base, value)
            if prop is None:
                schema.insert(data, layout, field, kind + "Property", value)
                method = "inserted override"
            elif value == base or (kind == "Float" and single(base) == value):
                method = "equivalent"
            else:
                prop["Value"] = value
                if "IsZero" in prop:
                    prop["IsZero"] = value == 0
                method = "modified"
            equal = method == "equivalent"
            info.update(
                status=SAME if equal else PENDING,
                original=base,
                requested=value,
                modification=method,
            )
            total += not equal
        if (
            "SightRadius" in values
            and "LoseSightRadius" in values
            and any(
                not 0 < acquire <= lose
                for acquire, lose in zip(values["SightRadius"], values["LoseSightRadius"])
            )
        ):
            raise ValueError("Invalid original or adjusted sight hysteresis")
    if missing:
        raise DefaultsRequired(", ".join(missing))
    return total


def schema_digest(layouts):
    structure = {name: (layout["chain"], layout["slots"]) for name, layout in layouts.items()}
    return hashlib.sha256(json.dumps(structure, sort_keys=True).encode()).hexdigest()


def expected_schema(asset, options):
    if "collision" in options and "CollisionCylinder" in MAPPED[asset]:
        return "4354caf44ad7fa2317d86b23d11a998d824b99791c5cfa71060896c790141e54"
    return LAYOUTS[asset]


def verify_extracted(reader, file, mappings, document, group):
    fields = {
        name: [p["property"] for p in group["properties"] if p["export"] == name]
        for name in group["classes"]
    }
    if (
        schema_digest(schema.read_schema(reader, file, mappings, fields, document))
        != group["schemaDigest"]
    ):
        raise ValueError(f"{file.name}: packaged schema differs from original")


def patch_blueprints(
    source, stage, editor, mappings, strength, options, audit, repak, vanilla, jmap, defaults
):
    if audit["source"]["sha256"] != ARCHIVE:
        raise ValueError("Unrecognized original build 155543 archive")
    objects = schema.reflection(jmap) if jmap else None
    reader = schema.schema_reader(source.parent / "reader")
    identity = [
        audit["target"],
        audit["source"]["sha256"],
        audit["mappings"],
        audit["jmap"],
        INPUTS,
    ]
    audit["probe"] = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
    readings = schema.probe_values(defaults, audit["probe"])
    missing = []

    @cache
    def parent_package(package):
        if not re.fullmatch(r"/Game/(?:[\w-]+/)*[\w-]+", package):
            raise ValueError(f"Unexpected template package {package}")
        relative = "ReadyOrNot/Content/" + package.removeprefix("/Game/")
        path = source.parent / "parents" / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        files = {}
        for suffix in (".uasset", ".uexp"):
            file = path.with_suffix(suffix)
            with file.open("xb") as stream:
                subprocess.run(
                    [repak, "get", vanilla, relative + suffix],
                    check=True,
                    stdout=stream,
                    timeout=180,
                )
            files[suffix] = verification.fingerprint(file)
        audit.setdefault("parents", {})[package] = files
        doc = serialization.decode(path.with_suffix(".uasset"), editor, mappings)
        if doc["FolderName"] != package:
            raise ValueError(f"Unexpected template package {package}")
        return doc

    def patch(asset, changes):
        path = BLUEPRINTS / asset
        item = verification.asset_record(audit, path, None, "mapped")

        def edit(doc):
            if doc["FolderName"] != "/Game/Blueprints/" + asset:
                raise ValueError(f"{path}: unrecognized build 155543 asset")
            generated = path.name + "_C"
            (root,) = (e for e in doc["Exports"] if e["ObjectName"] == generated)
            cdo = schema.object_path(doc, package_index(root["ClassDefaultObject"]))
            if cdo != doc["FolderName"] + ".Default__" + generated:
                raise ValueError(f"{path}: inconsistent class default reference")
            item.update(
                classDefaultObject=cdo,
                parentClass=schema.object_path(doc, package_index(root["SuperStruct"])),
            )
            selected = {
                key: fields
                for key, fields in changes.items()
                if key != "CollisionCylinder" or "collision" in options
            }
            layouts = schema.read_schema(
                reader, (source / path).with_suffix(".uasset"), mappings, selected, doc
            )
            item["schemaDigest"] = schema_digest(layouts)
            if item["schemaDigest"] != expected_schema(asset, options):
                raise ValueError(
                    f"{asset}: incompatible build 155543 hierarchy, property flags or slots"
                )
            return tune_exports(
                doc,
                asset,
                strength,
                options,
                item,
                schemas=layouts,
                objects=objects,
                parent_package=parent_package,
                readings=readings,
            )

        serialization.mapped_package(
            source, stage, path, editor, mappings, edit, item, expected=INPUTS[asset]
        )

    for asset, changes in MAPPED.items():
        try:
            patch(asset, changes)
        except DefaultsRequired as error:
            missing.append(str(error))
    if missing:
        raise DefaultsRequired(
            "Vanilla defaults required for " + ", ".join(missing) + ". Run build.ps1 -Probe."
        )
    return reader
