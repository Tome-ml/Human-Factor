# Contributing to Human Factor

Run PowerShell from the repository root on Windows x64. [pyproject.toml](pyproject.toml)
pins Semblance 0.11.0 by revision and digest.

## Build from source

Use CMake 3.24+ and the Visual Studio C++ workload with MSVC 19.43+.

Close *Ready or Not*. Replace the example path with a `.usmap` for Steam build
155543. **Without a mapping file or a cached copy, the build can start the game**
to generate one.

```powershell
.\build.ps1 -Local -Mappings C:\path\155543.usmap
```

The ZIP goes in `dist\`. Without a redistribution review, the build is private.
Add `-Install` to install it. Use `-Install -Launch` only for a live run.
To restore the previous installation, close the game and run `.\build.ps1 -Rollback`.

Add `-Development` for inspectors. Use `Shift+F9` for the cinematic view,
`Ctrl+F9` for the technical view and `Ctrl+Page Up` or `Ctrl+Page Down` to change pages.

### Research-enabled player build

The player ZIP from CI uses the research-enabled production build. For local builds,
`-Research` enables `HF_RESEARCH_APPROVED` in a separate build directory. Omit it for
offline play without enrollment. Installation leaves consent unchanged. Run `-Verify` separately
to compare the installed files with the archive and build receipt.

```powershell
.\build.ps1 -Local -Research -Mappings C:\path\155543.usmap -Install
.\build.ps1 -Research -Mappings C:\path\155543.usmap -Verify
```

### Redistribution review

For production builds, `build.ps1` reads `%LOCALAPPDATA%\Tome.ml\HumanFactor\review.json`
if present. To use another review, pass `-Review C:\path\review.json` for both build and
verification. [Approval](tools/human_factor/build/release.py) must cover the exact game
archive and UE4SS download and include the component notices to ship.

An approved local build produces `dist\HumanFactor-<version>.zip`. Keep development
builds private. Packaging does not deploy the Worker.

## Python setup

Activate a 64-bit Python 3.12+ virtual environment. Choose an unused SDK path outside
the repository.

```powershell
$env:HF_SOURCE_ROOT = $PWD.Path
$sdk = Join-Path $env:TEMP 'hf-semblance'
python -I tools/human_factor/build/acquire.py $sdk
python -m pip install $sdk .
```

## Test without starting the game

After [Python setup](#python-setup), run the following in the same shell. The coordinator
trace skips unless Lua 5.4 is on `PATH`. The parity build needs the
[native toolchain](#build-from-source) and an unused work directory.

```powershell
python -I -m unittest discover -s tests/python
python -I tests/python/test_parity.py --build $sdk --work build/parity
```

The parity command builds production with and without research, plus development. CTest runs
the Lua scenarios and compares native decisions with the Python model. After edits,
reinstall with `python -m pip install .` and use a fresh parity directory such as
`--work build/parity2`.

## Research service

### Testing locally

Use Node 22.18+ or 24 with Wrangler 4. Tests use synthetic submissions and local R2
storage. Never point them at the production bucket.

```powershell
Set-Location worker
npm ci
npm run check
npm test
npx wrangler dev --local --var COLLECT:true
```

In another terminal, run `Invoke-RestMethod http://localhost:8787/v1/protocol`.
Stop the server with Ctrl+C.

### Production deployments

From `worker/`, use an account authorized for `tome.ml` to preview the
[bindings](worker/wrangler.jsonc). Check for conflicts with the
[custom domain](https://developers.cloudflare.com/workers/configuration/routing/custom-domains/)
and [rate limit namespaces](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/).

```powershell
npx wrangler login
npx wrangler whoami
npx wrangler r2 bucket lifecycle list human-factor-research
npx wrangler deploy --env production --dry-run
```

<details>
<summary>First-time R2 setup</summary>

Create the bucket only if it is missing. Check the existing lifecycle rules before
adding an expiry rule.

```powershell
$bucket = 'human-factor-research'
npx wrangler r2 bucket create $bucket
npx wrangler r2 bucket lifecycle add $bucket research-expiry records/ --expire-days 365
```

</details>

Local collection is off by default. For a reset, pause production with
`npx wrangler deploy --env production --var COLLECT:false`. Confirm that
uploads have stopped across all active versions. Keep
withdrawal and deletion available. After in-flight writes finish, inventory the
private bucket and remove only previous mission and survey objects under `records/`.
Remove their `index/` entries last. Reconcile every page against a fresh inventory.
Preserve access records, withdrawal markers and the maintenance cursor.

Before enabling collection, confirm privacy and research approvals, review
the [Notice](mod/Scripts/menu/content.lua) and check provider logs and backup access.
Update the Worker before distributing the client. It accepts only the current and
explicitly compatible versions in [research.json](data/research.json). The rebuilt 0.3.0 client
uses record schema 2. Earlier 0.3.0 records keep schema 1 even when the Semblance
version matches. The consent policy is unchanged. Test deletion and rejection of archived queues in isolation.
Production sets `COLLECT` to `"true"` on
a normal deployment. Keep collection paused if rolling back to an earlier revision.

Deploy with `npx wrangler deploy --env production`. This binds `BUCKET` and assigns
`research.tome.ml`. Verify with `Invoke-RestMethod https://research.tome.ml/v1/protocol`.
The Worker needs no secret. Never distribute R2 credentials or upload raw telemetry
or replays.

Hourly cleanup resumes from its last batch. Monitor deletion requests and check
that expired records leave the bucket. Keep the notice and client in sync with
the retention policy. Collection stops if `RETENTION_MONTHS` differs from the schema.

<details>
<summary>Requests and authorization</summary>

After consent the client generates credentials. The Worker checks requests against
the salted digest in `access/`. A participant ID alone cannot authorize a request.

| Request | Purpose |
| --- | --- |
| `GET /v1/protocol` | Check compatibility |
| `POST /v1/enroll`, `POST /v1/consent` | Record explicit permissions |
| `POST /v1/mission`, `POST /v1/survey` | Store immutable records with [R2 conditional writes](https://developers.cloudflare.com/r2/api/workers/workers-api-reference/) |
| `POST /v1/receipt` | Return only the owner's receipt time |
| `POST /v1/withdraw`, `POST /v1/delete` | Stop sharing or delete records using the participant credential |

The client retries interrupted deletions. Confirm completion before erasing the local key.
See the [researcher workflow](tools/human_factor/research/README.md#researcher-workflow)
for exports.

</details>

## Pull requests

Describe what changes for players and link any relevant issues. List your checks,
distinguishing offline results from in-game observations. Include inspector screenshots
when helpful. Keep generated builds, recordings and research data out of Git.

GitHub release notes use commit subjects on the first-parent history of `main`
since the last published stable version. For merged pull requests, the title becomes
the entry. Describe the player-facing change in one short sentence. Use `Research:` or
`BREAKING CHANGE:` on separate lines in the commit body for study changes or
required upgrade steps.

When the commit list gets long, group related changes into highlights for players.
Keep required upgrade steps and changes to research participation visible.
Leave detailed instructions in the README.

To replace the commit list, start a first-parent commit body with
`Release notes v0.2.1..v0.3.0`, using the previous and upcoming tags.
Use `##` headings from [the release script](.github/release_notes.py).
Write each `- ` bullet as one short sentence on its own line without a final period.
The workflow checks the published revision before using the notes.
Later commits still contribute their own changes.
