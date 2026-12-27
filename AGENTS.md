# Repository Guidelines

## Project layout

Human Factor changes AI behavior in single-player Ready or Not.

- In the C++23 runtime, edit NPC decisions in `src/npc/` and squad navigation in `src/swat/`.
- `mod/Scripts/main.lua` loads the UE4SS Lua modules. Keep inspectors in `mod/Scripts/ui/`
  and out of production builds.
- `tools/human_factor/` contains build tooling and replay analysis. Keep the Python model in
  `tools/human_factor/reference/` consistent with native decisions.
- `data/` holds mission tuning and action presets. `pak/ReadyOrNot/` contains difficulty
  settings and Blueprint assets. Keep generated builds and local recordings out of commits.

## Build and run

Run PowerShell from the repository root. Use 64-bit Python 3.12+ and CMake 3.24+ with
the Visual Studio C++ workload for Windows x64.

To run CI checks without starting the game, activate a virtual environment in a fresh
checkout. Choose an unused SDK path outside the repository.

```powershell
$env:HF_SOURCE_ROOT = $PWD.Path
$sdk = Join-Path $env:TEMP 'hf-semblance'
python -I tools/human_factor/build/acquire.py $sdk
python -m pip install $sdk .
python -I tests/python/test_parity.py --build $sdk
```

This fetches the pinned Semblance sources and tests both runtimes.
After edits, run `python -m pip install .` and repeat the parity command with
`--work build/parity2` or another unused directory.

`.\build.ps1 -Local -Development -Mappings C:\path\155543.usmap` creates a development ZIP
in `dist/`. Omit `-Development` for production. Missing mappings can trigger a game launch.
Add `-Install -Launch` only for a live run.

## Coding style

Follow `.editorconfig` with four spaces and a 100-column limit. CMake and YAML use two spaces.
Check Python with `ruff check tools tests/python`. Format Lua 5.4 with StyLua and C++ with
clang-format. Use `PascalCase` for C++ types such as `Runtime`. Use `snake_case` for Python
functions and `lowerCamelCase` for Lua helpers.
Keep comments short and omit sentence punctuation. Preserve bundler directives such as `--@debug`.

## Testing

Run `python -I -m unittest discover -s tests/python` in the same shell. The coordinator trace
test skips unless `lua` is on `PATH`. Name Python test files `test_*.py` and methods
`test_*`. Put Lua scenarios in `tests/lua/` and native harnesses in `tests/native/`.
CTest compares native decisions against Python. Add regression cases for changed behavior.
There is no percentage coverage threshold.

## Commits and pull requests

History contains only `Initial commit`. Use short imperative subjects such as
`Fix officer retries at blocked doors`. Describe the behavior change and report the checks
you ran. Link relevant issues and include screenshots for inspector changes when available.
