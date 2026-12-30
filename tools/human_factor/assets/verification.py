import hashlib
import json
import os
from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.resources import builder_sources

PENDING = "Serialized"
APPLIED = "Applied and verified"
SAME = "Already equivalent"
DISABLED = "Disabled by configuration"
MISSING = "Missing"
INHERITED = "Inherited"
UNSUPPORTED = "Unsupported layout"
SKIP = "Skipped optional change"
FAILED = "Failed validation"


REASONS = {
    SKIP: "native_control",
    MISSING: "not_serialized",
    UNSUPPORTED: "incompatible_type_or_layout",
    INHERITED: "inherited_default",
    DISABLED: "option_disabled",
}


def record(audit, path, status, required=False, original=None, requested=None, **info):
    if audit is None:
        return
    if status in REASONS:
        info.setdefault("reason", REASONS[status])
    audit["properties"].append(
        dict(
            path=path,
            status=status,
            required=required,
            original=original,
            requested=requested,
            **info,
        )
    )


def asset_record(audit, path, digest, method):
    if audit is None:
        return
    item = dict(path=path.as_posix(), input=digest, method=method, properties=[])
    audit["assets"].append(item)
    return item


def serialized(item):
    if item:
        # Callers verify the serialized bytes or decoded exports before recording these values
        for prop in item["properties"]:
            if prop["status"] in (PENDING, SAME):
                prop["serialized"] = prop["requested"]


def fingerprint(path, algorithm="sha256"):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def source_id():
    h = hashlib.sha256()
    for name, path in sorted(builder_sources().items()):
        h.update(name.encode() + b"\0")
        h.update(path.read_bytes().replace(b"\r\n", b"\n"))
    return h.hexdigest()


def summary(audit):
    configs = audit["configs"]
    missions = {key for group in configs for key in group.get("sections", {}).values()}
    statuses = Counter()
    omissions = failures = 0
    for group in configs + audit["assets"]:
        for prop in group["properties"]:
            status = prop["status"]
            statuses[status] += 1
            if prop["required"]:
                failures += status not in (APPLIED, SAME, PENDING)
            elif status in (MISSING, INHERITED, SKIP, UNSUPPORTED, FAILED):
                omissions += 1
    return dict(
        difficulties=len(configs),
        missions=len(missions),
        effectiveAssets=sum(
            any(
                p["status"] in (APPLIED, PENDING) and p["requested"] != p["original"]
                for p in group["properties"]
            )
            for group in audit["assets"]
        ),
        preservedSections=sum(len(group.get("preserved", [])) for group in configs),
        sections=sum(len(c.get("sections", {})) for c in configs),
        assets=len(audit["assets"]),
        properties=dict(statuses),
        optionalOmissions=omissions,
        requiredFailures=max(failures, int(audit["status"] == FAILED)),
        unexpectedChanges=audit.get("unexpected", 0 if audit["status"] != FAILED else None),
    )


def confirm_rebuild(manifest, first, repeated, *, full=False):
    keys = ("source", "builder", "tools", "mappings", "jmap", "defaults", "plan", "files", "sha256")
    if full:
        keys += ("configs", "assets")
    for key in keys:
        if (
            full
            and (key not in first or key not in repeated)
            or first.get(key) != repeated.get(key)
        ):
            raise ValueError(f"Independent builds differ at {key}. Previous package retained.")
    first["cleanRebuild"] = repeated["sha256"]
    save_receipt(manifest, first)


def save_receipt(path, audit, *, replace=True):
    audit["summary"] = summary(audit)
    print(audit["status"], json.dumps(audit["summary"]))
    with TemporaryDirectory(dir=path.parent) as folder:
        tmp = Path(folder) / "receipt.json"
        tmp.write_text(json.dumps(audit, allow_nan=False, separators=(",", ":")), encoding="utf-8")
        if replace:
            tmp.replace(path)
        elif os.name == "nt":
            tmp.rename(path)
        else:
            path.hardlink_to(tmp)
