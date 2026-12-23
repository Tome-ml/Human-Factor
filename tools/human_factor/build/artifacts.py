import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from datetime import UTC, datetime
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.assets.verification import fingerprint
from human_factor.build import acquire, bundle
from human_factor.build.acquire import REVISION, download
from human_factor.build.acquire import RUNTIME as LOADER
from human_factor.build.pe import validate_mod
from human_factor.build.release import LICENSES, MOD_FILES, file_hashes, validate_licenses

REPO = "Tome-ml/Human-Factor"
WORKFLOW = ".github/workflows/ci.yml"
MANIFEST = "manifest.json"


class Unavailable(Exception):
    pass


def require_repository():
    if os.environ.get("HF_REPOSITORY", "").casefold() != REPO.casefold():
        raise Unavailable(f"Set HF_REPOSITORY={REPO} to use official runtime artifacts")


def identity(sha, configuration, source=None):
    local = sha is None and source is not None
    if configuration not in ("production", "development") or not (
        local or re.fullmatch("[a-f0-9]{40}", sha or "")
    ):
        raise ValueError("Expected a full Git commit and Human Factor runtime configuration")
    info = dict(
        commit=sha,
        configuration=configuration,
        buildType="Release",
        platform="windows",
        architecture="x64",
    )
    project = acquire.project()["project"]
    model = source.identity if source else dict(acquire.pin())
    return dict(
        info,
        project="Human Factor",
        repository=REPO,
        distribution=project["name"],
        version=project["version"],
        license=project["license"],
        gameBuild=155543,
        ue4ssRevision=REVISION,
        semblanceLicense="Apache-2.0",
        semblance=model,
    )


def manifest(build, folder, sha, configuration, source=None):
    info = identity(sha, configuration, source)
    dev = configuration == "development"
    cache = (build / "CMakeCache.txt").read_text(encoding="utf-8")
    lines = cache.splitlines()
    expected = {
        f"CMAKE_PROJECT_VERSION:STATIC={info['version']}",
        f"HF_SEMBLANCE_SHA256:INTERNAL={info['semblance']['sha256']}",
        "HF_DEVELOPMENT:BOOL=" + ("ON" if dev else "OFF"),
        "CMAKE_GENERATOR_PLATFORM:INTERNAL=x64",
        "BUILD_TESTING:BOOL=ON",
    }
    if not expected.issubset(lines):
        raise ValueError(
            "Expected matching Windows x64 CMake build, configuration and Semblance SDK"
        )
    (compiler,) = (build / "CMakeFiles").glob("*/CMakeCXXCompiler.cmake")
    settings = compiler.read_text(encoding="utf-8")
    version = re.search(r'set\(CMAKE_CXX_COMPILER_VERSION "([\d.]+)"', settings)
    generator = re.search(r"CMAKE_GENERATOR:INTERNAL=(.+)", cache)
    if not version or not generator or 'set(CMAKE_CXX_COMPILER_ID "MSVC")' not in settings:
        raise ValueError("Missing MSVC toolchain metadata")
    cache_path = next(line.partition("=")[2] for line in lines if line.startswith("HF_CACHE:PATH="))
    validate_licenses({name: (folder / name).read_bytes() for name in LICENSES}, Path(cache_path))
    bundle.check((folder / "Scripts/main.lua").read_bytes(), dev)
    validate_mod(
        (folder / "dlls/main.dll").read_bytes(),
        (build.parent / "dependencies/ue4ss/UE4SS.dll").read_bytes(),
        dev,
    )
    for name in MOD_FILES:
        path = folder / name
        if path.is_symlink() or (path.stat().st_size == 0) != (name == "enabled.txt"):
            raise ValueError(f"Unexpected file {name}")
    return dict(
        info,
        compiler="MSVC " + version[1],
        cmake=compiler.parent.name,
        generator=generator[1],
        sha256={name: fingerprint(folder / name) for name in MOD_FILES},
    )


def stage(output, sha, production, development):
    for config, build in (("production", production), ("development", development)):
        folder = build / "mod"
        data = manifest(build, folder, sha, config)
        data["repository"] = os.environ["GITHUB_REPOSITORY"]
        target = output / config
        target.mkdir(parents=True)
        for name, digest in data["sha256"].items():
            dest = target / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(folder / name, dest)
            if fingerprint(dest) != digest:
                raise ValueError(f"File changed while staging {name}")
        (target / MANIFEST).write_text(json.dumps(data, indent=2), encoding="utf-8")


def api(path, output=subprocess.PIPE):
    try:
        result = subprocess.run(
            ["gh", "api", "--hostname", "github.com", f"repos/{REPO}/actions/{path}"],
            stdout=output,
            stderr=subprocess.PIPE,
            timeout=120,
            env={**os.environ, "GH_PROMPT_DISABLED": "1"},
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Unavailable("GitHub CLI unavailable. Check gh and network access.") from exc
    if result.returncode:
        raise Unavailable(
            f"Cannot read Actions for {REPO}. Check gh auth status and Actions read access."
        )
    if result.stdout is not None:
        return json.loads(result.stdout)


def select(sha, configuration):
    require_repository()
    info = identity(sha, configuration)
    runs = api(
        f"workflows/{Path(WORKFLOW).name}/runs?branch=main&status=success&head_sha={sha}&per_page=100"
    )
    name = f"human-factor-{info['version']}-windows-x64-{configuration}"
    for run in runs["workflow_runs"]:
        if not (
            run.get("status") == "completed"
            and run.get("conclusion") == "success"
            and run.get("event") in ("push", "workflow_dispatch")
            and run.get("head_branch") == "main"
            and run.get("head_sha") == sha
            and run.get("path") == WORKFLOW
            and (run.get("repository") or {}).get("id")
            and run["repository"]["id"] == (run.get("head_repository") or {}).get("id")
            and all(
                (run.get(k) or {}).get("full_name", "").casefold() == REPO.casefold()
                for k in ("repository", "head_repository")
            )
        ):
            continue
        matches = [
            a for a in api(f"runs/{int(run['id'])}/artifacts")["artifacts"] if a["name"] == name
        ]
        if not matches:
            continue
        if len(matches) != 1:
            raise ValueError(f"Ambiguous Actions artifact {name}")
        item = matches[0]
        if item["expired"] or datetime.fromisoformat(item["expires_at"]) <= datetime.now(UTC):
            continue
        owner = item.get("workflow_run")
        if (
            not owner
            or owner.get("id") != run["id"]
            or owner.get("head_sha") != sha
            or owner.get("head_branch") != "main"
            or owner.get("repository_id") != run["repository"]["id"]
            or owner.get("head_repository_id") != run["repository"]["id"]
        ):
            raise ValueError("Artifact belongs to another run")
        if (
            not re.fullmatch("sha256:[a-f0-9]{64}", item.get("digest") or "")
            or not 0 < item["size_in_bytes"] <= 128 << 20
        ):
            raise ValueError("Missing Actions artifact size or SHA-256")
        print(f"Verified run https://github.com/{REPO}/actions/runs/{run['id']}")
        return item
    raise Unavailable(f"No unexpired {name} from a successful main run at {sha}. Run CI on main.")


def unpack(path, item, sha, configuration, target, *, cache=None):
    if (
        path.stat().st_size != item["size_in_bytes"]
        or "sha256:" + fingerprint(path) != item["digest"]
    ):
        raise ValueError("GitHub artifact digest or size mismatch")
    with zipfile.ZipFile(path) as z:
        entries = z.infolist()
        names = sorted(i.filename for i in entries if not i.is_dir())
        if (
            names != sorted((*MOD_FILES, MANIFEST))
            or any(i.file_size > 64 << 20 for i in entries)
            or any(i.is_dir() and i.filename not in ("Scripts/", "dlls/") for i in entries)
        ):
            raise ValueError("Unexpected or missing runtime files")
        data = json.loads(z.read(MANIFEST))
        if any(data.get(k) != v for k, v in identity(sha, configuration).items()) or not all(
            data.get(k) for k in ("compiler", "cmake", "generator")
        ):
            raise ValueError("Runtime identity mismatch")
        files = {name: z.read(name) for name in MOD_FILES}
        if (
            files["enabled.txt"]
            or not files["dlls/main.dll"]
            or any(not files[k] for k in LICENSES)
            or data["sha256"] != file_hashes(files)
        ):
            raise ValueError("Runtime content mismatch")
        validate_licenses(files, cache or path.parent)
        bundle.check(files["Scripts/main.lua"], configuration == "development")
        with zipfile.ZipFile(download(cache or path.parent, LOADER)) as loader:
            validate_mod(
                files["dlls/main.dll"],
                loader.read("ue4ss/UE4SS.dll"),
                configuration == "development",
            )
        for name, blob in files.items():
            dest = target / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(blob)
        return data


def download_runtime(sha, configuration, cache, target):
    item = select(sha, configuration)
    path = cache / f"actions-{int(item['id'])}.zip"
    if path.is_file():
        print("Using cached Actions download")
        return unpack(path, item, sha, configuration, target)
    with TemporaryDirectory(dir=cache) as tmp:
        candidate = Path(tmp) / path.name
        with candidate.open("wb") as out:
            api(f"artifacts/{int(item['id'])}/zip", out)
        data = unpack(candidate, item, sha, configuration, target, cache=cache)
        candidate.replace(path)
        return data


if __name__ == "__main__":
    stage(Path(sys.argv[1]), os.environ["GITHUB_SHA"], *map(Path, sys.argv[2:]))
