import csv
import hashlib
import os
import re
import shutil
import subprocess
import sys
from importlib.resources import files as package_files
from pathlib import Path

from human_factor.assets.verification import fingerprint as digest
from human_factor.resources import FROZEN, runtime_sources

HOME = Path(os.environ.get("LOCALAPPDATA", Path.home())) / "Tome.ml" / "HumanFactor"


def installation(given):
    roots = [given] if given else []
    if not given:
        if os.environ.get("RON_HOME"):
            roots.append(Path(os.environ["RON_HOME"]))
        steam = Path(os.environ.get("ProgramFiles(x86)", "C:/Program Files (x86)")) / "Steam"
        if os.name == "nt":
            import winreg

            try:
                with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as key:
                    steam = Path(winreg.QueryValueEx(key, "SteamPath")[0])
            except OSError:
                pass
        libraries = [steam]
        if os.name == "nt":
            libraries.extend(Path(drive) / "Program Files (x86)/Steam" for drive in os.listdrives())
        for base in dict.fromkeys(libraries):
            index = base / "steamapps/libraryfolders.vdf"
            if index.is_file():
                libraries.extend(
                    Path(p.replace("\\\\", "\\"))
                    for p in re.findall(
                        r'"path"\s*"([^"]+)"', index.read_text(encoding="utf-8-sig")
                    )
                )
        roots.extend(p / "steamapps/common/Ready Or Not" for p in libraries)
    for base in dict.fromkeys(roots):
        for game in (base / "ReadyOrNot", base):
            if (game / "Content/Paks").is_dir() and (game / "Binaries/Win64").is_dir():
                return game.resolve()
    raise ValueError("Ready or Not not found. Pass --game pointing to the installation folder.")


def tool(path, name, roots):
    if path:
        return path.resolve()
    found = shutil.which(name)
    if found:
        return Path(found)
    for root in roots:
        for candidate in (root / name, root / Path(name).stem / name):
            if candidate.is_file():
                return candidate.resolve()


def version(exe):
    if os.name != "nt" or not exe or not exe.is_file():
        return ""
    result = subprocess.run(
        [
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "(Get-Item -LiteralPath $env:HF_FILE).VersionInfo.ProductVersion",
        ],
        capture_output=True,
        text=True,
        env=dict(os.environ, HF_FILE=str(exe)),
        timeout=15,
    )
    return result.stdout.strip()


def runtime_files(win):
    for path in (win / "ue4ss/UE4SS.dll", win / "UE4SS.dll"):
        if path.is_file():
            yield path
    for path in (win / "ue4ss/Mods").rglob("*.lua"):
        if path.name.lower() == "uehelpers.lua" or path.parent.name.lower() == "uehelpers":
            yield path


def runtime(win, strict):
    dll = None
    helpers = 0
    for path in runtime_files(win):
        if path.suffix.lower() == ".dll":
            dll = dll or path
        elif path.name.lower() in ("uehelpers.lua", "init.lua"):
            helpers += 1
    release = version(dll)
    print(
        "UE4SS",
        release or ("version unknown" if dll else "missing"),
        "UEHelpers candidates",
        helpers,
    )
    revision = re.search(r"(?i)(?:^|[-+ ])g?([0-9a-f]{8,40})(?:$|[-+ ])", release)
    if not release or not revision:
        log = win / "ue4ss/UE4SS.log"
        found = None
        if dll and log.is_file() and log.stat().st_mtime_ns >= dll.stat().st_mtime_ns:
            with log.open("rb") as source:
                found = re.search(
                    rb"UE4SS - v([0-9.]+) - Git SHA #([0-9a-fA-F]+)", source.read(4096)
                )
        if found:
            if strict and (found[1] != b"4.0.0" or not found[2].lower().startswith(b"30afe5ff")):
                raise ValueError("UE4SS startup log identifies a different build")
            print("UE4SS identity from local startup log", found[0].decode())
        else:
            print("UE4SS build identity unverified. Check revision 30afe5ff in the UE4SS log.")
    if strict and revision and not revision[1].lower().startswith("30afe5ff"):
        raise ValueError("Unexpected UE4SS revision. Expected 30afe5ff.")
    if strict and (
        not dll or not helpers or (release and not re.search(r"(?<!\d)4\.0\.0(?!\d)", release))
    ):
        raise ValueError(
            "Install UE4SS 4.0.0 revision 30afe5ff and shared UEHelpers in Win64/ue4ss"
        )


def inference_fingerprints():
    root = package_files("semblance")
    hashes = {}
    for directory in ("", "learning"):
        for path in root.joinpath(directory).iterdir():
            if path.name.endswith(".py"):
                key = "/".join(filter(None, ("semblance", directory, path.name)))
                hashes[key] = hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest()
    if "semblance/__init__.py" not in hashes or "semblance/learning/__init__.py" not in hashes:
        raise ValueError("Missing Semblance inference sources")
    return hashes


def runtime_identity(win=None):
    files = {name: digest(path) for name, path in runtime_sources().items()}
    files.update(inference_fingerprints())
    if FROZEN:
        files["launcher"] = digest(Path(sys.executable))
    if win:
        files.update(
            (p.relative_to(win).as_posix(), digest(p)) for p in runtime_files(win) if p.is_file()
        )
    return files


def running():
    if os.name != "nt":
        raise ValueError("Installation, rollback and play require Windows")
    tasks = subprocess.check_output(["tasklist", "/FO", "CSV", "/NH"], text=True, errors="replace")
    return any(
        row and row[0].casefold().startswith("readyornot") for row in csv.reader(tasks.splitlines())
    )
