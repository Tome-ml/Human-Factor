"""Package the production runtime and mod assets."""

import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from human_factor.assets import builder
from human_factor.assets.blueprints import ARCHIVE
from human_factor.assets.verification import fingerprint
from human_factor.build import acquire, bundle
from human_factor.build.acquire import INPUTS, RUNTIME, download, write_changed
from human_factor.build.notices import notices, runtime_notices
from human_factor.build.pe import validate_mod, verify
from human_factor.resources import PACKAGE

ROOT = acquire.ROOT
BIN = "ReadyOrNot/Binaries/Win64/"
UE = BIN + "ue4ss/"
MOD = UE + "Mods/HumanFactor/"
PAK = "ReadyOrNot/Content/Paks/" + PACKAGE
LICENSES = ("LICENSE", "Semblance-LICENSE", "Runtime-NOTICE")
MOD_FILES = ("dlls/main.dll", "Scripts/main.lua", "enabled.txt", *LICENSES)
FILES = {
    BIN + "dwmapi.dll",
    UE + "UE4SS.dll",
    UE + "UE4SS-settings.ini",
    UE + "LICENSE",
    MOD + "NOTICE",
    *(MOD + name for name in MOD_FILES),
    PAK,
}


def loader_files(loader):
    with loader.open("rb") as stream, zipfile.ZipFile(stream) as source:
        stream.seek(0)
        if hashlib.file_digest(stream, "sha256").hexdigest() != INPUTS[RUNTIME][1]:
            raise ValueError("Loader changed before assembly")
        dll = source.read("ue4ss/UE4SS.dll")
        proxy = source.read("dwmapi.dll")
        license_text = source.read("ue4ss/LICENSE")
        settings = source.read("ue4ss/UE4SS-settings.ini").replace(
            b"EnableDumping = 1", b"EnableDumping = 0"
        )
    lines = settings.splitlines()
    for name in (
        "ConsoleEnabled",
        "GuiConsoleEnabled",
        "GuiConsoleVisible",
        "EnableHotReloadSystem",
        "EnableAutoReloadingLuaMods",
        "EnableDumping",
    ):
        if (name + " = 0").encode() not in lines:
            raise ValueError(f"Unexpected loader setting {name}")
    verify(dll)
    verify(proxy)
    return {
        BIN + "dwmapi.dll": proxy,
        UE + "UE4SS.dll": dll,
        UE + "LICENSE": license_text,
        UE + "UE4SS-settings.ini": settings,
    }


def validate_licenses(licenses, cache):
    if (
        licenses["LICENSE"].splitlines() != (ROOT / "LICENSE").read_bytes().splitlines()
        or hashlib.sha256(licenses["Semblance-LICENSE"].replace(b"\r\n", b"\n")).hexdigest()
        != "c24329a2d355103d1c4b73aaba64a6de18cbf82a55c0357fc887373c7e480844"
        or licenses["Runtime-NOTICE"] != runtime_notices(cache)
    ):
        raise ValueError("Invalid runtime license or attribution")


def distribution_notices(cache, review):
    legal = notices(cache)
    if review:
        return legal + b"\n\n" + review["notices"].encode()
    return b"Private local build. Redistribution has not been approved.\n\n" + legal


def assemble(build, loader, pak, legal, *, fixture=False, development=False):
    files = loader_files(loader)
    synthetic = fixture and sys.platform != "win32"
    runtime = {}
    for name in MOD_FILES:
        if synthetic and name == "dlls/main.dll":
            runtime[name] = b"synthetic test DLL"
        else:
            runtime[name] = (build / "mod" / name).read_bytes()
    validate_licenses(runtime, loader.parent)
    bundle.check(runtime["Scripts/main.lua"], development)
    if not synthetic:
        validate_mod(runtime["dlls/main.dll"], files[UE + "UE4SS.dll"], development)
    files.update({MOD + name: data for name, data in runtime.items()})
    return files | {MOD + "NOTICE": legal, PAK: pak}


def file_hashes(files):
    return {name: hashlib.sha256(blob).hexdigest() for name, blob in files.items()}


def verify_archive(target, hashes):
    with zipfile.ZipFile(target) as result:
        if set(hashes) != FILES or result.namelist() != sorted(FILES):
            raise ValueError("Unexpected archive layout")
        for name, digest in hashes.items():
            # ZIP checks each member's CRC at EOF
            try:
                with result.open(name) as stream:
                    if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                        raise ValueError(f"Extraction mismatch {name}")
            except zipfile.BadZipFile as error:
                raise ValueError(f"Invalid archive member {name}: {error}") from error
    return fingerprint(target)


def _write_archive(target, files, hashes):
    with zipfile.ZipFile(target, "w") as output:
        for name, blob in sorted(files.items()):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 0
            info.external_attr = 0x20
            output.writestr(info, blob, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    return verify_archive(target, hashes)


def verify_checksum(target, digest):
    sidecar = target.with_suffix(".zip.sha256")
    if sidecar.read_text(encoding="ascii").strip() != f"{digest}  {target.name}":
        raise ValueError("Invalid distribution checksum")


def archive(target, files, hashes=None, *, review_path=None):
    version = acquire.project()["project"]["version"]
    if target.name.casefold() in (
        "humanfactor.zip",
        f"human-factor-{version}-windows-x64.zip",
        distribution_name(False, True).casefold() + ".zip",
    ):
        if not review_path:
            raise ValueError("The public archive requires a redistribution review")
        review = approval(review_path)
        if not files[MOD + "NOTICE"].endswith(b"\n\n" + review["notices"].encode()):
            raise ValueError("Distribution notices differ from the current review")
    return _save_archive(target, files, hashes)


def _save_archive(target, files, hashes=None):
    if set(files) != FILES or any(
        (not blob) != (key == MOD + "enabled.txt") for key, blob in files.items()
    ):
        raise ValueError("Incomplete release or unexpected file")
    if hashes is None:
        hashes = file_hashes(files)
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as stage:
        candidate = Path(stage) / target.name
        digest = _write_archive(candidate, files, hashes)
        if _write_archive(candidate, files, hashes) != digest:
            raise ValueError("Release archive changed between runs")
        candidate.replace(target)
    target.with_suffix(".zip.sha256").write_text(f"{digest}  {target.name}\n", encoding="ascii")
    verify_checksum(target, digest)
    return digest


def build_settings(build):
    settings = (build / "CMakeCache.txt").read_text(encoding="utf-8").splitlines()
    cache = next(line.split("=", 1)[1] for line in settings if line.startswith("HF_CACHE:PATH="))
    return Path(cache), settings


def check(build):
    cache, settings = build_settings(build)
    files = assemble(
        build,
        download(cache, RUNTIME),
        b"synthetic test pak",
        b"test notice",
        fixture=True,
        development="HF_DEVELOPMENT:BOOL=ON" in settings,
    )
    with tempfile.TemporaryDirectory(prefix="HF fixture ") as tmp:
        dest = Path(tmp) / "fixture.zip"
        archive(dest, files)
        invalid = {MOD + name: b"" for name in (*LICENSES, "NOTICE")}
        invalid.update(
            {
                BIN + name: b"unexpected"
                for name in ("ue4ss/Mods/mods.txt", "launcher.exe", "human-factor.jsonl")
            }
        )
        for name, data in invalid.items():
            try:
                archive(dest, files | {name: data})
            except ValueError:
                continue
            raise ValueError(f"Invalid archive entry accepted: {name}")
    print("Verified deterministic test layout with synthetic inputs")


def run(*args):
    result = subprocess.run(
        args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace"
    )
    if result.returncode:
        print(result.stdout)
        result.check_returncode()
    if args[0] == "ctest":
        print(next(line for line in result.stdout.splitlines() if "tests passed" in line))


def compile_project(source, build, *flags, testing=True):
    print("Building", source.name)
    generator = ["-A", "x64"] if sys.platform == "win32" else ["-G", "Ninja"]
    options = [
        "-S",
        str(source),
        "-B",
        str(build),
        *generator,
        "-DCMAKE_BUILD_TYPE=Release",
        *flags,
    ]
    if testing:
        options.extend(["-DBUILD_TESTING=ON", f"-DPython3_EXECUTABLE={sys.executable}"])
    else:
        options.append("-DBUILD_TESTING=OFF")
    stamp = build / "configure.json"
    if (
        not (build / "CMakeCache.txt").exists()
        or not stamp.is_file()
        or json.loads(stamp.read_bytes()) != options
    ):
        run("cmake", *options)
        stamp.write_text(json.dumps(options), encoding="utf-8")
    run("cmake", "--build", build, "--config", "Release", "--parallel", "3")
    if testing:
        run(
            "ctest", "--test-dir", build, "-C", "Release", "--output-on-failure", "--no-tests=error"
        )


def sdk_work(source, work):
    # CMake caches absolute source paths
    key = hashlib.sha256(str(source.root).encode() + bytes.fromhex(source.sha256)).hexdigest()
    return work / "dependencies" / key[:16]


def compile_sdk(source, work):
    sdk, model = work / "sdk", work / "semblance"
    compile_project(source.root, model, testing=False)
    run("cmake", "--install", model, "--config", "Release", "--prefix", sdk)
    config = sdk / "lib/cmake/Semblance"
    header = Path("include/semblance/semblance.hpp")
    if (config / "LICENSE").read_bytes() != (source.root / "LICENSE").read_bytes() or (
        sdk / header
    ).read_bytes() != (source.root / "native" / header).read_bytes():
        raise ValueError("Semblance SDK license or header differs from source")
    if acquire.inspect_semblance(source.root) != source:
        raise ValueError("Semblance changed during SDK build")
    write_changed(config / "HumanFactor.sha256", source.sha256)
    return sdk


def compile_runtime(sdk, work, cache, development=False):
    build = work / ("development" if development else "production")
    compile_project(
        ROOT,
        build,
        f"-DCMAKE_PREFIX_PATH={sdk}",
        f"-DHF_CACHE={cache}",
        f"-DHF_WORK={work}",
        f"-DSemblance_DIR={sdk / 'lib/cmake/Semblance'}",
        "-DHF_DEVELOPMENT=" + ("ON" if development else "OFF"),
    )
    return build


def distribution_name(development, public):
    version = acquire.project()["project"]["version"]
    if public and not development:
        return f"HumanFactor-{version}"
    suffix = "development" if development else "private"
    return f"Human-Factor-{version}-windows-x64-{suffix}"


def approval(path):
    review = json.loads(path.read_text(encoding="utf-8-sig"))
    if (
        not isinstance(review, dict)
        or review.get("redistributionApproved") is not True
        or review.get("ue4ssSha256") != INPUTS[RUNTIME][1]
        or review.get("gameArchiveSha256") != ARCHIVE
        or review.get("build") != 155543
        or not isinstance(review.get("notices"), str)
        or not review["notices"].strip()
    ):
        raise ValueError(
            "Release review must cover this build, archive, loader and outstanding component notices"
        )
    return review


def release(build, out):
    cache, settings = build_settings(build)
    if "HF_DEVELOPMENT:BOOL=OFF" not in settings:
        raise ValueError("Player releases require a production runtime")
    if f"HF_SEMBLANCE_SHA256:INTERNAL={acquire.pin()['sha256']}" not in settings:
        raise ValueError("Player releases require the pinned Semblance source")
    pak = builder.pack_mod(acquire.repak_tool(cache), ROOT / "pak")
    files = assemble(build, download(cache, RUNTIME), pak, notices(cache))
    target = out / (distribution_name(False, True) + ".zip")
    print(target, _save_archive(target, files))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", type=Path, metavar="CMAKE_BUILD")
    mode.add_argument("--build", type=Path, metavar="CMAKE_BUILD")
    parser.add_argument("--out", type=Path, default=ROOT / "dist")
    args = parser.parse_args()
    if args.check:
        check(args.check)
    else:
        release(args.build, args.out)
