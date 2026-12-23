import os
import secrets
import subprocess
import sys

from human_factor.assets.package import verified_package
from human_factor.assets.verification import fingerprint as digest
from human_factor.environment import HOME, running, runtime_identity
from human_factor.resources import FROZEN, PACKAGE, RUNTIME

from .install import adapter_mode, conflicts, managed, verified_changes


def play(args, game, mod, backup, old, mode):
    paks, win = game / "Content/Paks", game / "Binaries/Win64"
    vanilla = paks / "pakchunk0-Windows.pak"
    standalone = mode == "native"
    managed(backup.parent, backup)
    if not (backup / "restore.json").is_file():
        raise ValueError(
            "Missing installation record. Use install --replace for an existing installation."
        )
    record, installed = verified_changes(game, backup, mode)
    if old != [paks / PACKAGE] or old[0] not in installed:
        raise ValueError("Install the staged package before playing")
    adapter = record.get("runtime")
    if not standalone and (
        runtime_identity(win) != adapter
        or mode == "managed"
        and any(installed.get(mod / name) != adapter[name] for name in RUNTIME)
    ):
        raise ValueError(
            "Adapter or model changed since installation. Use setup --upgrade with the reviewed revision."
        )
    receipt = backup / "installed.json"
    audit = verified_package(receipt, old[0], vanilla, True)
    launcher = game.parent / "ReadyOrNot.exe"
    if not launcher.is_file():
        raise ValueError(
            "Launcher missing. Use human-factor listen --adaptive with Win64/human-factor.jsonl and launch manually."
        )
    if standalone:
        return subprocess.call([launcher])
    flags = [] if args.shadow else ["--adaptive"]
    from human_factor.analysis.validation.session import analyze, begin

    begin(win, HOME, audit, args.shadow, mode=mode, adapter=adapter)
    try:
        worker = [sys.executable] if FROZEN else [sys.executable, "-m", "human_factor"]
        result = subprocess.call(
            [*worker, "listen", win / "human-factor.jsonl", "--launch", launcher, *flags]
        )
    except KeyboardInterrupt:
        result = 130
    try:
        intact = (
            old == conflicts(paks, old[0])
            and digest(old[0]) == audit["sha256"]
            and adapter_mode(game, mod) == mode
            and runtime_identity(win) == adapter
            and all(digest(mod / f) == adapter[f] for f in RUNTIME)
        )
    except (OSError, ValueError):
        intact = False
    report = analyze(win, HOME, result, intact=intact, active=running())
    return result or (2 if report and report["state"] == "issues detected" else 0)


def listen(args, parser):
    if not args.file.parent.is_dir() or args.file.is_dir():
        parser.error("Provide a telemetry file in an existing directory")
    try:
        lock = args.file.with_name("semblance-shadow.lock").open("a+b")
    except OSError as error:
        parser.error(f"Cannot open runtime lock: {error}")
    with lock:
        _listen(args, parser, lock)


def _listen(args, parser, lock):
    from human_factor.reference.engine import run

    try:
        if os.name == "nt":
            import msvcrt

            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl

            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        parser.error(
            f"Cannot acquire runtime lock. Check for an existing Semblance process or a read-only folder: {error}"
        )
    if args.reset_preferences:
        try:
            args.file.with_name("semblance-preferences.json").unlink(missing_ok=True)
        except OSError as error:
            parser.error(f"Cannot reset team preferences: {error}")
        print("Semblance | team preferences reset", flush=True)
    token = secrets.token_hex(8)
    try:
        initial = None
        if args.launch:
            if running():
                parser.error("Ready or Not is already running")
            info = args.file.stat() if args.file.exists() else None
            initial = (info.st_ino, info.st_size) if info else (None, 0)
            subprocess.Popen([args.launch.resolve()], cwd=args.file.resolve().parent)
        run(
            args.file,
            args.profiles,
            token,
            args.retention,
            adaptive_start=args.adaptive,
            launched=bool(args.launch),
            initial=initial,
            seed=args.seed,
        )
    except KeyboardInterrupt:
        print("Semblance stopped")
        sys.exit(130)
    finally:
        output = args.file.with_name("semblance-shadow.txt")
        try:
            with output.open("rb") as stream:
                own_frame = stream.read(17) == f"{token} ".encode()
            if own_frame:
                output.unlink()
        except (FileNotFoundError, PermissionError):
            pass
