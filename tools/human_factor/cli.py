"""Build and install Human Factor or analyze a local session"""

import argparse
import os
import struct
import subprocess
import sys
from pathlib import Path

from .assets.configuration import OPTIONS
from .resources import FROZEN, PACKAGE


def session(parser, argv, live):
    from .reference.observations import PROFILES

    parser.add_argument(
        "file", type=Path, help="Live human-factor.jsonl" if live else "Recorded human-factor.jsonl"
    )
    parser.add_argument("--profiles", nargs="+", choices=tuple(PROFILES), default=list(PROFILES))
    parser.add_argument(
        "--retention", type=float, help="Fraction of earlier evidence retained per choice (0 to 1)"
    )
    if live:
        parser.add_argument(
            "--adaptive",
            action="store_true",
            help="Start Adaptive mode when the game confirms a new session",
        )
        parser.add_argument("--launch", type=Path, help=argparse.SUPPRESS)
        parser.add_argument(
            "--reset-preferences", action="store_true", help="Clear saved team preferences"
        )
    else:
        parser.add_argument("--output", type=Path, required=True, help="New replay directory")
        parser.add_argument(
            "--merge",
            type=Path,
            nargs="+",
            default=[],
            metavar="CAPTURE",
            help="Include overlapping native captures in an offline replay",
        )
    parser.add_argument("--seed", help="Stable trait seed for replaying the same actor IDs")
    args = parser.parse_args(argv)
    if args.retention is not None and not 0 <= args.retention <= 1:
        parser.error("Retention must be between zero and one")
    if live:
        from .deployment.launch import listen

        return listen(args, parser)
    from .analysis.replay import replay

    return replay(args, parser)


def asset_options(parser):
    parser.add_argument("--include", nargs="+", choices=OPTIONS, default=[], help="Optional edits")
    parser.add_argument(
        "--uassetgui", type=Path, help="UAssetGUI 1.1.1+ for mapped Blueprint edits"
    )
    parser.add_argument("--mappings", type=Path, help="Matching build 155543 .usmap")
    parser.add_argument("--jmap", type=Path, help="Optional build 155543 reflection dump")
    parser.add_argument("--defaults", type=Path, help="Vanilla UE4SS probe log")


def pack(parser, argv):
    from .assets.builder import build

    parser.add_argument("vanilla", type=Path, help="Installed pakchunk0-Windows.pak")
    parser.add_argument("--repak", default="repak")
    parser.add_argument(
        "--asset-strength",
        type=float,
        default=1,
        help="Scale preset and Blueprint edits from 0 (INI only) to 1 (full strength)",
    )
    parser.add_argument(
        "--inspect",
        action="store_true",
        help="Validate vanilla presets and preview changes without packing",
    )
    parser.add_argument("--output", type=Path, default=Path(PACKAGE))
    asset_options(parser)
    args = parser.parse_args(argv)
    build(
        args.repak,
        args.vanilla,
        args.output,
        args.asset_strength,
        args.inspect,
        args.include,
        args.uassetgui,
        args.mappings,
        jmap=args.jmap,
        defaults=args.defaults,
    )


def deploy(parser, argv, command):
    from .deployment.deploy import execute

    parser.add_argument("--game", type=Path, help="Game installation folder (or set RON_HOME)")
    if command in ("build", "setup", "inspect", "install"):
        parser.add_argument("--repak", type=Path)
    if command in ("build", "setup", "inspect"):
        asset_options(parser)
        parser.add_argument(
            "--ini-only", action="store_true", help="Skip preset and Blueprint edits"
        )
    if command in ("build", "setup"):
        parser.add_argument(
            "--verify-clean",
            action="store_true",
            help="Repeat the conversion and compare the results",
        )
    if command in ("setup", "install"):
        replacement = parser.add_mutually_exclusive_group()
        replacement.add_argument(
            "--upgrade", action="store_true", help="Verify and back up the managed installation"
        )
        replacement.add_argument(
            "--replace", action="store_true", help="Back up existing Human Factor files"
        )
    if command in ("setup", "install", "play"):
        parser.add_argument(
            "--native-only",
            action="store_true",
            help="Development only. Test the package in isolation",
        )
    if command == "play":
        parser.add_argument(
            "--shadow", action="store_true", help="Launch in development Shadow mode"
        )
    if command == "analyze":
        analysis = parser.add_mutually_exclusive_group()
        analysis.add_argument(
            "--incremental", action="store_true", help="Analyze new complete records"
        )
        analysis.add_argument(
            "--finalize", action="store_true", help="Archive an interrupted launch"
        )
        analysis.add_argument(
            "--recheck", action="store_true", help="Reanalyze archived byte ranges"
        )
    args = parser.parse_args(argv)
    args.command = command
    if command == "play" and args.native_only and args.shadow:
        parser.error("--shadow requires the adapter. Omit --native-only or --shadow")
    return execute(args)


def main(argv=None):
    if FROZEN and os.name == "nt":
        # Child processes inherit the bundled DLL path
        import ctypes

        if not ctypes.windll.kernel32.SetDllDirectoryW(None):
            raise SystemExit("Could not restore Windows library search paths")
    argv = sys.argv[1:] if argv is None else argv
    desktop_launch = FROZEN and not argv
    commands = (
        "inspect",
        "build",
        "setup",
        "install",
        "junction",
        "play",
        "analyze",
        "rollback",
        "pack",
        "listen",
        "replay",
        "history",
        "freeze",
    )
    parser = argparse.ArgumentParser(prog="human-factor", description=__doc__)
    parser.add_argument("command", choices=commands, help="Run a command with --help for options")
    if not argv and not desktop_launch:
        parser.print_help()
        return 0
    command = parser.parse_args(["play"] if desktop_launch else argv[:1]).command
    parser = argparse.ArgumentParser(prog="human-factor " + command)
    args = argv[1:]
    try:
        if command == "history":
            from .analysis.replay import history

            return history(args)
        if command in ("listen", "replay"):
            return session(parser, args, command == "listen")
        if command == "pack":
            return pack(parser, args)
        if command == "freeze":
            from .deployment.freeze import build

            parser.add_argument("output", type=Path)
            return build(parser.parse_args(args).output.resolve())
        return deploy(parser, args, command)
    except KeyboardInterrupt:
        return 130
    except (
        OSError,
        ValueError,
        TypeError,
        KeyError,
        IndexError,
        struct.error,
        subprocess.SubprocessError,
    ) as error:
        if desktop_launch and os.name == "nt":
            ctypes.windll.user32.MessageBoxW(None, str(error), "Human Factor", 16)
        parser.error(str(error))
