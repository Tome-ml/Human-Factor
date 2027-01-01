import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import urllib.request
import zipfile
from dataclasses import dataclass
from functools import cache
from pathlib import Path, PurePosixPath

if __name__ == "__main__" and not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from human_factor.assets.verification import fingerprint
from human_factor.build.pe import Image, verify

ROOT = Path(__file__).resolve().parents[3]
if Path(__file__).resolve().parents[2].name != "tools" and "HF_SOURCE_ROOT" in os.environ:
    ROOT = Path(os.environ["HF_SOURCE_ROOT"]).resolve()
MODEL_INPUTS = (
    "CMakeLists.txt",
    "pyproject.toml",
    "MANIFEST.in",
    "DESIGN.md",
    "LICENSE",
    "README.md",
    "native",
    "src",
)


@cache
def project():
    path = ROOT / "pyproject.toml"
    if not path.is_file():
        raise ValueError("Set HF_SOURCE_ROOT to the Human Factor checkout for native builds")
    return tomllib.loads(path.read_text(encoding="utf-8"))


def pin():
    model = project()["tool"]["human-factor"]["semblance"]
    if (
        model["repository"] != "Tome-ml/Semblance"
        or not re.fullmatch("[0-9a-f]{40}", model["revision"])
        or not re.fullmatch("[0-9a-f]{64}", model["sha256"])
    ):
        raise ValueError("Expected a full Tome-ml/Semblance commit and source SHA-256")
    return model


@dataclass(frozen=True)
class Source:
    root: Path
    sha256: str

    @property
    def pinned(self):
        return self.sha256 == pin()["sha256"]

    @property
    def identity(self):
        if self.pinned:
            return dict(pin())
        return dict(version=pin()["version"], sha256=self.sha256, revision=None, repository=None)


def inspect_semblance(root):
    if root.is_symlink() or root.is_junction():
        raise ValueError(f"Unexpected link in Semblance inputs: {root}")
    root = root.resolve(strict=True)
    manifest = (root / "pyproject.toml").read_text(encoding="utf-8")
    metadata = tomllib.loads(manifest)["project"]
    version = pin()["version"]
    cmake = (root / "CMakeLists.txt").read_text(encoding="utf-8")
    sdk = re.search(r"(?m)^\s*project\(\s*Semblance\s+VERSION\s+([^\s)]+)", cmake)
    sdk_version = sdk[1] if sdk else None
    # The SDK reads the version line as plain text
    if (
        sdk_version == "${CMAKE_MATCH_1}"
        and 'file(STRINGS pyproject.toml package_version REGEX "^version = ")' in cmake
        and 'if(NOT package_version MATCHES "' in cmake
        and re.findall(r"(?m)^version = .*$", manifest) == [f'version = "{version}"']
    ):
        sdk_version = metadata["version"]
    if (
        metadata["name"] != "tome-ml-semblance"
        or metadata["version"] != version
        or metadata["license"] != "Apache-2.0"
        or metadata.get("license-files") != ["LICENSE"]
        or sdk_version != version
        or not all(
            (root / name).is_file()
            for name in (
                "LICENSE",
                "MANIFEST.in",
                "DESIGN.md",
                "README.md",
                "src/semblance/__init__.py",
                "src/semblance/_native_agent.py",
                "src/semblance/_validation.py",
                "src/semblance/agent.py",
                "src/semblance/character.py",
                "src/semblance/py.typed",
                "src/semblance/ranking.py",
                "src/semblance/learning/__init__.py",
                "src/semblance/learning/_native.py",
                "src/semblance/learning/expectations.py",
                "src/semblance/learning/outcomes.py",
                "src/semblance/learning/preferences.py",
                "native/include/semblance/semblance.hpp",
                "native/src/adaptation.cpp",
                "native/src/agent.cpp",
                "native/src/character.cpp",
                "native/src/decisions.cpp",
                "native/src/internal.hpp",
                "native/src/learning.cpp",
                "native/src/outcomes.cpp",
                "native/src/physiology.cpp",
                "native/src/random.cpp",
                "native/src/restore.cpp",
                "native/src/serialization.hpp",
                "native/src/social.cpp",
                "native/src/state.cpp",
            )
        )
    ):
        raise ValueError(f"Expected Semblance {version} Python sources and native SDK at {root}")

    # The source digest omits these wheel inputs
    for name in ("setup.py", "setup.cfg"):
        path = root / name
        if path.exists() or path.is_symlink() or path.is_junction():
            raise ValueError(f"Unexpected Semblance build input: {name}")

    files = {}
    paths = [root / name for name in MODEL_INPUTS]
    while paths:
        path = paths.pop()
        if path.is_symlink() or path.is_junction():
            raise ValueError(f"Unexpected link in Semblance inputs: {path}")
        if path.is_dir():
            paths.extend(
                p
                for p in path.iterdir()
                if p.name != "__pycache__" and not p.name.endswith(".egg-info")
            )
        else:
            files[path.relative_to(root).as_posix()] = path
    digest = hashlib.sha256()
    for name, path in sorted(files.items()):
        data = path.read_bytes().replace(b"\r\n", b"\n")
        digest.update(name.encode() + b"\0" + hashlib.sha256(data).digest())
    return Source(root, digest.hexdigest())


def local_semblance(root):
    from importlib.util import find_spec

    source = inspect_semblance(root)
    spec = find_spec("semblance")
    if (
        not spec
        or not spec.origin
        or Path(spec.origin).resolve() != source.root / "src/semblance/__init__.py"
    ):
        raise ValueError("Use the same Semblance source directory for PYTHONPATH and the SDK")
    return source


def extract_semblance(archive, target):
    target.mkdir()
    target = target.resolve()
    with tarfile.open(fileobj=archive, mode="r:gz") as tar:
        top = tar.next()
        if not top or not top.isdir() or top.name != f"Semblance-{pin()['revision']}":
            raise ValueError("Expected the pinned Semblance revision in the archive root")
        prefix = PurePosixPath(top.name)
        for member in tar:
            path = PurePosixPath(member.name)
            if (
                not path.is_relative_to(prefix)
                or ".." in path.parts
                or "\\" in member.name
                or ":" in member.name
            ):
                raise ValueError("Unexpected archive path")
            relative = path.relative_to(prefix)
            if member.isdir() or not relative.parts or relative.parts[0] not in MODEL_INPUTS:
                continue
            dest = target / relative
            if not member.isfile() or not dest.resolve().is_relative_to(target):
                raise ValueError("Unexpected archive path")
            dest.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(member) as src, dest.open("xb") as out:
                shutil.copyfileobj(src, out)
    if not inspect_semblance(target).pinned:
        raise ValueError("Semblance build inputs do not match the pinned SHA-256")


def fetch_semblance(target, *, cache=False):
    if target.is_symlink() or target.is_junction():
        raise ValueError(f"Unexpected link in Semblance inputs: {target}")
    target = target.resolve()
    if target.is_relative_to(ROOT):
        raise ValueError("Choose a Semblance directory outside the Human Factor checkout")
    model = pin()
    if cache:
        target = target / model["sha256"][:16]
    if target.exists():
        if cache and inspect_semblance(target).pinned:
            return target
        raise ValueError(
            f"Refusing to overwrite {target}. Choose a new directory or use -SemblanceRoot."
        )
    target.parent.mkdir(parents=True, exist_ok=True)
    print("Fetching Semblance", model["version"], model["revision"], file=sys.stderr)
    with (
        tempfile.TemporaryDirectory(dir=target.parent) as work,
        tempfile.TemporaryFile() as archive,
    ):
        url = f"https://codeload.github.com/{model['repository']}/tar.gz/{model['revision']}"
        with urllib.request.urlopen(url, timeout=180) as stream:
            shutil.copyfileobj(stream, archive)
        archive.seek(0)
        prepared = Path(work) / "source"
        extract_semblance(archive, prepared)
        prepared.rename(target)
    return target


REVISION = "30afe5fff94a94c2313e220b2002059a080da9a0"
RUNTIME = "UE4SS_v4.0.0.zip"
JSON = "https://raw.githubusercontent.com/nlohmann/json/v3.12.0/"
INPUTS = {
    RUNTIME: (
        "https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v4.0.0/" + RUNTIME,
        "251ad0d1381a241750e036f5918cbf2b5d7ec58ebc608cb2dd09d459d0c81e45",
    ),
    "sdk.zip": (
        "https://codeload.github.com/UE4SS-RE/RE-UE4SS/zip/" + REVISION,
        "41a74c8aa6861a6de661dd8642335bd01bc3431be38b1ef2a0674514e8696973",
    ),
    "json.hpp": (
        JSON + "single_include/nlohmann/json.hpp",
        "aaf127c04cb31c406e5b04a63f1ae89369fccde6d8fa7cdda1ed4f32dfc5de63",
    ),
    "json-license": (
        JSON + "LICENSE.MIT",
        "46a65cffd1ea955132d95a8dd921640714a8d6b537d2e4e482d31145ae95b603",
    ),
    "fmt.zip": (
        "https://codeload.github.com/fmtlib/fmt/zip/refs/tags/11.2.0",
        "ebb31f63e14048ffba9200bbe27b339ec50226cbe8e96ca8b62ee16a0a4fb1af",
    ),
    "lua.tar.gz": (
        "https://www.lua.org/ftp/lua-5.4.7.tar.gz",
        "9fbf5e28ef86c69858f6d3d34eccc32e911c1a28b4120ff3e84aaa70cfbf1e30",
    ),
}


def download(cache, name):
    return fetch(cache, name, *INPUTS[name])


def fetch(cache, name, url, expected, local=None):
    algorithm = "sha512" if len(expected) == 128 else "sha256"

    def matches(file):
        return file.is_file() and fingerprint(file, algorithm) == expected

    path = cache / name
    if not matches(path):
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            candidate = Path(tmp) / name
            if local and matches(local):
                shutil.copyfile(local, candidate)
            else:
                print("Downloading", name)
                with urllib.request.urlopen(url, timeout=90) as stream, candidate.open("wb") as out:
                    shutil.copyfileobj(stream, out)
            if not matches(candidate):
                raise ValueError(f"Wrong download digest for {name}")
            candidate.replace(path)
    return path


def dotnet(cache, work):
    if shutil.which("dotnet"):
        sdks = subprocess.check_output(["dotnet", "--list-sdks"], text=True)
        frameworks = subprocess.check_output(["dotnet", "--list-runtimes"], text=True)
        if any(int(v.split(".")[0]) >= 8 for v in sdks.splitlines() if v[:1].isdigit()) and (
            "Microsoft.WindowsDesktop.App 10." in frameworks
        ):
            return
    sdk = fetch(
        cache,
        "dotnet-sdk-10.0.405-win-x64.zip",
        "https://builds.dotnet.microsoft.com/dotnet/Sdk/10.0.405/dotnet-sdk-10.0.405-win-x64.zip",
        "0f6f74b00a3a610520f722ae54ef00fdd5039df797eae23f42ed705a0d7d1567"
        "59ca4aedbf888f5039d60d75e9a547e330e03e3f73a567a06c519fb09237c282",
    )
    folder = work / "dotnet"
    with zipfile.ZipFile(sdk) as z:
        z.extractall(folder)
    os.environ.update(
        DOTNET_ROOT=str(folder),
        DOTNET_ROOT_X64=str(folder),
        PATH=str(folder) + os.pathsep + os.environ["PATH"],
    )


def repak_tool(cache, roots=()):
    from human_factor.environment import tool

    cache.mkdir(parents=True, exist_ok=True)
    digest = "fcd538e5994b9bb833622d425ae346f4e0692f02d4b0025114a559f9b6286022"
    repak = cache / "repak.exe"
    if not repak.is_file() or fingerprint(repak) != digest:
        previous = tool(None, repak.name, roots)
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            candidate = Path(tmp) / repak.name
            if previous and fingerprint(previous) == digest:
                shutil.copyfile(previous, candidate)
            else:
                archive = fetch(
                    cache,
                    "repak-0.2.3.zip",
                    "https://github.com/trumank/repak/releases/download/v0.2.3/repak_cli-x86_64-pc-windows-msvc.zip",
                    "6720d602144d75df477a99d5bedb6ea780997546afc335901d4937cafeaa73fa",
                )
                with zipfile.ZipFile(archive) as z:
                    z.extract(repak.name, tmp)
            if fingerprint(candidate) != digest:
                raise ValueError("Invalid repak executable")
            candidate.replace(repak)
    return repak.resolve()


def asset_tools(cache, roots, repak, editor):
    from human_factor.environment import tool

    if not repak:
        repak = repak_tool(cache, roots)
        oodle = "oo2core_9_win64.dll"
        fetch(
            cache,
            oodle,
            "https://raw.githubusercontent.com/WorkingRobot/OodleUE/main/Engine/Source/Programs/"
            "Shared/EpicGames.Oodle/Sdk/2.9.10/win/redist/" + oodle,
            "6f5d41a7892ea6b2db420f2458dad2f84a63901c9a93ce9497337b16c195f457",
            tool(None, oodle, roots),
        )
    if not editor:
        editor = fetch(
            cache,
            "UAssetGUI.exe",
            "https://github.com/atenfyr/UAssetGUI/releases/download/experimental-latest/UAssetGUI.exe",
            "7464bb3b460517cc235bd0b5d401220a9cae2a9cec590285062a317bdef33bf1",
            tool(None, "UAssetGUI.exe", roots),
        )
    return repak.resolve(), editor.resolve()


def write_changed(target, data):
    # Header timestamp changes trigger MSVC rebuilds
    if isinstance(data, str):
        data = data.replace("\n", os.linesep).encode()
    if target.is_file():
        if target.stat().st_size == len(data) and target.read_bytes() == data:
            return
        with tempfile.TemporaryDirectory(dir=target.parent) as folder:
            replacement = Path(folder) / "replacement"
            replacement.write_bytes(data)
            replacement.replace(target)
    else:
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("xb") as output:
            output.write(data)


def extract_inputs(path, root):
    with zipfile.ZipFile(path) as archive:
        for item in archive.namelist():
            if item.endswith("/"):
                continue
            target = root / item
            short = item.partition("/")[2]
            if path.name == "sdk.zip":
                if not (
                    short == "cmake/modules/IDEVisibility.cmake"
                    or short == "deps/first/LuaRaw/CMakeLists.txt"
                    or short.startswith(("UE4SS/include/", "deps/first/"))
                    and short.endswith((".h", ".hpp", ".c"))
                ):
                    continue
                target = root / "sdk" / short
            elif path.name == "fmt.zip":
                if short != "LICENSE" and not short.startswith("include/"):
                    continue
            elif path.name == RUNTIME and item not in {
                "dwmapi.dll",
                "ue4ss/UE4SS.dll",
                "ue4ss/LICENSE",
                "ue4ss/Mods/shared/UEHelpers/UEHelpers.lua",
            }:
                continue
            if not target.resolve().is_relative_to(root):
                raise ValueError(f"Invalid dependency path {item}")
            write_changed(target, archive.read(item))


def acquire(cache, root):
    cache.mkdir(exist_ok=True, parents=True)
    root.mkdir(exist_ok=True, parents=True)
    root = root.resolve()
    for name in INPUTS:
        if name == "lua.tar.gz" and sys.platform == "win32":
            continue
        path = download(cache, name)
        if name == "lua.tar.gz":
            with tarfile.open(path) as archive:
                archive.extractall(root, filter="data")
        elif name.endswith(".zip"):
            extract_inputs(path, root)
        else:
            write_changed(root / name, path.read_bytes())
    dll = (root / "ue4ss/UE4SS.dll").read_bytes()
    verify(dll)
    verify((root / "dwmapi.dll").read_bytes())
    symbols = sorted(
        name
        for name in Image(dll).exports()
        if "CppUserModBase@RC" in name or "@Lua@LuaMadeSimple@RC" in name
    )
    write_changed(root / "ue4ss.def", "LIBRARY UE4SS.dll\nEXPORTS\n" + "\n".join(symbols) + "\n")
    # The GUI header requires private Unreal headers
    tab = (root / "sdk/UE4SS/include/GUI/GUITab.hpp").read_text(encoding="utf-8")
    write_changed(root / "GUI/GUITab.hpp", tab.replace("#include <GUI/GUI.hpp>", ""))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description="Prepare standalone Semblance or UE4SS build inputs"
    )
    parser.add_argument("destination", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--cache", action="store_true", help="Reuse verified Semblance sources by digest"
    )
    mode.add_argument("--runtime-cache", type=Path, help="Prepare UE4SS using this download cache")
    args = parser.parse_args()
    if args.runtime_cache:
        acquire(args.runtime_cache, args.destination)
    else:
        try:
            target = fetch_semblance(args.destination, cache=args.cache)
        except (OSError, ValueError, KeyError, tarfile.TarError) as error:
            sys.exit(
                f"Semblance preparation failed. {error}. Check GitHub access or supply -SemblanceRoot."
            )
        # PowerShell can misread Unicode paths on stdout
        print(target.name if args.cache else target)
