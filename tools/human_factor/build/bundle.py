import re
import subprocess
import sys
import tempfile
from pathlib import Path

from human_factor.build.acquire import project
from human_factor.resources import ENTRY

SCRIPTS = ENTRY.parent
BINDINGS = SCRIPTS / "bindings"
DEVELOPMENT = b"RegisterKeyBind overlayOn CanvasPanel_Main HFHealth moraleStatus".split() + [
    b"ui/cinematic",
    b"ui/technical",
    b"INTERVENTIONS",
    b"EVENT LOG",
    b"pendingCount",
    b"combatSample",
    b"RECENT EXPERIENCE",
    b"UPDATED ESTIMATE",
    b"STRESS RESPONSE",
    b"RECENT ACTIVITY",
    b"MODEL SCORES",
    b"Rajdhani/rajdhani.rajdhani",
    b"recentA",
    b"learnedAt",
    b"meanPollMs",
    b"roundTripGameMs",
    b"frameReceived",
    b"adminEligible",
    b"trialSeq",
    b"specialty",
]
FORBIDDEN = (
    DEVELOPMENT
    + b"""
    HFDevelopmentFrame considerationWeights combatNative perceptionStatus controllerClass
    sightReport coneReason aimErrorDeg firstShotSpread appliedPercent
    ModifierKey Ctrl+F ui/ ManualShadow manualEnd npc.manual DeveloperPanel OverlayVisible
    refreshOverlay detachPanel LineTraceSingle cinematic SetRenderOpacity
    LetterSpacing hitOwner stressResponse
    stallSeconds spatialCoverage spatialVisit finishWatch moraleLifecycle NotifyOnNewObject
    learningChanged lastActivity paceText npc.proposal npc.applied npc.failed npc.task
    "mode":"shadow" AutoToken human-factor.jsonl semblance-shadow LoopAsync modeChanged
""".split()
    + [b"Snapshot captured"]
)


def module_order(lua):
    script = 'assert(loadfile("main.lua", "t", {ipairs=ipairs, require=print}))()'
    output = subprocess.check_output([lua, "-E", "-e", script], cwd=SCRIPTS, text=True)
    names = output.splitlines()
    modules = {
        p.relative_to(SCRIPTS).with_suffix("").as_posix()
        for p in SCRIPTS.glob("*/*.lua")
        if p.parent != BINDINGS
    }
    if (
        not names
        or set(names) != modules
        or len(names) != len(modules)
        or any(not re.fullmatch(r"(core|swat|npc|ui|menu)/[a-z_]+", name) for name in names)
    ):
        raise ValueError("Missing, duplicate or invalid UE4SS modules")
    return names


def compose(path, dev, bindings):
    selected = {"native", "debug", "development"} if dev else {"native", "production"}
    end = None
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        text = line.strip()
        if end and text == end:
            end = None
            continue
        if text.startswith("--@include"):
            directive, *args = text.split()
            if (
                end
                or path.parent == BINDINGS
                or directive != "--@include"
                or len(args) != 1
                or not args[0].isidentifier()
            ):
                raise ValueError(f"Invalid binding at {path}:{number}")
            binding = BINDINGS / f"{args[0]}.lua"
            if binding not in bindings:
                raise ValueError(f"Missing or duplicate binding at {path}:{number}")
            bindings.remove(binding)
            # Bindings need the enclosing module's locals
            yield from compose(binding, dev, bindings)
        elif text.startswith(("--@", "--[[@")):
            if end or text not in {
                "--@debug",
                "--@reference",
                "--[[@native",
                "--[[@development",
                "--[[@production",
            }:
                raise ValueError(f"Invalid feature block at {path}:{number}")
            end = "--]]" if text.startswith("--[[") else "--@end"
            enabled = text.partition("@")[2] in selected
        elif not end or enabled:
            marker = re.search(r"\s--@(\w+)$", text)
            if marker and marker[1] not in {"debug", "reference"}:
                raise ValueError(f"Unknown inline feature at {path}:{number}")
            if not marker or marker[1] in selected:
                yield line
    if end:
        raise ValueError(f"Unclosed feature block in {path}")


def check(blob, development=False):
    if b"GetActionData" in blob or b"GetActionRunCount" in blob:
        raise ValueError("Unsafe native action getter in Lua bindings")
    frame = b"HFDevelopmentFrame" if development else b"HFFrame"
    required = (
        b"HFSubmit",
        frame,
        b"HFWork",
        b"HFSettings",
        b"W_Options_UE5_C",
        b"StaticConstructObject",
        b"HFCombatLayout",
        b"MainMenuActor_C",
        b"W_MainMenu_V3_C",
        b"W_StandardModal",
        b"Common/W_Popup_Base",
        b"RichTextStyles/TutorialTextStyle.TutorialTextStyle",
        b"Help improve AI behavior",
        b"Accept All",
        b"Save Preferences",
        b"View Research Notice",
        b"consent 1 %d %d %d",
        b"HFShotConeScale",
        b"RegisterCustomProperty",
        b"FindPathToLocationSynchronously",
        b"bRecalculatePathOnBlocked",
        b"MoveToLocation",
        b"NavigationRaycast",
        b"GetCurrentPath",
        b"redTeam",
        b"blueTeam",
        b"SWAT command hooks",
        b"GiveCollectEvidenceCommand",
        b"GiveRestrainCommand",
        b"GiveReportTargetCommand",
        b"adminVerified",
        b"survey ",
        b"idle ",
        b"AddMovementInput",
        b"K2_ProjectPointToNavigation",
        b"SphereTraceSingle",
        b"GiveOpenDoorCommand",
        b"BaseActivity:SetLocation",
    )
    if not blob.startswith(b"\x1bLua\x54") or not all(k in blob for k in required):
        raise ValueError("Missing native Lua bindings")
    if development:
        if not all(k in blob for k in DEVELOPMENT) or b"HFFrame" in blob:
            raise ValueError("Mismatched development bindings")
        return
    for key in FORBIDDEN:
        if key in blob:
            raise ValueError(f"Development feature in production chunk {key!r}")


def compile_chunk(lua, deps, target, dev):
    lua = lua.resolve()
    names = [name for name in module_order(lua) if dev or not name.startswith("ui/")]
    helpers = (deps / "ue4ss/Mods/shared/UEHelpers/UEHelpers.lua").read_text(encoding="utf-8")
    bindings = set(BINDINGS.glob("*.lua"))
    bindings.remove(BINDINGS / "world.lua")
    world = "\n".join(compose(BINDINGS / "world.lua", dev, bindings))
    frame = "HFDevelopmentFrame" if dev else "HFFrame"
    chunks = [
        f'assert(HFSubmit and {frame} and HFWork, "Human Factor native runtime unavailable")',
        """local modules, loaded = {}, {}
local function require(key)
    if loaded[key] then return loaded[key] end
    local init = assert(modules[key], key)
    modules[key] = nil
    loaded[key] = init() or true
    return loaded[key]
end
modules.UEHelpers = function()
    local UEHelpers = (function()""",
        helpers,
        "end)()",
        world,
        "return UEHelpers\nend",
    ]
    for name in names:
        source = "\n".join(compose(SCRIPTS / f"{name}.lua", dev, bindings))
        chunks.append(f'modules["{name}"]=function()\n{source}\nend')
    if bindings:
        raise ValueError(f"Unused native bindings: {sorted(p.name for p in bindings)}")
    chunks.extend(f'require("{name}")' for name in names)
    version = project()["project"]["version"]
    chunks.append(f'print("[Human Factor] Native bindings initialized / {version}\\n")')
    blob = "\n".join(chunks).encode()
    if not dev and any(k in blob for k in (*FORBIDDEN, b"io.open", b"stackNote(")):
        raise ValueError("Development feature in production bindings")
    target.parent.mkdir(exist_ok=True, parents=True)
    # Lua can misread Unicode paths on Windows
    with tempfile.TemporaryDirectory(dir=target.parent) as work:
        source = Path(work) / "input"
        source.write_bytes(blob)
        compile_lua = """
local code = assert(loadfile("input", "t"))
local output = assert(io.open("chunk", "wb"))
assert(output:write(string.dump(code, true)))
assert(output:close())
assert(loadfile("chunk", "b"))
"""
        subprocess.run([lua, "-E", "-e", compile_lua], cwd=work, check=True)
        compiled = Path(work) / "chunk"
        chunk = compiled.read_bytes()
        check(chunk, dev)
        if not target.is_file() or target.read_bytes() != chunk:
            compiled.replace(target)


if __name__ == "__main__":
    compile_chunk(*map(Path, sys.argv[1:4]), sys.argv[4] == "1")
