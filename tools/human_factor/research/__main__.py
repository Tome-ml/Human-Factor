import argparse
import csv
import io
import json
import os
from pathlib import Path

from human_factor.reference.settings import RESEARCH

from .analysis import analyze, summary
from .records import (
    OUTPUTS,
    RECORDED_CONTROLS,
    canonical,
    client,
    dataset,
    download,
    joined,
    sha,
    write,
)


def columns(kind):
    names = ["ingested", "sha256", *RESEARCH["version"], *RESEARCH["common"]]
    if kind == "survey":
        return names + ["linked", *("answers." + key for key in RESEARCH["questions"])]
    return names + [
        "build",
        "map",
        "durationMs",
        "swatKilled",
        "outcome",
        "surveyDue",
        "deviation",
        *("gameplay." + key for key in sorted(RECORDED_CONTROLS | {"mode"})),
        *("counts." + key for key in RESEARCH["counts"]),
        *(f"intervals.{key}.{i}" for key in RESEARCH["intervals"] for i in range(2)),
        *(f"calibration.{i}.{j}" for i in range(5) for j in range(4)),
    ]


def cell(value):
    if value is None:
        return "MISSING"
    if value == "na":
        return "NOT_APPLICABLE"
    if isinstance(value, str) and value.lstrip().startswith(("=", "+", "-", "@")):
        return "'" + value
    return value


def fields(doc, kind):
    for name in columns(kind):
        if name in ("ingested", "sha256"):
            value = doc[name] if doc else None
        else:
            value = doc["record"] if doc else None
            for part in name.split("."):
                if value is None:
                    break
                if part in ("mode", "redTeam", "blueTeam"):
                    value = value.get(part)
                else:
                    value = value[int(part)] if isinstance(value, list) else value[part]
        yield cell(value)


def export(root, pairs, fmt):
    for title, kinds in (
        ("missions", ["mission"]),
        ("surveys", ["survey"]),
        ("joined", ["mission", "survey"]),
    ):
        buffer = io.StringIO(newline="")
        writer = csv.writer(buffer, lineterminator="\n")
        if fmt == "csv":
            writer.writerow([kind + "." + name for kind in kinds for name in columns(kind)])
        for pair in pairs:
            row = pair if len(kinds) > 1 else pair[kinds[0]]
            if row is None:
                continue
            if fmt == "csv":
                writer.writerow([value for kind in kinds for value in fields(pair[kind], kind)])
            else:
                buffer.write(canonical(row).decode() + "\n")
        write(root / f"{title}.{fmt}", buffer.getvalue().encode())


def run(command, root, fmt=None):
    if command == "download":
        download(root, client())
    docs = dataset(root)
    pairs = list(joined(docs))
    out = root / "exports"
    manifest_path = out / "manifest.json"
    if manifest_path.exists():
        previous = json.loads(manifest_path.read_bytes())
        if previous.get("version") != RESEARCH["version"]:
            raise ValueError("Study changed. Run download before reusing these exports.")
    if command == "export":
        export(out, pairs, fmt)
    if command == "analyze":
        report = analyze(pairs)
        write(out / "analysis.json", json.dumps(report, indent=2, sort_keys=True).encode())
        write(out / "summary.md", summary(report).encode())
    manifest = dict(
        version=RESEARCH["version"],
        records=len(docs),
        sha256=sha(canonical(docs)),
        files={
            name: sha((out / name).read_bytes())
            for name in OUTPUTS
            if name != "manifest.json" and (out / name).is_file()
        },
    )
    write(manifest_path, canonical(manifest))
    print(f"{len(docs)} records, {len(pairs)} mission IDs. Output in {out}")


def main():
    parser = argparse.ArgumentParser(
        prog="python -m human_factor.research",
        description="Work with a local copy of the Human Factor research records.",
        allow_abbrev=False,
    )
    parser.add_argument("command", choices=("download", "validate", "export", "analyze"))
    parser.add_argument("--format", choices=("jsonl", "csv"), help="Required for export")
    home = Path(os.getenv("LOCALAPPDATA", Path.home())) / "Tome.ml/HumanFactor/Researcher"
    parser.add_argument(
        "--output", type=Path, default=home, help="Private dataset folder outside Git"
    )
    args = parser.parse_args()
    if (args.command == "export") != bool(args.format):
        parser.error("Only export takes --format. Choose csv or jsonl when exporting.")
    root = args.output.resolve()
    if any((p / ".git").exists() for p in (root, *root.parents)):
        parser.error("Choose an output folder outside Git.")
    try:
        run(args.command, root, args.format)
    except (ValueError, OSError, KeyError, ImportError) as exc:
        parser.error(f"{type(exc).__name__}. Check the dataset and local R2 configuration.")


if __name__ == "__main__":
    main()
