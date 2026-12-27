<h1 align="center">
  <img src=".github/assets/hf-logo.png" alt="Human Factor" width="372">
</h1>

<div align="center">

![version](https://img.shields.io/badge/version-0.1.2-111111?style=flat-square&labelColor=555555) ![game](https://img.shields.io/badge/game-Ready%20or%20Not-111111?style=flat-square&labelColor=555555) ![lua](https://img.shields.io/badge/lua-5.4-111111?style=flat-square&labelColor=555555) ![C++](https://img.shields.io/badge/C%2B%2B-23-111111?style=flat-square&labelColor=555555) ![license](https://img.shields.io/badge/license-MIT-111111?style=flat-square&labelColor=555555)

</div>

Human Factor changes how suspects, civilians and SWAT officers react in single-player
Ready or Not. It targets the Windows version of the game, build 155543.

Under stress, a suspect may take longer to aim. A civilian who sees someone flee may hesitate
to comply. [Semblance](https://github.com/Tome-ml/Semblance) tracks how often each character
hesitates after spotting an officer. That history can affect their next response.

Idle officers can explore, restrain suspects and secure dropped weapons. Your orders take
priority. Officers can retry blocked routes and step aside for teammates.

## Install the player ZIP

Close the game first. Other mods that replace the same difficulty settings, action presets
or Blueprints can conflict with Human Factor.

1. Look for `HumanFactor-0.1.2.zip` in [Releases](https://github.com/Tome-ml/Human-Factor/releases).
   If it's unavailable, [build from source](#build-from-source).
2. In Steam, right-click **Ready or Not** and select **Manage → Browse local files**.
3. Back up any existing `dwmapi.dll` and `ue4ss` folder in `ReadyOrNot\Binaries\Win64`.
4. Extract the ZIP's `ReadyOrNot` folder beside `ReadyOrNot.exe`. Merge folders.
   **Stop if asked to replace files.**
5. Start a single-player mission through Steam.

## Configure SWAT

Human Factor creates `%LOCALAPPDATA%\Tome.ml\HumanFactor` when the game starts.
To change modes, close the game and save one of these values in `autonomy.txt` in that folder.

- `autonomous` (default) lets officers explore and handle tasks.
- `assisted` lets officers help nearby without scouting ahead.
- `player-directed` leaves scouting and task assignments to you.

Movement recovery works in every mode. An invalid setting selects `player-directed`.
Delete the file to restore the default. Check `ReadyOrNot\Binaries\Win64\ue4ss\UE4SS.log`
for the active mode and messages about what keeps the squad waiting.

## Uninstall the player ZIP

Close the game and remove these two items.

- `ReadyOrNot\Content\Paks\pakchunk99-HumanFactor-Psychology_P.pak`
- `ReadyOrNot\Binaries\Win64\ue4ss\Mods\HumanFactor`

Remove `dwmapi.dll` and `ue4ss` only if you added them for Human Factor and no other mod
uses them. Restore your backups.

## Build from source

Run `.\build.ps1 -Local` in PowerShell from the project folder to create a private ZIP in
`dist\`. Local compilation needs CMake 3.24+ and the Visual Studio x64 C++ tools (MSVC 19.43+).
**The build may launch the game** to obtain mappings. Supply `-Mappings C:\path\155543.usmap`
to use an existing mapping file.

Add `-Development` for the inspectors. Use `Shift+F9` for the cinematic view, `Ctrl+F9` for
the technical view and `Ctrl+Page Up` or `Ctrl+Page Down` to switch pages.

If you used `-Install`, close the game and run `.\build.ps1 -Rollback` to restore the previous
installation.

## License

Human Factor uses the [MIT License](LICENSE). Semblance, its AI library, uses Apache 2.0.

Game content belongs to its respective owners. Tome.ml reserves rights to its branding and trademarks.

<p align="center">
  <a href="https://tome.ml"><img src=".github/assets/tome.ml-logos.gif" alt="Tome.ml" width="170"></a>
</p>
