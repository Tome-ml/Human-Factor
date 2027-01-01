<h1 align="center">
  <img src=".github/assets/hf-logo.png" alt="Human Factor" width="372">
</h1>

<div align="center">

[![Version](https://img.shields.io/badge/version-0.3.0-111111?style=flat-square&labelColor=555555)](https://github.com/Tome-ml/Human-Factor/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/Tome-ml/Human-Factor/ci.yml?branch=main&label=CI&color=111111&style=flat-square&labelColor=555555)](https://github.com/Tome-ml/Human-Factor/actions/workflows/ci.yml)
![game](https://img.shields.io/badge/Ready%20or%20Not-155543-111111?style=flat-square&labelColor=555555)
![Lua](https://img.shields.io/badge/Lua-5.4-111111?style=flat-square&labelColor=555555)
![C++](https://img.shields.io/badge/C%2B%2B-23-111111?style=flat-square&labelColor=555555)
![license](https://img.shields.io/badge/license-MIT-111111?style=flat-square&labelColor=555555)

[Releases](https://github.com/Tome-ml/Human-Factor/releases) · [Install](#install) · [Settings](#settings) · [Troubleshooting](#troubleshooting) · [Research](#research) · [Build from source](CONTRIBUTING.md)

</div>

Human Factor changes how suspects respond to first contact in single-player
*Ready or Not*. A trained suspect may turn and settle their aim sooner than a
startled one. Movement and incoming fire can widen shot spread. Losing sight
of a target interrupts aim stabilization.

Mission conditions set the starting point. Suspects on **Ides of March** tend
to feel more in control than those on **Thank You, Come Again**. Individuals
vary even on the same map. As the mission unfolds, recent events carry more
weight. A civilian who sees someone flee may hesitate to comply. An exposed
suspect under fire may check for cover sooner. The game decides where to move
and whether to surrender.

These changes work with **Adaptive learning** off. With it on,
[Semblance](https://github.com/Tome-ml/Semblance) also uses earlier outcomes
to shape expectations.

By default, Red scouts ahead while Blue stays close to you. Officers spend
less time watching a lost target's last position. Once the area looks clear,
they can report casualties and people in custody automatically. Your orders
take priority.

## Install

Use the Steam version of *Ready or Not* on 64-bit Windows, build **155543**.
The player ZIP includes Semblance 0.11.0 and [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS)
4.0.0 (revision `30afe5ff`). Install the x64 Microsoft Visual C++ Redistributable.
Repair it if Windows reports a missing `MSVCP140.dll` or `VCRUNTIME140.dll`.

1. Close the game. Get `HumanFactor-*.zip` from
   [Releases](https://github.com/Tome-ml/Human-Factor/releases) when available,
   or [build a private copy](CONTRIBUTING.md#build-from-source).
2. In Steam, right-click **Ready or Not** and choose **Manage → Browse local files**.
3. Look in `ReadyOrNot\Binaries\Win64`. If you see `dwmapi.dll` or a `ue4ss` folder,
   back them up and follow [Upgrade](#upgrade) before copying files.
4. Extract the ZIP's `ReadyOrNot` folder beside `ReadyOrNot.exe`. Merge the folders.
   Stop if asked to overwrite files.
5. Launch through Steam. Open **Options → Human Factor** to check the installation.

### Upgrade

**Already on 0.3.0?** The replacement uses the same version and filename.
Compare the ZIP's SHA-256 with the new release digest before installing.
Replace both the PAK and the mod folder, even if the version looks current.

Close the game. Back up and remove the [old PAK and mod folder](#uninstall).
If your UE4SS version and revision match the ZIP, copy only the new PAK and mod
folder. If another mod needs a different loader, check its requirements before
replacing anything.

Keep `%LOCALAPPDATA%\Tome.ml\HumanFactor` for saved settings and learned preferences.
If you previously chose one role for the squad, both teams inherit it.
Autonomous becomes Flexible. Assisted maps to Support and Player-directed
maps to Directed. Existing team choices carry over. If you disabled exploration,
it stays off. Named presets use the new tuning. Your Custom values and other
SWAT settings carry over.

When `gameplay.json` is missing, Human Factor imports `autonomy.txt` if present.
An invalid or unreadable `autonomy.txt` sets both teams to Directed.
If Human Factor can't read an existing `gameplay.json`, it warns you and uses
defaults until you apply changes.

**Research participants** upgrading from Semblance 0.9.1 or an earlier 0.3.0
build with Semblance 0.11.0 keep their choices and pending submissions.
If you declined, you won't be asked again.
Participants in the earlier development study with Semblance 0.6.2 need to opt in again.
The upgrade clears old pending submissions and requests withdrawal from that study.
Once withdrawal is confirmed, you can [join the current study](#research).
Human Factor keeps the old deletion key encrypted so you can still request deletion.

### Uninstall

Close the game and remove the PAK and mod folder.

- `ReadyOrNot\Content\Paks\pakchunk99-HumanFactor-Psychology_P.pak`
- `ReadyOrNot\Binaries\Win64\ue4ss\Mods\HumanFactor`

Keep `dwmapi.dll` and `ue4ss` if another mod uses them. Otherwise remove the copies
you installed for Human Factor and restore your backups.

## Settings

Open **Options → Human Factor** from the main or pause menu. Hover for help.
**Apply** saves changes for the next mission. **Cancel** asks before discarding edits.
**Reset all** resets gameplay settings, including Custom, and leaves your
[research permissions](#research) alone.

Turning off **Enable Human Factor** in **General** stops runtime changes on the
next game poll after **Apply**. Human Factor releases its movement overrides and
restores temporary edits it still owns. An order already accepted by the game
can continue. Turning the mod back on takes effect next mission.

**The PAK stays active.** It changes difficulty and mission values including
morale and weapon accuracy. It also changes how the game weighs and times AI
actions. SWAT keeps its adjusted senses and turn speeds. Suspect explosive
vests retain their modified detonation behavior.
[Uninstall](#uninstall) to restore the original game assets.

If you opt into a controlled experiment, it temporarily uses Recommended
settings and assigns learning without changing your saved preferences.

| Behavioral preset | Effect |
| --- | --- |
| Recommended | Default balance of training and situational pressure |
| Realistic | More cautious suspects and more easily startled civilians |
| Unpredictable | Wider individual differences and stronger civilian reactions to others |
| Aggressive | Suspects react faster and resist longer |
| Custom | Restores your last individual settings |

Editing character settings selects Custom. Presets leave **SWAT** settings alone.
Under **SWAT**, choose a responsibility for each fireteam. On a fresh install,
Red Team starts on Search and Blue Team on Support.

| Responsibility | What idle officers do |
| --- | --- |
| Support | Stay with you and help with nearby tasks |
| Search | Scout ahead and handle mission tasks |
| Flexible | Scout or handle tasks when another team can stay with you. Otherwise, help nearby |
| Directed | Wait for your orders while still responding to threats |

With both teams on Flexible, one stays close while the other can scout. A Search
team can keep scouting as you move, as long as it stays within range.

During **Independent exploration**, two available officers on the same side
of a doorway can ask the game to clear the room if they have a usable approach.
They skip known traps and leave doors reserved by your orders alone.

**Door interactions** starts on **Restricted** unless you already saved a choice.
Officers can open unlocked doors. **Mechanical** also allows kicks and an available ram
on eligible locked doors. **Unrestricted** adds C2 when the team has it and
the game permits it. Your own door commands work under every setting.

This permission stays on your computer. Controlled missions use Restricted
without changing your saved preference.

If you move away while a supporting officer is heading to collect evidence,
the team can fall back in once it has a clear route. The pickup stays open
until the game confirms it. Officers can retry stalled work when the route
changes. They stop issuing repeated requests at an unchanged door.

Orders take priority for the team you command. Gold orders apply to both teams.
When officers are equally available, their disposition and current attention
help decide who scouts or which nearby task to request. These differences
remain with adaptive learning off. The game assigns the officer who acts.

**Initiative** sets how soon idle officers look for work. You can turn automatic
restraints and evidence collection on or off separately. **Independent exploration**
allows Search and Flexible teams to scout ahead. **Navigation recovery** and
**Formation spacing** work with any responsibility. Spacing slows trailing officers
outside combat.

**Suspects** controls reaction speed and willingness to surrender. Under **Civilians**,
flight tendency affects withdrawal and cowering. The game decides when civilians run.

### Compatibility and limits

Avoid combining PAKs that replace the same difficulty files or AI Blueprints.
On unknown maps, characters use individual traits without a mission profile.
Temporary aim changes require usable game data. A missing sight reading can
prevent scouting, and a blocked route can leave a task unfinished. Native AI
still controls firing and cover selection.

## Troubleshooting

- **The Human Factor tab is missing.** Check for `dwmapi.dll` in
  `ReadyOrNot\Binaries\Win64`. If you see `ReadyOrNot\ReadyOrNot\Binaries`,
  you extracted the ZIP one folder too deep.
- **UE4SS loads but the tab is missing.** After opening Options, look in
  `ReadyOrNot\Binaries\Win64\ue4ss\UE4SS.log` for `[Human Factor] Native bindings initialized`
  and `Options / Human Factor tab attached`. If the first message is missing, check
  that the mod folder contains `enabled.txt`, `Scripts\main.lua` and `dlls\main.dll`.
  If only the second is missing, look for `Menu unavailable` or `tab label unconfirmed`.
- **Settings appear unchanged.** Choose **Apply** and start a new mission. Controlled
  experiments use standard settings. If the menu reports newer settings, update
  Human Factor before editing them. If local storage is unavailable, changes last
  only until you quit.
- **The game no longer starts.** [Remove Human Factor](#uninstall) and restore
  the loader you backed up. Check the game build before reinstalling.

## Research

Tome.ml studies whether learning makes characters feel more realistic. You can
play offline with every gameplay feature. Joining is optional and requires a
research-enabled build. You must be at least 18.

The first time the single-player menu is ready, **Help improve AI behavior** opens
with every permission off. **View Research Notice** opens the
[full notice](mod/Scripts/menu/content.lua) and keeps your selections when you go back.
**Decline** or Escape/Back dismisses the invitation without joining.

To join, confirm your age and agreement to the notice. Choose what to share and
select **Save Preferences**. **Accept All** shares mission statistics and includes
controlled experiments, with a survey every fifth eligible mission.

You can join later or review your choices under **Options → Human Factor → Research**.
Your preferences are saved locally while enrollment awaits verification. Human Factor
retries if the service is unavailable. Participation starts with the next eligible
mission after verification. **Cancel** discards unsaved edits.

| Permission | What you share |
| --- | --- |
| Share mission statistics | Map, duration, outcome, settings, character responses, officer tasks, movement, reported SWAT deaths and prediction accuracy |
| Post-mission surveys | Optional ratings and skipped questions. Choose every eligible mission, every fifth mission or never. Skipping has no penalty. Surveys alone omit mission statistics. |
| Controlled experiments | Condition and order, even with surveys alone. Requires surveys or statistics. Learning alternates on and off under standard settings. Your saved settings stay intact. |

Only authorized researchers can access submissions. Random IDs link your records.
Submissions include software and study versions and your consent revision. If you
share both surveys and statistics, we link them by mission.

We exclude names, account and device IDs, locations, file paths, saves, chat,
recordings, screenshots and raw diagnostics. Cloudflare processes IP addresses for
HTTPS requests, including availability checks. The study keeps no IP log.

Windows [DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata)
protects your key and pending records in
`%LOCALAPPDATA%\Tome.ml\HumanFactor\Research\state.bin`. The queue holds up to 24
records. Each expires after 30 days or 12 failed upload attempts. When you share
statistics, Human Factor saves progress about every five seconds of play. If the
game closes unexpectedly, the next launch queues the last saved measurements as
an interrupted attempt. You may lose observations since the last save. In **Research**,
choose **Review** beside **Pending submissions** to inspect them. Changing permissions
stops collection and clears unsent records, including any mission in progress.
Saving unchanged choices or switching between enabled survey frequencies keeps
pending records. A new notice or incompatible protocol stops collection until you
consent again. **Don't ask again** silences future survey prompts. To withdraw
survey permission and clear pending submissions, choose **Stop surveys**.

**Withdraw participation** stops collection and cancels pending uploads. A request
in transit may still arrive. Researchers exclude withdrawn records on their next sync.
Earlier submissions stay in storage for up to 12 months from receipt. Consent
verification and withdrawal records may remain for up to 12 months after you leave.

For earlier removal, choose **Request deletion of submitted data**. This also
requests deletion for the earlier development study if its key is present. **Wait for
“Submitted records deleted” before deleting local research data or your Windows
profile.** Lost keys cannot be recovered. Backups may take longer to update.
Published group findings remain public.

<a id="study-design"></a>
<a id="data-dictionary"></a>
<a id="worker-and-private-storage"></a>
<a id="finding-a-submission"></a>
<a id="researcher-workflow"></a>

See the [study design and data dictionary](tools/human_factor/research/README.md).

## License

Human Factor uses the [MIT License](LICENSE). Semblance uses the
[Apache License 2.0](https://github.com/Tome-ml/Semblance/blob/d7fbcf892976e231561d21e6bdedf504dca49e63/LICENSE).

The mod folder's `NOTICE` credits UE4SS and its dependencies. The loader's license
is in `ue4ss\LICENSE`. Game content belongs to its respective owners. Tome.ml
reserves rights to its branding and trademarks.

<p align="center">
  <a href="https://tome.ml">
    <img src=".github/assets/tome.ml-logos.gif" alt="Tome.ml" width="170">
  </a>
</p>
