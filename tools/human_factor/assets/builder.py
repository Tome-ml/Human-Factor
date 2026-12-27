import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.data.missions import BY_KEY
from human_factor.data.overrides import MAPPED, TIMING_ONLY, WEIGHTS

from human_factor.resources import FROZEN

from .blueprints import BLUEPRINTS, inspect_references, patch_blueprints, verify_extracted
from .configuration import CONFIG, OPTIONS, check_modes, settings, tune
from .presets import PRESETS, inventory, patch_assets
from .schema import API_SHA256
from .serialization import asset_bytes, decode, mapped_readback, semantic_hash
from .verification import APPLIED, FAILED, PENDING, SAME, fingerprint, save_receipt, source_id


def build(
    repak,
    vanilla,
    output,
    strength=1.0,
    inspect=False,
    options=(),
    editor=None,
    mappings=None,
    *,
    receipt=None,
    editor_version=None,
    private=False,
    jmap=None,
    defaults=None,
):
    managed = receipt is not None
    if not managed:
        receipt = output.with_suffix(".inspect.json" if inspect else ".json")
        if receipt.exists() or receipt.is_symlink():
            raise FileExistsError(f"Choose an unused receipt path: {receipt}")
    audit = dict(
        schema=1,
        target=155543,
        build="full" if strength else "ini-only",
        inspect=inspect,
        strength=strength,
        options=sorted(set(options)),
        configs=[],
        assets=[],
        status=FAILED,
        tools={"python": sys.version.split()[0]},
        builder=source_id(),
    )
    if private:
        audit["private"] = True
    if not FROZEN and shutil.which("git"):
        here = Path(__file__).parent
        tracked = subprocess.run(
            ["git", "ls-files", "--error-unmatch", "builder.py"], cwd=here, capture_output=True
        )
        if not tracked.returncode:
            revision = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=here, capture_output=True, text=True
            )
            if not revision.returncode:
                audit["revision"] = revision.stdout.strip()
    try:
        if not set(audit["options"]) <= set(OPTIONS):
            raise ValueError("Unknown build option")
        _build(repak, vanilla, output, editor, mappings, audit, editor_version, jmap, defaults)
        audit["status"] = "Inspected" if inspect else "Verified"
        save_receipt(receipt, audit, replace=managed)
        return audit
    except Exception as error:
        audit.update(status=FAILED, error=str(error))
        for group in audit["configs"] + audit["assets"]:
            for prop in group["properties"]:
                if prop["status"] == PENDING:
                    prop["status"] = FAILED
        if receipt.parent.is_dir():
            failed = receipt.with_suffix(".failed.json")
            try:
                save_receipt(failed, audit, replace=managed)
            except FileExistsError:
                error.add_note(f"Previous failure receipt retained at {failed}")
        raise


def check_version(repak, vanilla):
    ini = subprocess.check_output(
        [repak, "get", vanilla, "ReadyOrNot/Config/DefaultGame.ini"], timeout=60
    )
    if re.findall(rb"(?im)^\s*ProjectVersion\s*=\s*(\S+)", ini) != [b"155543"]:
        raise ValueError("Expected Ready or Not game build 155543 in the original archive")


def tool_inputs(repak, strength, editor, mappings, editor_version, jmap=None, defaults=None):
    audit = {"tools": {"python": sys.version.split()[0]}}
    if strength:
        if (
            not editor
            or not editor.is_file()
            or not mappings
            or not mappings.is_file()
            or mappings.suffix.lower() != ".usmap"
            or not mappings.stat().st_size
        ):
            raise ValueError(
                "Full build requires --uassetgui (1.1.1+) and --mappings (build 155543 .usmap). "
                "Use --asset-strength 0 only for an explicit INI-only build."
            )
        if editor_version:
            release = re.search(r"(\d+)\.(\d+)\.(\d+)", editor_version)
            if release and tuple(map(int, release.groups())) < (1, 1, 1):
                raise ValueError("UAssetGUI 1.1.1+ required for explicit .usmap paths")
        if jmap and (not jmap.is_file() or jmap.suffix.lower() != ".jmap"):
            raise ValueError("Expected a .jmap file for the optional reflection override")
        audit.update(
            blueprintVersion=3,
            jmap=fingerprint(jmap) if jmap else None,
            defaults=fingerprint(defaults) if defaults else None,
        )
        audit["mappings"] = fingerprint(mappings)
        audit["tools"]["UAssetAPI"] = API_SHA256
        audit["tools"]["UAssetGUI"] = editor_version or "unknown"
        audit["tools"]["editorSha256"] = fingerprint(editor)
    executable = shutil.which(repak)
    if not executable:
        raise FileNotFoundError(f"repak 0.2.3 is required: {repak}")
    version = subprocess.check_output([repak, "--version"], text=True).strip()
    if version.split()[-1:] != ["0.2.3"]:
        raise ValueError(f"Expected repak 0.2.3, found {version}")
    audit["tools"]["repak"] = version
    executable = Path(executable)
    audit["tools"]["repakSha256"] = fingerprint(executable)
    oodle = executable.with_name("oo2core_9_win64.dll")
    if oodle.is_file():
        audit["tools"]["oodleSha256"] = fingerprint(oodle)
    return audit


def build_configs(source, stage, options, audit):
    coverage = set()
    for level in ("Casual", "Standard", "Hard"):
        path = CONFIG / f"{level}Difficulty.ini"
        raw = (source / path).read_bytes()
        original = raw.decode("utf-8")
        tags = re.findall(r"(?im)^DifficultyGameplayTag[ \t]*=[ \t]*Difficulty\.([\w.]+)", original)
        if tags != ["Standard" if level == "Standard" else f"Standard.{level}"]:
            raise ValueError(f"{path}: unexpected difficulty identity {tags}")
        config = dict(
            path=path.as_posix(),
            level=level,
            input=hashlib.sha256(raw).hexdigest(),
            properties=[],
            preserved=[],
        )
        audit["configs"].append(config)
        changed, _ = tune(original, options, coverage, config)
        check_modes(config)
        payload = changed.encode("utf-8")
        (stage / path).write_bytes(payload)
        if (stage / path).read_bytes() != payload:
            raise ValueError(f"{path}: serialization drift")
    missing = BY_KEY.keys() - coverage
    if missing - {"hotel"}:
        raise ValueError(f"Missing mission identifiers across all difficulties: {sorted(missing)}")
    if missing:
        print("Unavailable mission sections", sorted(missing))


def verify_group(group, root, audit, editor, mappings, reader):
    path = group["path"]
    ini = path.endswith(".ini")
    if ini:
        text = (root / path).read_bytes().decode("utf-8-sig")
        sections = {
            section[1:].partition("]")[0].strip().casefold(): settings(section)
            for section in re.split(r"(?m)^(?=\[)", text)
            if section.startswith("[")
        }
    elif path + ".uasset" not in audit["files"]:
        if any(p["status"] == PENDING for p in group["properties"]):
            raise ValueError(f"{path}: missing asset")
        return
    elif group["method"] == "direct":
        data = (root / (path + ".uexp")).read_bytes()
    else:
        document = decode(root / (path + ".uasset"), editor, mappings)
        if "classes" in group:
            if semantic_hash(document) != group["document"]:
                raise ValueError(f"{path}: packaged Blueprint metadata, order or data changed")
            verify_extracted(reader, root / (path + ".uasset"), mappings, document, group)
            group["schemaVerified"] = True
    for prop in group["properties"]:
        if "serialized" not in prop:
            continue
        if ini:
            section, field = prop["path"].split(".", 1)
            value = sections[section][field]
        elif group["method"] == "direct":
            (value,) = struct.unpack_from("<f", data, prop["offset"])
        else:
            value = mapped_readback(document, prop)
        if value != prop["serialized"]:
            prop["status"] = FAILED
            audit["unexpected"] = 1
            raise ValueError(f"{path}: package property mismatch at {prop['path']}")
        prop["readback"] = value
        if prop["status"] == PENDING:
            prop["status"] = APPLIED


def file_hashes(root):
    return {p.relative_to(root).as_posix(): fingerprint(p) for p in root.rglob("*") if p.is_file()}


def run_repak(repak, *args):
    # Parallel packing can reorder V11 index entries
    subprocess.run([repak, *args], check=True, env={**os.environ, "RAYON_NUM_THREADS": "1"})


def _build(repak, vanilla, output, editor, mappings, audit, editor_version, jmap, defaults):
    strength, inspect, options = audit["strength"], audit["inspect"], audit["options"]

    if not vanilla.is_file():
        raise FileNotFoundError(f"Missing build 155543 vanilla archive: {vanilla}")
    if not 0 <= strength <= 1:
        raise ValueError("Asset strength must be in [0, 1]")
    if not strength and "collision" in options:
        raise ValueError("Collision needs a full asset build")
    inputs = tool_inputs(repak, strength, editor, mappings, editor_version, jmap, defaults)
    audit.update(inputs)
    if not inspect and (output.exists() or output.suffix.lower() != ".pak"):
        raise ValueError("Choose an unused .pak output path")
    if strength:
        check_version(repak, vanilla)
    initial = vanilla.stat()
    audit["source"] = dict(
        name=vanilla.name,
        size=initial.st_size,
        mtime=initial.st_mtime_ns,
        sha256=fingerprint(vanilla),
    )
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        source = root / "source"
        stage = root / "stage"
        (stage / CONFIG).mkdir(parents=True)
        # AP_GiveUp reveals prior tuning even in config builds
        marker = PRESETS / "AP_GiveUp"
        include = (
            ["-i", PRESETS.as_posix()]
            if strength
            else [
                "-i",
                marker.with_suffix(".uasset").as_posix(),
                "-i",
                marker.with_suffix(".uexp").as_posix(),
            ]
        )
        references = []
        if strength:
            names = tuple((BLUEPRINTS / asset).as_posix() + "." for asset in MAPPED)
            for entry in subprocess.check_output([repak, "list", vanilla], text=True).splitlines():
                if (
                    inspect
                    and entry.endswith(".uasset")
                    and (
                        entry.startswith("ReadyOrNot/Content/Blueprints/AI/Archetypes/Core/")
                        or "aidatalookup" in Path(entry).stem.casefold()
                    )
                ):
                    references.append(entry)
                    include.extend(("-i", entry, "-i", entry[:-7] + ".uexp"))
                if not entry.startswith(names):
                    continue
                if entry.endswith((".ubulk", ".uptnl")):
                    include.extend(("-i", entry))
                elif not entry.endswith((".uasset", ".uexp")):
                    raise ValueError(f"Unrecognized Blueprint sidecar {entry}")
            for asset in MAPPED:
                for suffix in (".uasset", ".uexp"):
                    include.extend(("-i", (BLUEPRINTS / asset).with_suffix(suffix).as_posix()))
        run_repak(repak, "unpack", vanilla, "-o", source, "-i", CONFIG.as_posix(), *include, "-q")
        if inspect and strength:
            inspect_references(source, references, editor, mappings, audit)
        if not strength and asset_bytes(source / marker)[2] != inventory()[marker.name][-1]:
            raise ValueError(f"{marker.name}: expected a vanilla build 155543 source archive")
        build_configs(source, stage, options, audit)
        reader = None
        if strength:
            editor_path, maps_path = editor.resolve(), mappings.resolve()
            reader = patch_blueprints(
                source,
                stage,
                editor_path,
                maps_path,
                strength,
                options,
                audit,
                repak,
                vanilla,
                jmap,
                defaults,
            )
            patch_assets(source, stage, strength, editor_path, maps_path, audit)
            if inputs != tool_inputs(
                repak, strength, editor, mappings, editor_version, jmap, defaults
            ):
                raise ValueError("Asset tools, mappings or vanilla evidence changed during build")
            if len(audit["assets"]) != len(WEIGHTS) + len(TIMING_ONLY) + len(MAPPED):
                raise ValueError("Incomplete full asset coverage")
        else:
            print("Skipped cooked edits for INI-only request")
        current = vanilla.stat()
        if (initial.st_size, initial.st_mtime_ns) != (current.st_size, current.st_mtime_ns):
            raise ValueError("Source archive changed during build")
        groups = audit["configs"] + audit["assets"]
        plan = []
        for group in groups:
            for prop in group["properties"]:
                if prop["required"] and (
                    prop["status"] not in (PENDING, SAME)
                    or prop.get("serialized") != prop["requested"]
                ):
                    raise ValueError(f"{group['path']}: unresolved {prop['path']}")
                plan.append(
                    (
                        group["path"],
                        prop["path"],
                        prop.get("export"),
                        prop["status"],
                        prop.get("original"),
                        prop.get("requested"),
                    )
                )
        audit["plan"] = hashlib.sha256(
            json.dumps(plan, sort_keys=True, allow_nan=False).encode()
        ).hexdigest()
        if inspect:
            return
        payload = pack(repak, stage, root, audit)
        for group in groups:
            verify_group(group, root / "check", audit, editor, mappings, reader)
        with output.open("xb") as dest:
            dest.write(payload)
        audit["sha256"] = hashlib.sha256(payload).hexdigest()
        if fingerprint(output) != audit["sha256"]:
            raise ValueError("Output checksum mismatch")


def pack(repak, stage, root, audit):
    archive = root / "native.pak"
    run_repak(repak, "pack", "--version", "V11", stage, archive, "-q")
    listing = subprocess.check_output([repak, "list", archive], text=True).splitlines()
    staged = file_hashes(stage)
    entries = set(listing)
    if len({k.casefold() for k in entries}) != len(listing) or entries != staged.keys():
        audit["unexpected"] = len(entries ^ staged.keys()) + len(listing) - len(entries)
        raise ValueError("Duplicate or unexpected archive paths")
    run_repak(repak, "unpack", archive, "-o", root / "check", "-q")
    recovered = file_hashes(root / "check")
    if recovered != staged:
        audit["unexpected"] = sum(
            staged.get(k) != recovered.get(k) for k in staged.keys() | recovered
        )
        raise ValueError("Archive contents differ from staged files")
    audit["files"] = recovered
    repeat = root / "repeat.pak"
    run_repak(repak, "pack", "--version", "V11", stage, repeat, "-q")
    payload = archive.read_bytes()
    if repeat.read_bytes() != payload:
        raise ValueError("Non-reproducible archive")
    return payload


def pack_mod(repak, source):
    expected = {CONFIG / f"{level}Difficulty.ini" for level in ("Casual", "Standard", "Hard")}
    assets = {BLUEPRINTS / name for name in MAPPED} | {PRESETS / name for name in WEIGHTS}
    expected.update(path.with_suffix(ext) for path in assets for ext in (".uasset", ".uexp"))
    actual = {path.relative_to(source) for path in source.rglob("*") if path.is_file()}
    if actual != expected:
        raise ValueError(f"Missing or unexpected PAK input: {min(actual ^ expected)}")
    for path in actual:
        file = source / path
        if file.is_symlink() or not file.stat().st_size:
            raise ValueError(f"Invalid PAK input: {path}")
    with TemporaryDirectory() as tmp:
        return pack(repak, source, Path(tmp), {})
