# Repository guidelines

## Project structure

- Edit C++23 character behavior in `src/npc/` and squad navigation in `src/swat/`.
  Keep `tools/human_factor/reference/` in sync with native decisions.
- `mod/Scripts/main.lua` loads UE4SS modules. Keep settings in `mod/Scripts/menu/`
  and development-only inspectors in `mod/Scripts/ui/`.
- `data/` holds tuning and action presets. `pak/ReadyOrNot/` contains difficulty
  settings and Blueprints.
- `tools/human_factor/` handles builds and replay analysis. `worker/` handles submissions.
  Use `tools/human_factor/research/` for analysis. Keep study data out of game logs.

## Documentation

Match [player disclosures](README.md#research) to the in-game notice. Keep builds and
Worker operations in [CONTRIBUTING.md](CONTRIBUTING.md) and preserve the separate
[research guide](tools/human_factor/research/README.md). Update only affected passages.
Skip summaries and duplicate release histories. An empty diff is fine.

## Build and test

Use [offline tests](CONTRIBUTING.md#test-without-starting-the-game) unless the user
requests a live run. Missing mappings can start the game.

Cover behavior changes in `tests/python/` and the relevant Lua or native harness.

## Coding style

Follow `.editorconfig`. Use clang-format for C++ and StyLua for Lua 5.4. Run
`ruff check tools tests/python`.

Use `PascalCase` for C++ types, `snake_case` for C++ and Python functions and
`lowerCamelCase` for Lua helpers. Keep comments short, omit sentence punctuation
and preserve bundler directives such as `--@debug`.

## Commits and pull requests

Use short imperative subjects such as `Fix officer retries at blocked doors`.
Follow the [pull request guidelines](CONTRIBUTING.md#pull-requests).
