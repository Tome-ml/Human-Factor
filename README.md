<h1 align="center">
  <img src=".github/assets/hf-logo.png" alt="Human Factor" width="372">
</h1>

<div align="center">

![version](https://img.shields.io/badge/version-0.1.0-111111?style=flat-square&labelColor=555555) ![game](https://img.shields.io/badge/game-Ready%20or%20Not-111111?style=flat-square&labelColor=555555) ![lua](https://img.shields.io/badge/lua-5.4-111111?style=flat-square&labelColor=555555) ![C++](https://img.shields.io/badge/C%2B%2B-23-111111?style=flat-square&labelColor=555555) ![license](https://img.shields.io/badge/license-MIT-111111?style=flat-square&labelColor=555555)

</div>

Human Factor is a single-player Ready or Not AI overhaul. It uses machine learning to adapt NPC behavior during each mission.

After seeing someone flee, a civilian may hesitate to comply. While you cover a doorway, an officer can secure a dropped weapon.

## Features

- **Suspect AI.** Under stress, suspects may turn more slowly or take longer to aim.
- **Civilian AI.** Frightened civilians may cower longer. Seeing others cooperate can calm them.
- **Adaptive AI.** [Semblance](https://github.com/Tome-ml/Semblance) learns how often characters hesitate after spotting an officer. That can affect their next response.
- **SWAT AI.** Idle officers can explore rooms and restrain suspects. Your orders come first.
- **Navigation.** Stuck officers can retry a route. Teammates can step aside.

## Installation

Avoid any Ready or Not AI mod that replaces the same difficulty settings, action presets or Blueprints.

From the project folder, run `.\build.ps1 -Local` in PowerShell to create a private ZIP in `dist\`. **This may launch the game.**

1. Close the game. In Steam, right-click **Ready or Not** and select **Manage → Browse local files**.
2. Back up any existing `dwmapi.dll` and `ue4ss` folder in `ReadyOrNot\Binaries\Win64`.
3. Drag the ZIP's `ReadyOrNot` folder beside `ReadyOrNot.exe`. Merge folders. **Stop if asked to replace files.**
4. Start a single-player mission through Steam.

## Configuration

With the game closed, use Notepad to save one line in `%LOCALAPPDATA%\Tome.ml\HumanFactor\autonomy.txt`.

- `autonomous` (default) lets officers explore and handle tasks.
- `assisted` lets officers help nearby without scouting ahead.
- `player-directed` leaves scouting and task assignments to you.

Recovery works in every mode. Delete `autonomy.txt` to restore the default.

## Uninstallation

Close the game and remove these two items.

- `ReadyOrNot\Content\Paks\pakchunk99-HumanFactor-Psychology_P.pak`
- `ReadyOrNot\Binaries\Win64\ue4ss\Mods\HumanFactor`

Remove `dwmapi.dll` and `ue4ss` only if you added them for Human Factor and no other mod uses them. Restore your backups.

## License

Human Factor uses the [MIT License](LICENSE). Semblance, its AI library, uses Apache 2.0.

Game content belongs to its respective owners. Tome.ml reserves rights to its branding and trademarks.

<p align="center">
  <a href="https://tome.ml"><img src=".github/assets/tome.ml-logos.gif" alt="Tome.ml" width="170"></a>
</p>
