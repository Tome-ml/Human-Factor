import os
import subprocess
import sys
import sysconfig
from importlib.metadata import distribution
from importlib.resources import files
from pathlib import Path
from tempfile import TemporaryDirectory

from human_factor.environment import inference_fingerprints
from human_factor.resources import ROOT, RUNTIME, builder_sources, runtime_sources


def build(output):
    try:
        installer = distribution("pyinstaller")
    except ModuleNotFoundError:
        installer = None
    if sys.version_info[:2] != (3, 12) or not installer or installer.version != "6.16.0":
        raise SystemExit("Use Python 3.12 and PyInstaller 6.16.0 in a clean build environment")
    if (output / "HumanFactor").exists():
        raise SystemExit("Choose an unused destination")
    license_file = next(
        (
            base / "LICENSE.txt"
            for base in (Path(sys.base_prefix), Path(sysconfig.get_path("stdlib")))
            if (base / "LICENSE.txt").is_file()
        ),
        None,
    )
    if not license_file:
        raise SystemExit("Python license file missing from the build environment")
    data = ["--add-data", f"{license_file}{os.pathsep}licenses/python"]
    resources = {
        (f"human_factor/mod/{k}" if k in RUNTIME else k): v for k, v in runtime_sources().items()
    }
    resources.update({"human_factor/" + name: path for name, path in builder_sources().items()})
    resources["human_factor/analysis/probe.lua"] = ROOT / "analysis/probe.lua"
    model = Path(files("semblance")).resolve()
    model_dist = distribution("tome-ml-semblance")
    human_factor = distribution("tome-ml-human-factor")
    if (
        f"tome-ml-semblance=={model_dist.version}" not in (human_factor.requires or ())
        or model_dist.locate_file("semblance").resolve() != model
    ):
        raise SystemExit("Freeze with the exact tome-ml-semblance wheel required by Human Factor")
    resources.update(
        {name: model / name.removeprefix("semblance/") for name in inference_fingerprints()}
    )
    for dist, name in (
        (human_factor, "LICENSE"),
        (model_dist, "LICENSE"),
        (installer, "COPYING.txt"),
    ):
        package = dist.name
        source = next(
            (f for f in dist.files or () if f.as_posix().endswith(".dist-info/licenses/" + name)),
            None,
        )
        if source is None:
            raise SystemExit(f"Missing {name} in {package}. Reinstall from a current wheel.")
        resources[f"licenses/{package}/{name}"] = dist.locate_file(source)
    for name, path in sorted(resources.items()):
        data.extend(["--add-data", f"{path.resolve(strict=True)}{os.pathsep}{Path(name).parent}"])
    with TemporaryDirectory() as tmp:
        subprocess.run(
            [
                sys.executable,
                "-m",
                "PyInstaller",
                "--clean",
                "--onedir",
                "--noupx",
                "--name",
                "HumanFactor",
                "--specpath",
                tmp,
                "--workpath",
                tmp,
                "--distpath",
                output,
                "--collect-submodules",
                "semblance",
                *data,
                ROOT / "__main__.py",
            ],
            env=dict(os.environ, PYTHONHASHSEED="0", SOURCE_DATE_EPOCH="1704067200"),
            check=True,
        )
    launcher = output / "HumanFactor" / ("HumanFactor.exe" if os.name == "nt" else "HumanFactor")
    internal = launcher.parent / "_internal"
    for name, path in resources.items():
        if (internal / name).read_bytes() != path.read_bytes():
            raise ValueError(f"Frozen resource mismatch: {name}")
    for flags in ([], ["listen"], ["build"]):
        subprocess.run(
            [launcher, *flags, "--help"], cwd=launcher.parent, check=True, stdout=subprocess.DEVNULL
        )
    print("Launcher and runtime ready", launcher)
