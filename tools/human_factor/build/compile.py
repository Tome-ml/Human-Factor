import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path
from tempfile import TemporaryDirectory

if sys.version_info < (3, 12) or sys.maxsize <= 2**32:
    sys.exit("Use 64-bit Python 3.12 or newer with -Python.")

from human_factor.analysis import probe
from human_factor.assets import builder
from human_factor.assets.blueprints import ARCHIVE
from human_factor.assets.package import verified_package
from human_factor.assets.verification import confirm_rebuild, fingerprint
from human_factor.build import acquire, artifacts, release
from human_factor.build.acquire import RUNTIME, asset_tools, dotnet, download
from human_factor.deployment import distribution
from human_factor.deployment.install import transfer
from human_factor.environment import HOME, installation, version
from human_factor.resources import PACKAGE

ROOT = release.ROOT
WORK = HOME / "build"
CACHE = HOME / "native-cache"
DIST = ROOT / "dist"


def arguments(argv):
    parser = argparse.ArgumentParser(
        prog="build.ps1",
        description="Build Human Factor for Windows x64.",
        epilog="Missing mappings can start the game. Supply -Mappings with a build 155543 .usmap.",
        allow_abbrev=False,
    )
    for key in ("install", "launch", "development", "local", "clean", "probe", "preferences"):
        parser.add_argument("--" + key, action="store_true")
    parser.add_argument("--research", action="store_true", help="Build the approved opt-in client")
    mode = parser.add_mutually_exclusive_group()
    for key in ("verify", "rollback", "analyze", "pakonly"):
        mode.add_argument("--" + key, action="store_true")
    for key in ("game", "repak", "uassetgui", "mappings", "jmap", "defaults", "cmake", "review"):
        parser.add_argument("--" + key, type=Path)
    args = parser.parse_args(argv)
    production = not (args.development or args.analyze or args.rollback or args.probe)
    if args.research and not production:
        parser.error("-Research applies to production builds and verification only")
    if args.preferences and not args.analyze:
        parser.error("-Preferences requires -Analyze")
    if args.review and not production:
        parser.error("-Review applies to production distributions only")
    if args.pakonly and any(v for k, v in vars(args).items() if k not in ("pakonly", "repak")):
        parser.error("-PakOnly packs the repository files and accepts only -Repak")
    if args.launch and not args.install:
        parser.error("-Launch requires -Install")
    if (args.verify or args.rollback or args.analyze) and (
        args.install or args.local or args.clean or args.cmake
    ):
        parser.error("Use -Verify, -Rollback or -Analyze separately from build and install options")
    if (args.rollback or args.analyze) and (
        args.development
        or args.repak
        or args.uassetgui
        or args.mappings
        or args.jmap
        or args.defaults
        or args.probe
    ):
        parser.error("Rollback and analysis do not take build options")
    if args.probe and (
        args.install or args.local or args.clean or args.defaults and not args.verify
    ):
        parser.error("Use -Probe alone for vanilla, or with -Verify for an installed package")
    if args.analyze and args.game:
        parser.error("-Analyze reads the native development logs in LocalAppData")
    return args


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, encoding="utf-8").rstrip("\n")


def checkout():
    if not (ROOT / ".git").exists():
        if not (ROOT / "pyproject.toml").is_file():
            raise ValueError("Expected the Human Factor source root")
        sha = None
        names = [p.name for p in ROOT.iterdir() if p.is_file()]
        for folder in ("src", "mod", "data", "tools", "tests", ".github"):
            names.extend(
                p.relative_to(ROOT).as_posix()
                for p in (ROOT / folder).rglob("*")
                if p.is_file()
                and "__pycache__" not in p.parts
                and not any(part.endswith(".egg-info") for part in p.parts)
            )
    else:
        sha = git("rev-parse", "--verify", "HEAD")
        if not re.fullmatch("[0-9a-f]{40}", sha) or git("rev-parse", "--show-prefix"):
            raise ValueError("Cannot identify checkout commit")
        if not git("status", "--porcelain=v1", "-z", "--untracked-files=all"):
            return sha, None
        names = git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")
    digest = hashlib.sha256()
    for name in sorted(names):
        if name and (ROOT / name).is_file():
            digest.update(name.encode() + b"\0" + bytes.fromhex(fingerprint(ROOT / name)))
    return sha, digest.hexdigest()


def cmake(given):
    found = given or shutil.which("cmake")
    if not found:
        vswhere = (
            Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
        )
        if vswhere.is_file():
            found = subprocess.check_output(
                [
                    vswhere,
                    "-latest",
                    "-products",
                    "*",
                    "-utf8",
                    "-requires",
                    "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
                    "-find",
                    r"**\CMake\bin\cmake.exe",
                ],
                encoding="utf-8",
            ).strip()
    if not found or not Path(found).is_file() or Path(found).name.lower() != "cmake.exe":
        raise ValueError(
            "Local build needs CMake 3.24+ (-CMake) and Visual Studio x64 C++ tools (MSVC 19.43+)"
        )
    os.environ["PATH"] = str(Path(found).resolve().parent) + os.pathsep + os.environ["PATH"]


def runtime(args, sha, dirty, config, tmp, source):
    if sha and not args.local and not args.clean and not args.research:
        try:
            if dirty:
                raise artifacts.Unavailable("Uncommitted source changes")
            if not source.pinned:
                raise artifacts.Unavailable("Semblance differs from the pinned inputs")
            artifacts.require_repository()
            origin = (
                git("remote", "get-url", "origin") if "origin" in git("remote").splitlines() else ""
            )
            if not re.fullmatch(
                r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
                + re.escape(artifacts.REPO)
                + r"(?:\.git)?/?",
                origin,
                re.I,
            ):
                raise artifacts.Unavailable(f"Origin is not github.com/{artifacts.REPO}")
            print(f"[2/6] Checking verified Windows {config} runtime")
            return tmp, artifacts.download_runtime(sha, config, CACHE, tmp / "mod")
        except artifacts.Unavailable as exc:
            print(f"{str(exc).rstrip('.')}. Falling back to local compilation.")
    print(f"[2/6] Compiling and testing Windows {config} runtime")
    cmake(args.cmake)
    work = tmp if args.clean else ROOT / "build"
    sdk = release.compile_sdk(source, release.sdk_work(source, work))
    build = release.compile_runtime(sdk, work, CACHE, args.development, research=args.research)
    return build, artifacts.manifest(build, build / "mod", sha, config, source)


def mapping(args, game, vanilla, roots, tmp):
    if args.mappings:
        return args.mappings.resolve()
    for file in sorted((CACHE / ARCHIVE).glob("*.usmap")):
        if file.stem == fingerprint(file):
            return file
    for folder in (
        *roots,
        game / distribution.WIN / "ue4ss",
        Path(os.environ["LOCALAPPDATA"]) / "UAssetGUI/Mappings",
    ):
        for file in folder.glob("*.usmap"):
            if (
                fingerprint(file)
                == "935e365c34284a3a0e3a365387227efe502607ce89a1e89091b25412a6cd7872"
            ):
                return file
    if args.verify:
        raise ValueError("No verified mapping cache for this installation. Rebuild first.")
    if fingerprint(vanilla) != ARCHIVE:
        raise ValueError("Unexpected original archive for build 155543")
    file = tmp / "155543.usmap"
    probe.mappings(game, download(CACHE, RUNTIME), file)
    return file


def check_game(args, tmp):
    game = installation(args.game)
    vanilla = game / "Content/Paks/pakchunk0-Windows.pak"
    launcher = game.parent / "ReadyOrNot.exe"
    if not launcher.is_file() or not vanilla.is_file():
        raise ValueError(
            f"Missing ReadyOrNot.exe or original pakchunk0-Windows.pak in {game.parent}"
        )
    with launcher.open("rb") as stream:
        header = stream.read(64)
        if header[:2] != b"MZ" or len(header) != 64:
            raise ValueError(f"Invalid Windows launcher at {launcher}")
        stream.seek(struct.unpack_from("<I", header, 60)[0])
        if stream.read(6) != b"PE\0\0\x64\x86":
            raise ValueError(f"Expected the x64 launcher at {launcher}")
    roots = (HOME / "tools", ROOT / "build/dependencies", Path(sys.executable).parent / "tools")
    exe = game / distribution.WIN / "ReadyOrNotSteam-Win64-Shipping.exe"
    if fingerprint(exe) != "b1a96b28e6a489e7ec418cb0311b5feef89f1c2d461dbe710be664ddb9ab7554":
        raise ValueError(f"Unexpected build 155543 game executable at {exe}")
    CACHE.mkdir(parents=True, exist_ok=True)
    repak, editor = asset_tools(CACHE, roots, args.repak, args.uassetgui)
    builder.check_version(repak, vanilla)
    dotnet(CACHE, tmp)
    maps = mapping(args, game, vanilla, roots, tmp)
    editor_version = version(editor)
    inputs = builder.tool_inputs(repak, 1, editor, maps, editor_version, args.jmap, args.defaults)
    print("Ready or Not 155543", game.parent)
    return game, vanilla, repak, editor, maps, editor_version, inputs


def cached_assets(root, vanilla, inputs, *, private=True):
    receipt = verified_package(
        root / "verified.json", root / PACKAGE, vanilla, True, private=private
    )
    if (
        receipt["build"] != "full"
        or receipt["strength"] != 1
        or receipt["options"]
        or any(receipt.get(k) != value for k, value in inputs.items())
    ):
        raise ValueError("Expected a full package built with the current tools and mappings")
    return receipt


def assets(args, root, vanilla, repak, editor, maps, version, inputs):
    audit = None
    private = args.review is None
    if not args.clean:
        try:
            audit = cached_assets(root, vanilla, inputs, private=private)
            if not private and audit.get("cleanRebuild") != audit["sha256"]:
                raise ValueError("A release needs two independent asset builds")
            print("Reusing verified package", audit["sha256"])
        except (FileNotFoundError, ValueError, KeyError, TypeError) as exc:
            if args.verify:
                raise ValueError(f"Rebuild the package first. {exc}") from exc
            audit = None
            if root.exists():
                print("Rebuilding package.", exc)
    if audit is None:
        root.mkdir(exist_ok=True)
        with TemporaryDirectory(dir=root) as folder:
            candidate = Path(folder)

            def generate(output, manifest):
                return builder.build(
                    repak,
                    vanilla,
                    output,
                    editor=editor,
                    mappings=maps,
                    jmap=args.jmap,
                    defaults=args.defaults,
                    private=private,
                    editor_version=version,
                    receipt=manifest,
                )

            manifest = candidate / "verified.json"
            try:
                first = generate(candidate / PACKAGE, manifest)
                if args.clean or not private:
                    other = generate(candidate / "repeat.pak", candidate / "repeat.json")
                    confirm_rebuild(manifest, first, other, full=True)
                audit = cached_assets(candidate, vanilla, inputs, private=private)
            except Exception:
                for failed in candidate.glob("*.failed.json"):
                    failed.replace(root / failed.name)
                raise
            for name in (PACKAGE, "verified.json"):
                (candidate / name).replace(root / name)
    cached = CACHE / ARCHIVE / (audit["mappings"] + ".usmap")
    if not args.verify and maps != cached:
        transfer(maps, cached, audit["mappings"])
    return audit


def prepare_pak(args):
    repak = args.repak or acquire.repak_tool(CACHE)
    target = DIST / PACKAGE
    acquire.write_changed(target, builder.pack_mod(repak, ROOT / "pak"))
    print(target)


def build(args, tmp):
    print("[1/6] Verifying checkout")
    sha, dirty = checkout()
    source = acquire.local_semblance(Path(os.environ["SEMBLANCE_ROOT"]))
    config = "development" if args.development else "production"
    WORK.mkdir(parents=True, exist_ok=True)
    review_path = HOME / "review.json"
    if not args.development and not args.review and review_path.is_file():
        args.review = review_path
    if (args.review or args.research) and not source.pinned:
        raise ValueError("Player releases require the pinned Semblance source")
    review = release.approval(args.review) if args.review else None
    name = release.distribution_name(args.development, review)
    receipt_name = config if review or args.development else "private"
    if args.research:
        receipt_name += "-research"
        if not review:
            name += "-research"
    target = DIST / f"{name}.zip"
    receipt = WORK / f"{receipt_name}.json"
    if args.verify:
        print("[2/6] Checking existing", target)
        record = json.loads(receipt.read_bytes())
        meta = record["runtime"]
        expected = artifacts.identity(sha, config, source)
        if (
            record["sourceChanges"] != dirty
            or record.get("research", False) != args.research
            or any(meta.get(k) != v for k, v in expected.items())
            or record["archive"] != release.verify_archive(target, record["files"])
        ):
            raise ValueError("Distribution does not match this checkout or configuration")
        release.verify_checksum(target, record["archive"])
        native = target
    else:
        CACHE.mkdir(parents=True, exist_ok=True)
        native, meta = runtime(args, sha, dirty, config, tmp, source)
    print("[3/6] Checking game installation and tools")
    game, vanilla, repak, *tools = check_game(args, tmp)
    print("[4/6] Verifying native assets" if args.verify else "[4/6] Building native assets")
    package = WORK / "assets" / PACKAGE
    audit = assets(args, package.parent, vanilla, repak, *tools)
    if review and audit["source"]["sha256"] != review["gameArchiveSha256"]:
        raise ValueError("Package source differs from the reviewed game archive")
    print(
        "[5/6] Checking pinned loader and notices"
        if args.verify
        else "[5/6] Assembling Human Factor"
    )
    loader = download(CACHE, RUNTIME)
    legal = release.distribution_notices(CACHE, review)
    if not review:
        print("Private build. Redistribution has not been approved.")
    files = release.assemble(
        native,
        loader,
        package.read_bytes(),
        legal,
        development=args.development,
        manifest=meta,
        from_archive=args.verify,
    )
    distribution.dependencies(game, files)
    if args.research:
        dll = files[release.MOD + "dlls/main.dll"]
        if b"winhttp.dll" not in dll.lower() or "research.tome.ml".encode("utf-16-le") not in dll:
            raise ValueError("Approved player client lacks the research transport")
    hashes = release.file_hashes(files)
    if hashes[release.PAK] != audit["sha256"]:
        raise ValueError("Package changed during assembly")
    print("[6/6] Verifying distribution")
    if checkout() != (sha, dirty) or acquire.inspect_semblance(source.root) != source:
        raise ValueError("Checkout or Semblance changed during build. Retry.")
    if args.verify:
        if record["files"] != hashes or record.get("private") is not (review is None):
            raise ValueError("Distribution differs from verified inputs")
        digest = record["archive"]
    else:
        digest = release.archive(target, files, hashes, review_path=args.review)
        record = dict(
            runtime=meta, sourceChanges=dirty, files=hashes, archive=digest, private=review is None
        )
        if args.research:
            record["research"] = True
        acquire.write_changed(receipt, json.dumps(record, indent=2))
    origin = f"Commit {sha}" if sha else f"Source SHA-256 {dirty}"
    if sha and dirty:
        origin += " (modified)"
    print(target, origin, "SHA-256 " + digest, sep="\n")
    if args.install:
        distribution.deploy(game, files, receipt, repak, package, audit["files"])
    if args.verify or args.launch:
        distribution.inspect(game, hashes, repak, package, audit["files"], verify=True)
    if args.probe:
        probe.stage(WORK, audit, True)
    if args.launch:
        distribution.launch(game, args.development)


def main(argv=None):
    args = arguments(argv)
    if os.name != "nt":
        raise ValueError("Local packaging requires Windows x64")
    if args.analyze:
        acquire.local_semblance(Path(os.environ["SEMBLANCE_ROOT"]))
        sys.exit(distribution.analyze(args.preferences))
    if args.rollback:
        return distribution.restore(installation(args.game))
    if args.pakonly:
        return prepare_pak(args)
    with TemporaryDirectory(prefix="hf-") as folder:
        if args.probe and not args.verify:
            distribution.closed()
            _, vanilla, repak, editor, maps, _, inputs = check_game(args, Path(folder))
            WORK.mkdir(parents=True, exist_ok=True)
            audit = probe.vanilla(WORK, vanilla, repak, editor, maps, args.jmap, inputs)
            return probe.stage(WORK, audit, False)
        build(args, Path(folder))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (
        OSError,
        ValueError,
        TypeError,
        KeyError,
        IndexError,
        struct.error,
        zipfile.BadZipFile,
        subprocess.SubprocessError,
    ) as error:
        sys.exit(f"Human Factor build failed. {error}")
