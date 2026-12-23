import json
import os
import re
import time
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.assets.verification import fingerprint
from human_factor.build import release
from human_factor.build.pe import Image
from human_factor.deployment import install
from human_factor.environment import HOME, running
from human_factor.resources import MOD, PACKAGE

WIN = Path("Binaries/Win64")
MODS = WIN / "ue4ss/Mods"
PAKS = Path("Content/Paks")
STOCK_SETTINGS = {
    "c96a3b1ac2f29f4aca3c72198eb557075ee30fc1d1186c332a025a8d2e66bd48",
    "154bd4cf6042e8a927caa02de49b0c2619b51eb0e2690380a66e6e5de9e71975",
}


def targets(game):
    files = sorted(release.FILES, key=lambda name: name.endswith("dwmapi.dll"))
    return {game / Path(name).relative_to("ReadyOrNot"): name for name in files}


def closed():
    if running():
        raise ValueError("Close Ready or Not before installing, restoring or launching")


def restore(game):
    closed()
    backup = install.current_backup(HOME.resolve())
    if not backup.is_dir():
        raise ValueError("No previous installation recorded")
    install.rollback(game, backup, distribution=targets(game))


def dependencies(game, files):
    for name in (k for k in files if k.endswith(".dll")):
        for dll, symbols in Image(files[name]).imports():
            if dll.startswith("api-ms-win-") or dll == "ue4ss.dll":
                continue
            local = game / WIN / dll
            path = Path(os.environ["SystemRoot"]) / "System32" / dll
            if dll.startswith(("msvcp", "vcruntime")) and local.is_file():
                path = local
            if not path.is_file() or symbols - Image(path.read_bytes()).exports(ordinals=True):
                raise ValueError(
                    f"Missing or incompatible {dll} for {name}. Check Windows and the x64 Visual C++ runtime."
                )


def inspect(game, hashes, repak, package, assets, *, verify=False, previous=()):
    paths = targets(game)
    win, mods, paks = game / WIN, game / MODS, game / PAKS
    for path in (*paths, mods):
        install.managed(game, path)
    flat = install.managed(game, win / "UE4SS.dll")
    if (win / "override.txt").exists():
        raise ValueError(f"UE4SS loader path overridden by {win / 'override.txt'}")
    if flat.exists() and (verify or fingerprint(flat) != hashes[release.UE + "UE4SS.dll"]):
        raise ValueError(f"Conflicting loader at {flat}")
    if not verify:
        for name in ("dwmapi.dll", "ue4ss/UE4SS.dll", "ue4ss/UE4SS-settings.ini", "ue4ss/LICENSE"):
            path = win / name
            if not path.exists():
                continue
            digest = fingerprint(path)
            if name == "ue4ss/UE4SS-settings.ini" and digest in STOCK_SETTINGS:
                continue
            if digest != hashes[paths[path]]:
                raise ValueError(
                    f"Existing loader or settings differ. Back up and resolve {path} first."
                )
    elif (win / "dwmapi.dll").exists() and not (win / "ue4ss/UE4SS.dll").is_file():
        raise ValueError("Orphaned dwmapi.dll. Run -Install to restore ue4ss/UE4SS.dll.")
    junction = None
    for entry in mods.iterdir() if mods.is_dir() else ():
        if entry == mods / "human-factor":
            junction = entry.resolve(strict=True) if install.linked(entry) else None
            if junction not in (MOD, MOD.parent):
                raise ValueError(f"Resolve the previous adapter before installing: {entry}")
            print("Development junction", entry, "->", junction)
            continue
        if entry == mods / "HumanFactor":
            dll = entry / "dlls/main.dll"
            if dll.exists():
                data = dll.read_bytes()
                if b"HFSubmit" not in data or b"HFWork" not in data:
                    raise ValueError(f"Unknown native mod at {entry}")
            script = entry / "Scripts/main.lua"
            if script.exists() and b"HFSubmit" not in script.read_bytes():
                raise ValueError(f"Unrecognized Human Factor script at {script}")
            legacy = game / install.LEGACY_NOTICE
            if not verify and legacy in previous:
                paths[legacy] = None
            if any(install.linked(p) or (p.is_file() and p not in paths) for p in entry.rglob("*")):
                raise ValueError(f"Unrecognized Human Factor installation at {entry}")
            continue
        if install.linked(entry) or not entry.is_dir():
            continue
        dll = entry / "dlls/main.dll"
        if (
            "humanfactor" in re.sub("[^a-z]", "", entry.name.lower())
            or any(
                (entry / "Scripts" / n).is_file()
                for n in ("HF_Assistance.lua", "swat/assistance.lua")
            )
            or dll.is_file()
            and b"HFSubmit" in dll.read_bytes()
        ):
            raise ValueError(f"Conflicting Human Factor adapter at {entry}")
    for config in (mods / "mods.txt", mods / "mods.json"):
        if config.exists() and re.search(
            "human[-_ ]?factor", config.read_text(encoding="utf-8-sig"), re.I
        ):
            raise ValueError(f"Resolve explicit Human Factor load rules in {config}")
    old = install.conflicts(paks, package)
    for path in old:
        if not install.managed_package(game, path):
            raise ValueError(f"Unrecognized Human Factor package {path}")
        install.managed(game, path)
        print("Existing Human Factor package", path)
    install.check_overrides(repak, paks, old, assets, strict=True)
    if verify:
        if (
            not old
            and not junction
            and not any(p.exists() for p in paths if p.is_relative_to(mods))
        ):
            raise ValueError("Human Factor is not installed")
        if junction or old != [paks / PACKAGE]:
            raise ValueError(
                f"Expected one installed {PACKAGE}. Found {', '.join(map(str, old)) or 'none'}"
            )
        backup = install.current_backup(HOME.resolve())
        if not backup.is_dir():
            raise ValueError("No managed Human Factor installation recorded")
        _, installed = install.verified_changes(game, backup, "distribution")
        if installed != {path: hashes[name] for path, name in paths.items()}:
            raise ValueError("Installed files differ from the build manifest")
        print("Installed files match the distribution")
    return old, junction


def deploy(game, files, receipt, repak, package, assets):
    closed()
    session = HOME / "session.json"
    if session.exists() and not json.loads(session.read_bytes()).get("finalized"):
        raise ValueError("Finalize the previous session with human-factor analyze --finalize first")
    hashes = json.loads(receipt.read_bytes())["files"]
    if set(hashes) != release.FILES or hashes != release.file_hashes(files):
        raise ValueError("Distribution files differ from the verified receipt")
    HOME.mkdir(parents=True, exist_ok=True)
    backup = install.current_backup(HOME.resolve())
    installed = install.verified_changes(game, backup, "distribution")[1] if backup.exists() else {}
    old, junction = inspect(game, hashes, repak, package, assets, previous=installed)
    flat = game / WIN / "UE4SS.dll"
    paths = targets(game)
    expected = {path: hashes[name] for path, name in paths.items()}
    if backup.exists():
        if (
            installed == expected
            and not junction
            and not flat.exists()
            and old == [game / PAKS / PACKAGE]
        ):
            print("Already installed and verified")
            return
        backup = install.managed(backup, backup / "next")
    with TemporaryDirectory() as tmp:
        sources = dict.fromkeys(old)
        if game / install.LEGACY_NOTICE in installed:
            sources[game / install.LEGACY_NOTICE] = None
        if flat.exists():
            sources[flat] = None
        for path, name in paths.items():
            source = Path(tmp) / name
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_bytes(files[name])
            sources[path] = source
        closed()
        install.commit(
            game,
            backup,
            "distribution",
            sources,
            receipt,
            distribution=expected,
            junction_target=junction,
        )


def launch(game, development):
    closed()
    state = HOME / "Development" if development else HOME
    log = game / WIN / "ue4ss/UE4SS.log"
    errors = state / "errors.log"
    crashes = Path(os.environ["LOCALAPPDATA"]) / "ReadyOrNot/Saved/Crashes"
    previous = set(crashes.glob("*"))
    initial = {p: p.read_bytes() if p.is_file() else b"" for p in (log, errors)}

    def fresh(path):
        if not path.is_file():
            return ""
        data = path.read_bytes().removeprefix(initial[path])
        return data.decode("utf-8", errors="replace")

    os.startfile("steam://rungameid/1144200")
    started = False
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        alive = running()
        if (started and not alive) or set(crashes.glob("*")) - previous:
            raise ValueError(f"Game exited or crashed during startup. Check {crashes} and {log}")
        if alive and not started:
            print("Ready or Not started. Waiting for native bindings.")
            started = True
        messages = fresh(log)
        if fresh(errors).strip() or re.search(
            r"(?im)^.*(?:HumanFactor|Human Factor|main\.dll|main\.lua|UE4SS).*(?:failed|error|not found)"
            r"|^.*(?:failed|error|missing).*(?:HumanFactor|Human Factor|main\.dll|main\.lua)",
            messages,
        ):
            raise ValueError(f"Startup diagnostics reported a problem. Check {log} and {errors}")
        if (
            started
            and "UE4SS - v4.0.0 - Git SHA #30afe5ff" in messages
            and "[Human Factor] Native bindings initialized" in messages
            and "[Human Factor] Semblance adaptive frame received" in messages
        ):
            print("UE4SS loaded Human Factor. Semblance returned an adaptive frame.")
            return
        time.sleep(2)
    if not started:
        raise ValueError("Steam did not start Ready or Not within 120 seconds")
    raise ValueError(f"Game running, initialization unconfirmed. Check {log}")


def analyze(preferences=False):
    from human_factor.analysis.recording import analyze_recording

    return analyze_recording(HOME / "Development", running(), preferences)
