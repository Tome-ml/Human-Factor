import argparse
import json
import os
import shutil
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.assets import builder as native
from human_factor.assets.package import verified_package
from human_factor.assets.verification import confirm_rebuild
from human_factor.environment import HOME, installation, running, runtime, tool, version
from human_factor.resources import PACKAGE

from . import install
from .launch import play


def asset_tools(args, win, roots):
    editor = tool(args.uassetgui, "UAssetGUI.exe", roots)
    folders = (
        *roots,
        win / "ue4ss",
        Path(os.environ.get("LOCALAPPDATA", Path.home())) / "UAssetGUI/Mappings",
    )

    def discover(path, extension, key):
        if path:
            return path
        found = sorted(
            {
                p.resolve()
                for folder in folders
                if folder.is_dir()
                for p in folder.rglob("*." + extension)
            }
        )
        if len(found) == 1:
            return found[0]
        if found:
            print("Multiple candidates, select --" + key, *found)

    maps = discover(args.mappings, "usmap", "mappings")
    if not args.ini_only:
        args.jmap = discover(args.jmap, "jmap", "jmap")
    return editor, maps, version(editor)


def execute(args):
    if args.command == "setup":
        execute(argparse.Namespace(**(vars(args) | {"command": "build"})))
        return execute(argparse.Namespace(**(vars(args) | {"command": "install"})))
    game = installation(args.game)
    win, paks = game / "Binaries/Win64", game / "Content/Paks"
    mod = win / "ue4ss/Mods/human-factor"
    vanilla = paks / "pakchunk0-Windows.pak"
    command = args.command
    home = HOME.resolve()
    backup = install.current_backup(home)
    stage = install.managed(home, home / "stage")
    package = stage / PACKAGE
    receipt = stage / "verified.json"
    print("Game", game)
    if command in ("install", "rollback", "play", "junction") and running():
        raise ValueError("Close Ready or Not first")
    if command == "analyze":
        from human_factor.analysis.validation.session import analyze

        if args.finalize and running():
            raise ValueError("Close Ready or Not before finalizing")
        result = analyze(
            win, HOME, incremental=args.incremental, finalize=args.finalize, recheck=args.recheck
        )
        return 2 if result and result["state"] == "issues detected" else 0
    session = HOME / "session.json"
    if (
        command in ("install", "rollback", "junction")
        and session.exists()
        and not json.loads(session.read_text()).get("finalized")
    ):
        raise ValueError("Resolve the unfinished session with analyze --finalize first")
    if (
        command in ("install", "play", "junction")
        and (mod.parent / "HumanFactor/dlls/main.dll").exists()
    ):
        raise ValueError("Remove the bundled native mod before using the development adapter")
    if command == "junction":
        return install.junction(game, mod)
    if command == "rollback":
        return install.rollback(game, backup)
    if command in ("install", "play"):
        old = install.conflicts(paks, package)
        for path in old:
            print("Existing Human Factor package", path)
    standalone = getattr(args, "native_only", False)
    mode = install.adapter_mode(game, mod, standalone)
    print("Installation mode", mode, "Rollback pending", backup.exists())
    if not standalone:
        runtime(win, command in ("install", "play"))
        for entry in mod.parent.iterdir() if mod.parent.is_dir() else ():
            if (
                entry != mod
                and (entry / "enabled.txt").is_file()
                and any(
                    (entry / f).is_file()
                    for f in ("Scripts/HF_Assistance.lua", "Scripts/swat/assistance.lua")
                )
            ):
                raise ValueError(f"Duplicate Human Factor adapter: {entry}")
    if command == "play":
        return play(args, game, mod, backup, old, mode)
    if not vanilla.is_file():
        raise ValueError(f"Expected build 155543 archive at {vanilla}")
    tools = (HOME / "tools", Path(sys.executable).parent / "tools")
    repak = tool(args.repak, "repak.exe", tools) or shutil.which("repak")
    if command == "install":
        audit = verified_package(receipt, package, vanilla, True)
        install.check_overrides(repak, paks, old, audit["files"])
        if args.upgrade:
            backup = install.upgrade_slot(game, backup, old, mod, mode)
        return install.install(
            game, package, mod, old, backup, args.replace or args.upgrade, receipt, standalone
        )

    editor, maps, release = asset_tools(args, win, tools)
    print("repak", repak, "UAssetGUI", editor, release or "version unknown", "USMAP", maps)
    if not repak:
        raise ValueError("Provide --repak pointing to repak 0.2.3")
    full = not args.ini_only
    if not full and "collision" in args.include:
        raise ValueError("Collision requires a full build")
    HOME.mkdir(parents=True, exist_ok=True)
    build_options = dict(
        editor=editor, mappings=maps, editor_version=release, jmap=args.jmap, defaults=args.defaults
    )
    if command == "inspect":
        if full and not (
            editor
            and editor.is_file()
            and maps
            and maps.is_file()
            and maps.suffix.lower() == ".usmap"
        ):
            path = HOME / "ini-inspection.json"
            native.build(
                repak, vanilla, package, 0, True, set(args.include) - {"collision"}, receipt=path
            )
            raise ValueError(
                f"Only INI files inspected at {path}. Full inspection requires UAssetGUI 1.1.1+ "
                "and --mappings pointing to a build 155543 .usmap. A .jmap cannot deserialize assets."
            )
        path = HOME / "inspection.json"
        native.build(
            repak, vanilla, package, int(full), True, args.include, receipt=path, **build_options
        )
        print("Inspection", path)
        return

    with TemporaryDirectory(dir=HOME) as tmp:
        candidate = Path(tmp) / "stage"
        candidate.mkdir()
        manifest = candidate / "verified.json"
        try:
            native.build(
                repak,
                vanilla,
                candidate / PACKAGE,
                int(full),
                options=args.include,
                receipt=manifest,
                **build_options,
            )
            first = verified_package(manifest, candidate / PACKAGE, vanilla, False)
            inspection = HOME / "inspection.json"
            if inspection.is_file():
                inspected = json.loads(inspection.read_text(encoding="utf-8"))
                if (
                    inspected.get("build") == first["build"]
                    and inspected.get("builder") == first["builder"]
                    and inspected.get("options") == first["options"]
                    and any(
                        inspected.get(key) != first.get(key)
                        for key in ("mappings", "jmap", "defaults", "tools", "source", "plan")
                    )
                ):
                    raise ValueError(
                        "Inputs or edit plan changed since inspection. Inspect the current inputs again."
                    )
            if args.verify_clean:
                repeated = Path(tmp) / "repeat.pak"
                other = native.build(
                    repak, vanilla, repeated, int(full), options=args.include, **build_options
                )
                confirm_rebuild(manifest, first, other)
        except Exception:
            failed = manifest.with_suffix(".failed.json")
            if failed.exists():
                failed.replace(HOME / "build.failed.json")
            raise
        previous = HOME / "previous-stage"
        if previous.exists():
            raise ValueError(
                f"Previous stage still present at {previous}. Check it before rebuilding."
            )
        if stage.exists():
            stage.rename(previous)
        try:
            candidate.rename(stage)
        except BaseException:
            if previous.exists():
                previous.rename(stage)
            raise
        if previous.exists():
            shutil.rmtree(previous)
        print("Staged", package, "Receipt", receipt)
