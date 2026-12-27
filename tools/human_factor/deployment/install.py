import hashlib
import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

from human_factor.assets.verification import fingerprint as digest
from human_factor.environment import runtime_identity
from human_factor.resources import FROZEN, MOD, PACKAGE, RUNTIME


def conflicts(paks, package=None):
    candidates = []
    expected = package.stat().st_size if package and package.is_file() else None
    package_digest = None
    for path in paks.rglob("*.pak", case_sensitive=False):
        if not path.is_file():
            continue
        if "humanfactor" in re.sub("[^a-z]", "", path.stem.lower()):
            candidates.append(path)
        elif expected is not None and expected == path.stat().st_size:
            package_digest = package_digest or digest(package)
            if digest(path) == package_digest:
                raise ValueError(
                    f"Renamed duplicate package found. Resolve before continuing: {path}"
                )
    return sorted(candidates)


def source_digest(source):
    return hashlib.sha256(source).hexdigest() if isinstance(source, bytes) else digest(source)


def transfer(source, target, expected=None, *, replace=True, previous=None):
    target.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=target.parent) as folder:
        copy = Path(folder) / "replacement"
        if isinstance(source, bytes):
            copy.write_bytes(source)
        else:
            shutil.copyfile(source, copy)
        copied = digest(copy)
        if copied != source_digest(source) or expected is not None and copied != expected:
            raise ValueError(f"Copy failed for {target}")
        if previous is not None and current_digest(target) != previous:
            raise ValueError(f"Target changed during transfer: {target}")
        if replace:
            copy.replace(target)
        elif os.name == "nt":
            copy.rename(target)
        else:
            target.hardlink_to(copy)
        return copied


def managed(root, path):
    if not path.is_relative_to(root) or ".." in path.parts or path.resolve() != path:
        raise ValueError(f"Unmanaged path: {path}")
    return path


LEGACY = {f"Scripts/HF_{name}.lua" for name in ("Access", "Assistance", "Crew", "Tasks")}
LEGACY_NOTICES = {
    Path("Binaries/Win64/ue4ss/Mods/HumanFactor") / name
    for name in ("Semblance-NOTICE", "Semblance-LICENSE", "Runtime-NOTICE")
}


def linked(path):
    return path.is_symlink() or path.is_junction()


def link_directory(link, destination):
    if os.name == "nt":
        subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "$ErrorActionPreference='Stop'; New-Item -ItemType Junction "
                "-Path $env:HF_LINK -Target $env:HF_MOD | Out-Null",
            ],
            env=dict(os.environ, HF_LINK=str(link), HF_MOD=str(destination)),
            check=True,
        )
    else:
        link.symlink_to(destination, target_is_directory=True)


def unlink_directory(path):
    if path.is_junction():
        path.rmdir()
    elif path.is_symlink():
        path.unlink()
    else:
        raise ValueError(f"Refusing to remove a directory: {path}")


def junction(game, mod):
    managed(game, mod.parent)
    if FROZEN or not (MOD.parent / "pyproject.toml").is_file():
        raise ValueError("Run junction from an editable installation of Human Factor")
    if not all(managed(MOD, MOD / name).is_file() for name in RUNTIME):
        raise ValueError("Incomplete development adapter")
    previous = None
    if linked(mod):
        previous = mod.resolve(strict=True)
        if previous == MOD:
            return
        if previous != MOD.parent:
            raise ValueError("Unrelated link. No files changed.")
    elif mod.exists():
        raise ValueError("Existing directory. Roll back the managed installation first.")
    mod.parent.mkdir(parents=True, exist_ok=True)
    staged = mod.with_name(f".hf-link-{uuid4().hex}")
    try:
        link_directory(staged, MOD)
        if not linked(staged) or staged.resolve(strict=True) != MOD:
            raise ValueError("Development link verification failed")
        if previous:
            saved = mod.with_name(f".hf-previous-{uuid4().hex}")
            mod.rename(saved)
        try:
            staged.rename(mod)
        except BaseException:
            if previous:
                saved.rename(mod)
            raise
        if previous:
            unlink_directory(saved)
    finally:
        if linked(staged):
            unlink_directory(staged)
    print("Development adapter", mod, "->", MOD)


def adapter_mode(game, mod, native_only=False):
    managed(game, mod.parent)
    resolved = mod.resolve()
    link = linked(mod) or resolved != mod
    if link and resolved == MOD.parent:
        raise ValueError("Legacy development link. Run human-factor junction first.")
    if link and resolved != MOD:
        raise ValueError(f"Unmanaged adapter link: {mod}")
    if native_only:
        if link or (mod / "enabled.txt").exists() or (mod / "Scripts/main.lua").exists():
            raise ValueError(
                "Remove or disable the existing adapter installation before a native-only install"
            )
        return "native"
    root = MOD if link else mod
    for name in RUNTIME:
        path = managed(root, root / name)
        if path.is_symlink():
            raise ValueError(f"Linked runtime file: {name}")
        if link and not path.is_file():
            raise ValueError(f"Incomplete development adapter: {name}")
    return "development" if link else "managed"


def current_digest(path):
    return digest(path) if path.exists() else None


def verified_changes(game, backup, mode):
    record = json.loads(managed(backup, backup / "restore.json").read_bytes())
    receipt = managed(backup, backup / "installed.json")
    if (
        record["mode"] != mode
        or Path(record["game"]) != game
        or digest(receipt) != record["receipt"]
    ):
        raise ValueError("Upgrade requires a matching managed installation and receipt")
    installed = {}
    for name, before, after in record["changes"]:
        path = managed(game, game / name)
        if path in installed:
            raise ValueError(f"Duplicate installation target: {name}")
        current = installed[path] = current_digest(path)
        if current != after and not (mode == "distribution" and current is None):
            raise ValueError(f"Previous installation changed: {name}")
        if before and digest(managed(backup, backup / name)) != before:
            raise ValueError(f"Rollback copy changed: {name}")
    return record, {path: value for path, value in installed.items() if value is not None}


def upgrade_slot(game, backup, old, mod, mode):
    package = game / "Content/Paks" / PACKAGE
    if old != [package]:
        raise ValueError("Upgrade requires a matching managed installation and receipt")
    expected = {package}
    if mode == "managed":
        expected.update(mod / name for name in RUNTIME)
    _, installed = verified_changes(game, backup, mode)
    legacy = {mod / name for name in LEGACY} if mode == "managed" else set()
    unexpected = installed.keys() - expected - legacy
    if unexpected:
        raise ValueError(f"Unrecognized managed path {min(unexpected)}")
    expected.difference_update(installed)
    if any(path.exists() for path in expected) or package in expected:
        raise ValueError("Untracked files in the previous installation")
    return managed(backup, backup / "next")


def check_overrides(repak, paks, old, files, *, strict=False):
    targets = {name.lower() for name in files}
    for path in paks.rglob("*.pak", case_sensitive=False):
        if path in old or re.fullmatch(r"pakchunk\d+-Windows\.pak", path.name, re.I):
            continue
        if not repak:
            if strict:
                raise ValueError(f"Cannot rule out conflicting assets without repak: {path}")
            print("Cannot inspect possible override without repak", path)
            continue
        listing = subprocess.run(
            [repak, "list", path], capture_output=True, text=True, errors="replace", timeout=30
        )
        if listing.returncode:
            if strict:
                raise ValueError(f"Cannot rule out conflicting assets in {path}")
            print("Package contents unavailable", path)
            continue
        for item in listing.stdout.splitlines():
            name = item.strip().replace("\\", "/").lstrip("./").lower()
            if name in targets:
                raise ValueError(f"Overlapping package {path} also provides {name}")


def managed_package(game, path):
    return (
        path.is_relative_to(game / "Content/Paks")
        and path.suffix.lower() == ".pak"
        and re.fullmatch(
            r"(?:pakchunk\d+-)?human[-_ ]?factor(?:[-_ ](?:encounter|psychology|continuity|old))?(?:_P)?",
            path.stem,
            re.I,
        )
    )


def require_finalized(home):
    session = home / "session.json"
    if session.exists() and not json.loads(session.read_bytes()).get("finalized"):
        raise ValueError("Finalize the previous session with human-factor analyze --finalize first")


def current_backup(home):
    backup = managed(home, home / "rollback")
    while backup.exists() and (backup / "next").exists():
        backup = managed(backup, backup / "next")
    return backup


def rollback(game, backup, *, distribution=None, applied=None):
    managed(backup.parent, backup)
    manifest = managed(backup, backup / "restore.json")
    record = json.loads(manifest.read_text(encoding="utf-8"))
    mode = record.get("mode")
    modes = ("distribution",) if distribution else ("native", "development", "managed")
    if Path(record["game"]) != game or mode not in modes:
        raise ValueError("Backup belongs to another installation or has an unknown mode")
    mod = game / "Binaries/Win64/ue4ss/Mods/human-factor"
    runtime = (
        {mod / name for name in (*RUNTIME, *LEGACY)}
        if mode == "managed"
        else set(distribution or ())
    )
    destination = record.get("junction")
    if destination:
        managed(game, mod.parent)
        if not distribution or Path(destination) not in (MOD, MOD.parent):
            raise ValueError("Unexpected development link target")
        if linked(mod) and mod.resolve(strict=True) == Path(destination):
            destination = None
        elif mod.exists() or linked(mod):
            raise ValueError(f"Cannot restore junction over {mod}")
    tracked = {manifest}
    if "receipt" in record:
        receipt = managed(backup, backup / "installed.json")
        if receipt.exists():
            if digest(receipt) != record["receipt"]:
                raise ValueError("Rollback receipt changed")
            tracked.add(receipt)
    targets, restore = set(), []
    for name, before, after in record["changes"]:
        path = managed(game, game / name)
        saved = managed(backup, backup / name)
        flat = distribution and path == game / "Binaries/Win64/UE4SS.dll" and before and not after
        notice = distribution and path.relative_to(game) in LEGACY_NOTICES
        if path in targets or not (
            path in runtime or managed_package(game, path) or flat or notice
        ):
            raise ValueError(f"Unexpected or duplicate rollback target {name}")
        targets.add(path)
        current = current_digest(path)
        if before and (current != before or saved.exists()):
            if current_digest(saved) != before:
                raise ValueError(f"Rollback copy changed: {name}")
            tracked.add(saved)
        if current == before:
            continue
        if current != after and not (distribution and current is None):
            raise ValueError(f"Changed since installation, refusing to overwrite {name}")
        # A matching file can appear before the installer writes it
        if applied is not None and path not in applied:
            continue
        restore.append((path, saved, before, current))
    if game / "Content/Paks" / PACKAGE not in targets or distribution and not runtime <= targets:
        raise ValueError("Backup is missing the installed package")
    for entry in backup.rglob("*"):
        if linked(entry) or not entry.is_dir() and entry not in tracked:
            raise ValueError(f"Unexpected backup entry {entry}")
    if destination:
        link_directory(mod, Path(destination))
    for path, saved, before, expected in restore:
        if current_digest(path) != expected:
            raise ValueError(f"Target changed during rollback: {path}")
        if before:
            transfer(saved, path, before, replace=expected is not None, previous=expected)
        else:
            path.unlink()
    for name, before, _ in record["changes"]:
        path = managed(game, game / name)
        if current_digest(path) != before:
            if applied is not None and path not in applied:
                raise ValueError(
                    f"Unexpected change to {path}. Review the backup before retrying rollback."
                )
            raise ValueError(f"Restored file differs from backup: {name}")
    for entry in tracked - {manifest}:
        entry.unlink(missing_ok=True)
    manifest.unlink()
    for directory, _, _ in backup.walk(top_down=False):
        directory.rmdir()
    print("Restored previous installation")


def install(game, package, mod, old, backup, replace, receipt=None, native_only=False):
    mode = adapter_mode(game, mod, native_only)
    managed(backup.parent, backup)
    for path in old:
        if not managed_package(game, path):
            raise ValueError(f"Ambiguous package name. Refusing automatic replacement of {path}")
    sources = dict.fromkeys(old)
    sources[game / "Content/Paks" / PACKAGE] = package
    if mode == "managed":
        sources.update({mod / name: MOD / name for name in RUNTIME})
        if backup.name == "next":
            previous = json.loads((backup.parent / "restore.json").read_text())
            legacy = {mod / name for name in LEGACY}
            for name, _, after in previous["changes"]:
                path = game / name
                if after and path in legacy and path not in sources:
                    sources[path] = None
    if not replace and any(p.exists() for p in sources):
        raise ValueError(
            "Existing Human Factor files found. Review them and use install --replace to back them up."
        )
    commit(
        game,
        backup,
        mode,
        sources,
        receipt,
        runtime=None if native_only else runtime_identity(game / "Binaries/Win64"),
    )


def commit(
    game, backup, mode, sources, receipt, *, runtime=None, distribution=None, junction_target=None
):
    managed(backup.parent, backup)
    if distribution is not None and not distribution.keys() <= sources.keys():
        raise ValueError("Incomplete distribution installation plan")
    if backup.exists() or linked(backup):
        raise ValueError("Installation already managed. Use --upgrade or rollback first.")
    for path in sources:
        managed(game, path)
        if linked(path) or path.exists() and not path.is_file():
            raise ValueError(f"Unsafe installation target {path}")
    mod = game / "Binaries/Win64/ue4ss/Mods/human-factor"
    with TemporaryDirectory(dir=backup.parent) as tmp:
        changes = []
        for path, source in sources.items():
            name = str(path.relative_to(game))
            before = transfer(path, Path(tmp) / name) if path.is_file() else None
            after = source_digest(source) if source is not None else None
            if distribution and after != distribution.get(path):
                raise ValueError(f"File differs from distribution manifest: {path}")
            changes.append((name, before, after))
        record = dict(game=str(game), changes=changes, mode=mode, runtime=runtime)
        if junction_target:
            record["junction"] = str(junction_target)
        if receipt:
            record["receipt"] = transfer(receipt, Path(tmp) / "installed.json")
        (Path(tmp) / "restore.json").write_text(json.dumps(record), encoding="utf-8")
        Path(tmp).rename(backup)
    applied = set()
    try:
        if junction_target:
            if mod.resolve(strict=True) != junction_target:
                raise ValueError("Development link changed")
            unlink_directory(mod)
        for (target, source), (_, before, after) in zip(sources.items(), changes, strict=True):
            if current_digest(target) != before:
                raise ValueError(f"Target changed during installation: {target}")
            if before == after:
                continue
            if source is not None:
                transfer(source, target, after, replace=before is not None, previous=before)
            else:
                target.unlink()
            applied.add(target)
        for name, _, after in changes:
            path = game / name
            if current_digest(path) != after:
                raise ValueError(f"Installed file differs from plan: {name}")
        if (
            receipt
            and not distribution
            and digest(game / "Content/Paks" / PACKAGE)
            != json.loads((backup / "installed.json").read_bytes())["sha256"]
        ):
            raise ValueError("Installed package differs from receipt")
    except BaseException:
        rollback(game, backup, distribution=distribution, applied=applied)
        raise
    print("Installed and verified", PACKAGE, mode, "Backup", backup)
