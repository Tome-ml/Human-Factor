import json
from pathlib import Path

from human_factor.data.overrides import MAPPED, TIMING_ONLY, WEIGHTS

from . import verification
from .blueprints import (
    ARCHIVE,
    BLUEPRINTS,
    DEFAULTS,
    INPUTS,
    OPTIONAL,
    OVERRIDES,
    adjusted,
    expected_schema,
)
from .configuration import CONFIG, check_modes
from .presets import PRESETS, inventory
from .verification import APPLIED, DISABLED, FAILED, MISSING, PENDING, SAME


def verify_blueprint(group, asset, audit):
    settings = MAPPED[asset]
    expected = {f"{name}.{field}" for name, fields in settings.items() for field in fields}
    props = group["properties"]
    if (
        audit.get("blueprintVersion") != 3
        or not audit.get("mappings")
        or not audit.get("probe")
        or group["input"] != INPUTS[asset]
        or group["method"] != "mapped"
        or not group.get("document")
        or group.get("schemaDigest") != expected_schema(asset, audit["options"])
        or group.get("schemaVerified") is not True
        or len(props) != len(expected)
        or {p["path"] for p in props} != expected
        or group["path"] + ".uasset" not in audit["files"]
    ):
        raise ValueError(f"Obsolete or incomplete Blueprint verification for {asset}")
    package = "/Game/Blueprints/" + asset + "."
    generated = package + Path(asset).name + "_C"
    cdo = package + "Default__" + Path(asset).name + "_C"
    if group["classDefaultObject"] != cdo or not group.get("parentClass"):
        raise ValueError(f"Unexpected Blueprint owner for {asset}")
    for p in props:
        name, field = p["path"].split(".")
        if field == "CapsuleRadius" and "collision" not in audit["options"]:
            if p["status"] != DISABLED or p["required"]:
                raise ValueError("Unexpected collision override")
            continue
        if (
            field in OPTIONAL
            and p["status"] == MISSING
            and not p["required"]
            and p["present"] is False
        ):
            continue
        factor = settings[name][field]
        target = group["classes"][name]
        kind = "BoolProperty" if type(factor) is bool else "FloatProperty"
        allowed = (
            {cdo}
            if name.startswith("Default__")
            else {obj + ":" + name for obj in (generated, cdo)}
        )
        if (
            p["required"] != (field not in OPTIONAL)
            or p["status"] not in (APPLIED, SAME)
            or p["export"] != name
            or p["property"] != field
            or p["propertyType"] != kind
            or p["declaringClass"] not in target["chain"]
            or target["target"] not in allowed
            or p["arrayIndex"] != 0
            or p["dimension"] != 1
            or not 0 <= p["schemaIndex"] <= p["slot"]
            or type(p["present"]) is not bool
        ):
            raise ValueError(f"Unverified Blueprint field {field}")
        value = adjusted(field, p["original"], factor, audit["strength"])
        method = "modified" if p["status"] == APPLIED else "equivalent"
        if not p["present"]:
            if (
                field not in OVERRIDES
                or p["status"] != APPLIED
                or p["evidence"]
                not in (
                    "serialized template",
                    "reflected template",
                    "reflected target CDO",
                    "vanilla probe",
                    "verified native template",
                )
                or p["evidence"] == "vanilla probe"
                and not audit.get("defaults")
            ):
                raise ValueError(f"Unverified override {field}")
            if p["evidence"] == "verified native template" or not audit.get("jmap"):
                original = DEFAULTS.get(target["template"], {}).get(field)
                if (
                    original is None
                    or type(original) is not type(p["original"])
                    or p["original"] != original
                    or p["evidence"] not in ("verified native template", "vanilla probe")
                    or p["evidence"] == "verified native template"
                    and p["templates"] != [target["template"]]
                ):
                    raise ValueError(f"Unexpected native template for {field}")
            method = "inserted override"
        if (
            method != p["modification"]
            or p["present"]
            and p["evidence"] != "serialized"
            or any(
                p[k] != value or type(p[k]) is not type(value)
                for k in ("requested", "serialized", "readback")
            )
        ):
            raise ValueError(f"Inconsistent Blueprint readback for {field}")


def verified_package(receipt, package, vanilla, installing, *, private=False):
    audit = json.loads(receipt.read_text(encoding="utf-8"))
    source = audit["source"]
    info = vanilla.stat()
    if (
        audit.get("private", False) is not private
        or audit["schema"] != 1
        or audit["status"] != "Verified"
        or audit["inspect"]
        or audit["target"] != 155543
        or audit["sha256"] != verification.fingerprint(package)
        or audit["build"] not in ("full", "ini-only")
        or verification.summary(audit) != audit["summary"]
        or audit["summary"]["requiredFailures"]
        or audit["summary"]["unexpectedChanges"]
        or {c["level"] for c in audit["configs"]} != {"Casual", "Standard", "Hard"}
        or source["name"] != vanilla.name
        or source["size"] != info.st_size
    ):
        raise ValueError("Inconsistent package, source or receipt. Inspect and rebuild.")
    if (installing or source["mtime"] != info.st_mtime_ns) and source[
        "sha256"
    ] != verification.fingerprint(vanilla):
        raise ValueError("Game archive changed. Rebuild before installing.")
    if installing and verification.source_id() != audit["builder"]:
        raise ValueError("Builder or game changed. Rebuild before installing.")
    if audit["build"] == "full":
        expected = {(PRESETS / name).as_posix() for name in WEIGHTS.keys() | TIMING_ONLY}
        expected.update((BLUEPRINTS / path).as_posix() for path in MAPPED)
        catalog = {}
        inventory(catalog)
        if (
            source.get("sha256") != ARCHIVE
            or catalog["presets"] != audit.get("presets")
            or len(audit["assets"]) != len(expected)
            or {a["path"] for a in audit["assets"]} != expected
        ):
            raise ValueError("Incomplete cooked coverage")
        for group in audit["assets"]:
            name = Path(group["path"]).name
            if name not in audit["presets"]:
                asset = Path(group["path"]).relative_to(BLUEPRINTS).as_posix()
                verify_blueprint(group, asset, audit)
            if group.get("method") == "direct" and group.get("mappedAgreement") is not True:
                raise ValueError(f"Missing mapped verification for {name}")
            if name in TIMING_ONLY and group["method"] == "unavailable":
                if group["input"] is not None or group["path"] + ".uasset" in audit["files"]:
                    raise ValueError(f"Unexpected unavailable asset {name}")
                continue
            if group["method"] not in ("direct", "mapped"):
                raise ValueError(f"Unknown asset method for {name}")
            if name in audit["presets"] and group["input"] != audit["presets"][name]["sha256"]:
                raise ValueError(f"Unexpected preset fingerprint for {name}")
            if name in WEIGHTS and not any(
                p["path"] == "Action.Weight" and p["required"] for p in group["properties"]
            ):
                raise ValueError(f"Incomplete action receipt for {name}")
    elif audit["assets"]:
        raise ValueError("Cooked assets in INI-only receipt")
    if len(audit["configs"]) != 3 or any(
        c["path"] != (CONFIG / (c["level"] + "Difficulty.ini")).as_posix() for c in audit["configs"]
    ):
        raise ValueError("Unexpected difficulty coverage")
    allowed = set()
    for group in audit["configs"] + audit["assets"]:
        if not group["properties"]:
            raise ValueError(f"Empty receipt for {group['path']}")
        ini = group["path"].endswith(".ini")
        packaged = group["path"] + ".uasset" in audit["files"]
        if ini:
            check_modes(group)
            allowed.add(group["path"])
            if group["path"] not in audit["files"]:
                raise ValueError("Missing packaged difficulty")
        elif packaged or any(p["status"] == APPLIED for p in group["properties"]):
            allowed.update(group["path"] + ext for ext in (".uasset", ".uexp", ".ubulk", ".uptnl"))
            for suffix in (".uasset", ".uexp"):
                if group["path"] + suffix not in audit["files"]:
                    raise ValueError("Missing packaged asset")
        for prop in group["properties"]:
            status = prop["status"]
            if status in (PENDING, FAILED):
                raise ValueError(f"Unresolved property {prop['path']}")
            if status not in (APPLIED, SAME):
                if prop["required"]:
                    raise ValueError(f"Unverified property {prop['path']}")
                continue
            if (status == APPLIED or ini or packaged) and not (
                prop["requested"] == prop["serialized"] == prop["readback"]
            ):
                raise ValueError(f"Unverified property {prop['path']}")
    if audit["files"].keys() - allowed:
        raise ValueError("Unexpected packaged files")
    return audit
