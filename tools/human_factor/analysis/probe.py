import json
import shutil
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory, mkdtemp

from human_factor.data.overrides import MAPPED

from human_factor.assets.blueprints import (
    BLUEPRINTS,
    OVERRIDES,
    DefaultsRequired,
    patch_blueprints,
)
from human_factor.assets.verification import PENDING, fingerprint, save_receipt
from human_factor.build import release
from human_factor.deployment import distribution
from human_factor.deployment.install import check_overrides, conflicts, managed


def mappings(game, loader, output):
    distribution.closed()
    files = release.loader_files(loader)
    distribution.dependencies(game, files)
    win = game / distribution.WIN
    print("Generating native USMAP in an isolated, unattended game process")
    with TemporaryDirectory(prefix="HF-", dir=win.parent) as folder:
        stage = Path(folder)
        exe = "ReadyOrNotSteam-Win64-Shipping.exe"
        for name in (
            exe,
            "steam_appid.txt",
            "tbb.dll",
            "tbb12.dll",
            "tbbmalloc.dll",
            "OpenImageDenoise.dll",
            "D3D12/D3D12Core.dll",
            "RedpointEOS/EOSSDK-Win64-Shipping.dll",
            "RedpointEOS/x64/xaudio2_9redist.dll",
        ):
            (stage / name).parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(managed(game, win / name), stage / name)
        for name, data in files.items():
            dest = stage / name.removeprefix(release.BIN)
            dest.parent.mkdir(exist_ok=True, parents=True)
            dest.write_bytes(data)
        ue = stage / "ue4ss"
        mod = ue / "Mods/BlueprintProbe"
        (mod / "Scripts").mkdir(parents=True)
        (mod / "enabled.txt").touch()
        (mod / "Scripts/main.lua").write_text(
            """
ExecuteInGameThreadWithDelay(3000, function()
    DumpUSMAP(false)
    local system = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local player = FindFirstOf("PlayerController")
    if system:IsValid() and player and player:IsValid() then system:QuitGame(player, player, 0, false) end
end)
""",
            encoding="ascii",
        )
        distribution.closed()
        subprocess.run(
            [
                stage / exe,
                "-unattended",
                "-NoSplash",
                "-nosound",
                "-nullrhi",
                "-UserDir=" + str(stage / "profile"),
                "-benchmark",
                "-benchtime=60",
            ],
            cwd=stage,
            timeout=180,
            check=True,
        )
        maps = list(ue.glob("ReadyOrNot-5.3.*-30afe5ff.usmap"))
        generated = False
        if len(maps) == 1:
            marker = b"Mappings Generation Completed Successfully!"
            with (ue / "UE4SS.log").open("rb") as log:
                generated = any(marker in line for line in log)
        if not generated:
            raise ValueError("UE4SS did not generate a Ready or Not UE 5.3 USMAP")
        shutil.copyfile(maps[0], output)


def vanilla(work, vanilla, repak, editor, maps, jmap, inputs):
    names = [
        (BLUEPRINTS / asset).as_posix() + ext for asset in MAPPED for ext in (".uasset", ".uexp")
    ]
    mods = vanilla.parents[2] / "Binaries/Win64/ue4ss/Mods"
    if conflicts(vanilla.parent) or any(
        (mods / name).exists() for name in ("HumanFactor", "human-factor")
    ):
        raise ValueError("Restore a vanilla installation before capturing defaults")
    check_overrides(repak, vanilla.parent, [], names, strict=True)
    audit = dict(
        inputs,
        target=155543,
        source={"sha256": fingerprint(vanilla)},
        configs=[],
        assets=[],
        status="Inspection only",
    )
    with TemporaryDirectory() as folder:
        root = Path(folder)
        args = [arg for name in names for arg in ("-i", name)]
        subprocess.run([repak, "unpack", vanilla, "-o", root / "source", *args, "-q"], check=True)
        try:
            patch_blueprints(
                root / "source",
                root / "stage",
                editor.resolve(),
                maps.resolve(),
                1,
                (),
                audit,
                repak,
                vanilla,
                jmap,
                None,
            )
        except DefaultsRequired:
            for group in audit["assets"]:
                for prop in group["properties"]:
                    if prop.get("reason") == "unknown_effective_default":
                        print("Capture required", prop["path"])
                    if prop["status"] == PENDING and "serialized" not in prop:
                        prop["status"] = "Planned only"
        save_receipt(work / "probe.json", audit)
    return audit


def stage(work, audit, applied):
    phase = "applied" if applied else "vanilla"
    prefix = f"[HF-{phase}] {audit['probe']}"
    script = Path(__file__).with_suffix(".lua").read_text(encoding="utf-8")
    code = ["local function probe(...)", script, "end", f"probe({json.dumps(prefix)}, {{"]
    seen = set()
    for group in audit["assets"]:
        for name, identity in group.get("classes", {}).items():
            props = [
                p
                for p in group["properties"]
                if p["export"] == name and p.get("property") in OVERRIDES
            ]
            if not props:
                continue
            package = identity["target"].partition(".")[0]
            generated = package.rsplit("/", 1)[1] + "_C"
            cdo = package + ".Default__" + generated
            code.extend(
                [
                    "  {",
                    f"    generated = {json.dumps(package + '.' + generated)}, cdo = {json.dumps(cdo)},",
                    f"    path = {json.dumps(identity['target'])}, class = {json.dumps(identity['chain'][0])},",
                ]
            )
            if identity["target"] != cdo:
                code.append(f"    component = {json.dumps(name)},")
            code.append("    fields = {")
            for p in props:
                seen.add(p["property"])
                expected = p["readback"] if applied else p["original"]
                value = "nil" if expected is None else json.dumps(expected, allow_nan=False)
                code.append(
                    f'      {{name = "{p["property"]}", owner = {json.dumps(p["declaringClass"])}, '
                    f"kind = {json.dumps(p['propertyType'])}, expected = {value}}},"
                )
            code.append("    }},")
    if seen != OVERRIDES:
        raise ValueError("Incomplete probe definition")
    code.append("})")
    directory = Path(mkdtemp(prefix=phase + "-", dir=work)) / "BlueprintProbe"
    (directory / "Scripts").mkdir(parents=True)
    (directory / "enabled.txt").touch()
    (directory / "Scripts/main.lua").write_text("\n".join(code), encoding="utf-8")
    print(
        "Place this folder under Binaries/Win64/ue4ss/Mods for one development session:", directory
    )
    print(
        "Load the relevant NPCs within five minutes. Save UE4SS.log and remove BlueprintProbe before rebuilding."
    )
