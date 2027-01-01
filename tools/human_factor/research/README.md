# Human Factor research

Protocol 1 asks players “How realistic did the AI feel overall?” Secondary ratings
cover suspects, civilians, teammate competence and immersion. See the
[player guide](../../../README.md#research) for consent and deletion instructions.

## Study design

Each eligible controlled mission starts a fresh `Runtime` on an approved map with
Recommended settings. Condition A disables character learning, task interruption
updates, learned order suggestions and preference updates. B enables them. Both
keep perception, appraisal, memory, social signals and personality. Neither uses or
changes saved preferences.

Windows randomly selects the starting condition independently of gameplay.
Conditions alternate at mission start, even after an interruption. The survey
hides the assignment, though players may infer it. Players choose missions.
The game controls spawns.

Keep all eligible outcomes and the original five-point ratings. Compare each player's
median rating with learning on (B) to their median with learning off (A). Make a
separate comparison for each complete version header in `research.json`.
Schema 2 identifies the rebuilt 0.3.0 client. Earlier 0.3.0 clients used schema 1,
including builds that already used Semblance 0.11.0.
Count the pairs where B is higher, tied or lower. If at least two pairs have
different medians, exclude ties and report the share higher in B with a 95% Wilson
interval. Each player contributes once per version, regardless of mission count.

Break down overall ratings by starting condition and, for linked surveys, by map.
Exclude duplicate positions from paired comparisons. Exclude a player's pairs if
their records disagree on the starting condition. Paired task rates and durations
exclude interruptions and require complete observation windows. Resolved forecasts
from partial missions still contribute to calibration. Count players seen in only one condition
separately. They may still be playing.

Self-selection, skipped surveys, repeated play, map choice and updates can bias results.
Client measurements are unverified. Observational comparisons cannot establish
causation. Only player ratings address perceived realism.

Change the protocol version before changing the design.

## Data dictionary

[research.json](../../../data/research.json) defines fields and versions.
[gameplay.json](../../../data/gameplay.json) lists each setting's default, maximum and section.
Values follow menu order from zero. Earlier missions recorded a single `gameplay.mode`.
New missions record `gameplay.redTeam` and `gameplay.blueTeam` separately. CSV exports
mark fields absent from the recorded settings as `MISSING`.

| Fields | Meaning |
| --- | --- |
| `schema`, `protocol`, `consent`, `mod`, `semblance` | Record, study, notice and software versions |
| `participant`, `revision`, `mission`, `id`, `kind` | Random participant, consent and mission IDs, then submission ID and type. Survey IDs start with `s-`. |
| `condition`, `first`, `position` | Current and starting conditions, then mission number from one. Observational records use an empty `first` and position zero. |
| `build`, `map`, `gameplay` | Supported game build, approved map and active settings |
| `outcome`, `swatKilled` | Completed, failed, scored if flags conflict, or interrupted. Latest reported fallen SWAT count, null if unavailable. |
| `durationMs`, `deviation` | Game time between first and last observations. A gap marks missing samples or an unsaved tail after recovery. A shutdown header without observations has null duration and measurements. |
| `surveyDue`, `linked` | Scheduled survey and expected mission link. A scheduled survey may never appear. |
| `answers` | Ratings 1–5 in display order. Null means unanswered. `na` applies to suspects, civilians or SWAT. Skipped surveys create no record. |
| `counts` | Zero means no observed events. Null means no measurement window. |
| `intervals` | Completed count and total game milliseconds. Open intervals are excluded. Duration is null if none finished. |
| `calibration` | Five bins of width 0.2, including 1 in the last. Each stores resolved forecasts, positives, summed probabilities and summed squared errors. Both sums use millionths. |
| `ingested`, `sha256` | Worker receipt time in Unix milliseconds and SHA-256 of the canonical record. The hash detects corruption. It cannot verify gameplay. |

An encounter starts with suspicion, alert or combat. Further onsets count as repeats
until cooperation or flight. Combat timing starts at the preceding noncombat onset.
Cooperation and completed surrender use the latest onset. Settled excludes feigned
surrenders. Resumed counts returns to activity. Each accepted witness episode counts
once. Hesitation follows the game's flag. Lost tracking or sample gaps break timing.

Automatic orders count dispatches. Verification requires a matching confirmation,
including for evidence and restraints. Explicit stacks count player choices.
Moves include approaches and exploration requests. Rejections count separately.
Explorations count scouting attempts. A stall runs from assessment to release.
Recovery requires an intervention attempt, and restored progress requires subsequent
movement toward the goal. Known and visited sites describe the final exploration graph.

Calibration and Brier error count each forecast once if it resolves within its window,
directly or through a witness. Measurements cannot establish difficulty, intent, panic,
opportunities to surrender, compliance reversals, full order history, NPC survival,
friendly fire, map coverage or the cause of a response.

## Finding a submission

The [Worker](../../../worker/wrangler.jsonc) uses the private `human-factor-research`
bucket. To find records for one UTC day, search for a prefix such as
`records/2026-12-30_`. A mission and its linked survey share the mission's receipt
time, map and code in their filenames. Standalone surveys use their own time and
omit the map.

```text
records/2026-12-30_18-56-06Z_gas_4fd013da72cd847ea6b0_mission.json
records/2026-12-30_18-56-06Z_gas_4fd013da72cd847ea6b0_survey.json
records/2026-12-30_19-07-32Z_survey-only_547207d476413ca9bc71_survey.json
```

Use `ingested` for each submission's time. R2's **Modified** date can change during
a move. Leave `index/` intact for lookups and deletion. The service also maintains
`access/` for consent, `withdrawals/` for removals and `maintenance/` for cleanup.
See [Worker setup](../../../CONTRIBUTING.md#research-service) for deployment.

## Researcher workflow

Follow [Python setup](../../../CONTRIBUTING.md#python-setup). Analysis needs no game
installation. For downloads, use a
[bucket-scoped, read-only R2 token](https://developers.cloudflare.com/r2/api/tokens/).
Supply `CLOUDFLARE_ACCOUNT_ID`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` through
your secret manager. Run from the repository root and keep the output outside Git.

```powershell
python -m pip install ".[research]"
$out = Join-Path $env:LOCALAPPDATA 'Tome.ml\HumanFactor\Researcher'
python -m human_factor.research download --output $out
python -m human_factor.research validate --output $out
python -m human_factor.research export --format jsonl --output $out
python -m human_factor.research export --format csv --output $out
python -m human_factor.research analyze --output $out
```

Run `download` before each analysis and after restoring a backup. Repeat it to resume
an interrupted sync. The [S3 client](https://developers.cloudflare.com/r2/examples/aws/boto3/)
reads both storage layouts, fetches uncached records and counts identical copies once.
Each sync invalidates exports and removes expired, deleted or withdrawn records from
the local dataset. Refresh all working copies. Never publish individual records.

The `exports` folder holds a hash manifest and separate files for missions, surveys
and joined records. The full outer join keeps unmatched records. A match requires
the same participant, consent revision and mission ID. The mission must have a survey
due and the survey must permit linking. Both records must agree on condition and order
and use the same versions. Run a fresh download after upgrading. The Worker accepts
queued records from compatible builds under their original versions. The download
skips those earlier builds so the analysis covers only the current version.
Archived studies in `research.json` still fail import. Check them separately.

JSONL retains metadata. CSV prefixes dotted fields by type, indexes arrays in
dictionary order and distinguishes `MISSING` from `NOT_APPLICABLE`. The `analyze`
command writes `analysis.json` and `summary.md`.
