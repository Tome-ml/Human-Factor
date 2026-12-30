import sys
from importlib.resources import files
from pathlib import Path

FROZEN = getattr(sys, "frozen", False)
ROOT = Path(files("human_factor"))
MOD = ROOT / "mod"
if not MOD.is_dir():
    MOD = ROOT.parents[1] / "mod"
MOD = MOD.resolve()
DATA = MOD.parent / "data"
INVENTORY = DATA / "action_presets.csv"
PACKAGE = "pakchunk99-HumanFactor-Psychology_P.pak"
ENTRY = MOD / "Scripts/main.lua"
RUNTIME = (
    "enabled.txt",
    *(p.relative_to(MOD).as_posix() for p in sorted(ENTRY.parent.rglob("*.lua"))),
)


def builder_sources():
    assets = ROOT / "assets"
    paths = [
        ROOT / "resources.py",
        *assets.glob("*.py"),
        assets / "Schema.cs",
        assets / "Schema.csproj",
    ]
    return {
        "data/missions.py": DATA / "missions.py",
        "data/overrides.py": DATA / "overrides.py",
        "data/action_presets.csv": INVENTORY,
        **{p.relative_to(ROOT).as_posix(): p for p in paths},
    }


def runtime_sources():
    sources = {name: MOD / name for name in RUNTIME}
    for folder in ("", "reference", "deployment", "analysis", "analysis/validation"):
        for path in (ROOT / folder).glob("*.py"):
            sources["human_factor/" + path.relative_to(ROOT).as_posix()] = path
    for name in ("missions.py", "psychology.py", "gameplay.json", "research.json"):
        sources["human_factor/data/" + name] = DATA / name
    return sources
