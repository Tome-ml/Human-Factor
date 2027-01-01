import calendar
import hashlib
import json
import os
import re
from contextlib import closing
from datetime import UTC, datetime

from human_factor.reference.settings import DEFAULTS, RESEARCH, effective

RECORDED_CONTROLS = DEFAULTS.keys() - {"doorPolicy"}
MAX_BYTES = 32_768
ID = r"[a-f0-9]{32}"
LEGACY = re.compile(rf"records/({ID})/({ID})/(mission|survey)\.json")
FLAT = re.compile(
    r"records/(\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}Z)_"
    r"([a-z_-]+)_([a-f0-9]{20})_(mission|survey)\.json"
)
INDEX = re.compile(rf"index/({ID})-({ID})\.json")
OUTPUTS = [
    f"{group}.{ext}" for group in ("missions", "surveys", "joined") for ext in ("jsonl", "csv")
]
OUTPUTS += ["analysis.json", "summary.md", "manifest.json"]


def canonical(obj) -> bytes:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def require(ok):
    if not ok:
        raise ValueError("Research record failed validation")


def integer(v, maximum=1_000_000):
    return type(v) is int and 0 <= v <= maximum


def exact(obj, keys):
    require(isinstance(obj, dict) and set(obj) == set(keys))


def validate(row: dict, *, archived=False) -> None:
    kind = row.get("kind")
    require(kind in ("mission", "survey"))
    exact(row, [*RESEARCH["version"], *RESEARCH["common"], *RESEARCH[kind]])
    version = {key: row[key] for key in RESEARCH["version"]}
    require(all(type(version[k]) is type(v) for k, v in RESEARCH["version"].items()))
    require(
        version == RESEARCH["version"]
        or archived
        and version in RESEARCH["archivedVersions"] + RESEARCH["compatibleVersions"]
    )
    for k in ("participant", "revision", "mission"):
        require(isinstance(row[k], str) and re.fullmatch(ID, row[k]))
    position, first = row["position"], row["first"]
    require(integer(position))
    if position:
        require(first in ("A", "B"))
        other = "B" if first == "A" else "A"
        require(row["condition"] == (first if position % 2 else other))
    else:
        require(first == "" and row["condition"] == "observational")
    if kind == "survey":
        validate_survey(row)
        return
    require(row["id"] == row["mission"] and row["map"] in RESEARCH["missions"])
    require(row["build"] == RESEARCH["build"] and type(row["build"]) is int)
    require(row["outcome"] in RESEARCH["outcomes"] and type(row["surveyDue"]) is bool)
    require(row["outcome"] != "interrupted" or not row["surveyDue"])
    gameplay = row["gameplay"]
    values = effective(gameplay)
    expected = DEFAULTS
    if "mode" in gameplay:
        require(row["schema"] == 1)
        exact(gameplay, (RECORDED_CONTROLS - {"redTeam", "blueTeam"}) | {"mode"})
        expected = DEFAULTS | {"redTeam": 2, "blueTeam": 2}
    else:
        exact(gameplay, RECORDED_CONTROLS)
    require(values["enabled"] == 1)
    if position:
        require(values == expected | {"learning": int(row["condition"] == "B")})
    validate_measurements(row)


def validate_survey(row):
    require(row["id"] == "s-" + row["mission"] and type(row["linked"]) is bool)
    exact(row["answers"], RESEARCH["questions"])
    rated = False
    for name, response in row["answers"].items():
        if response is None or response == "na" and name in RESEARCH["questions"][:3]:
            continue
        require(integer(response, 5) and response > 0)
        rated = True
    require(rated)


def validate_measurements(row):
    require(row["swatKilled"] is None or integer(row["swatKilled"], 512))
    if row["deviation"] == "gap" and row["durationMs"] is None:
        require(all(row[k] is None for k in ("counts", "intervals", "calibration")))
        return
    if row["deviation"] == "shutdown":
        require(row["swatKilled"] is None)
        require(row["outcome"] == "interrupted" and not row["surveyDue"])
        require(all(row[k] is None for k in ("durationMs", "counts", "intervals", "calibration")))
        return
    require(row["deviation"] in ("none", "gap") and integer(row["durationMs"], 86_400_000))
    counts = row["counts"]
    exact(counts, RESEARCH["counts"])
    require(all(integer(n) for n in counts.values()))
    require(
        counts["evidence"] + counts["restraints"]
        <= counts["verifiedOrders"]
        <= counts["automaticOrders"]
    )
    require(counts["rejectedMoves"] <= counts["moves"])
    require(counts["restoredProgress"] <= counts["recoveries"] <= counts["stalls"])
    require(counts["visitedSites"] <= counts["knownSites"])
    require(counts["direct"] + counts["witnessed"] <= counts["forecasts"])
    exact(row["intervals"], RESEARCH["intervals"])
    for pair in row["intervals"].values():
        require(isinstance(pair, list) and len(pair) == 2)
        n, ms = pair
        require(integer(n) and (integer(ms, n * 86_400_000) if n else ms is None))
    bins = row["calibration"]
    require(isinstance(bins, list) and len(bins) == 5)
    for group in bins:
        require(isinstance(group, list) and len(group) == 4)
        n, outcomes, expected, error = group
        require(integer(n) and integer(outcomes, n))
        require(integer(expected, n * 1_000_000) and integer(error, n * 1_000_000))
    require(sum(b[0] for b in bins) == counts["direct"] + counts["witnessed"])


def pair_code(participant: str, mission: str) -> str:
    return sha(f"{participant}/{mission}".encode())[:20]


def checked(key: str, data: bytes, *, archived=False) -> dict:
    require(len(data) < MAX_BYTES)
    doc = json.loads(data)
    exact(doc, ("record", "ingested", "sha256"))
    row = doc["record"]
    require(isinstance(row, dict) and sha(canonical(row)) == doc["sha256"])
    require(integer(doc["ingested"], 10**13))
    validate(row, archived=archived)
    legacy = LEGACY.fullmatch(key)
    if legacy:
        require(legacy.groups() == (row["participant"], row["mission"], row["kind"]))
    else:
        match = FLAT.fullmatch(key)
        require(match)
        stamp, label, code, kind = match.groups()
        datetime.strptime(stamp, "%Y-%m-%d_%H-%M-%SZ")
        require(kind == row["kind"] and code == pair_code(row["participant"], row["mission"]))
        if kind == "mission":
            require(label == row["map"])
        elif row["linked"]:
            require(label in RESEARCH["missions"])
        else:
            require(label == "survey-only")
    return doc


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_bytes(data)
    temp.replace(path)


def cutoff(now):
    year, month = divmod(now.year * 12 + now.month - 1 - RESEARCH["months"], 12)
    day = min(now.day, calendar.monthrange(year, month + 1)[1])
    return int(now.replace(year=year, month=month + 1, day=day).timestamp() * 1000)


def invalidate(root):
    for name in OUTPUTS:
        (root / "exports" / name).unlink(missing_ok=True)


def client():
    import boto3

    account = os.environ["CLOUDFLARE_ACCOUNT_ID"]
    if not re.fullmatch(ID, account):
        raise ValueError("Invalid Cloudflare account ID")
    return boto3.client(
        "s3",
        region_name="auto",
        endpoint_url=f"https://{account}.r2.cloudflarestorage.com",
        aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
        aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"],
    )


def download(root, s3, bucket="human-factor-research", now=None):
    now = now or datetime.now(UTC)
    pending = root / "sync.pending"
    write(pending, b"")
    invalidate(root)
    cache = root / "research-cache"
    cache.mkdir(exist_ok=True)
    entries = {}

    def objects(prefix):
        pages = s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix)
        for page in pages:
            yield from page.get("Contents", ())

    def withdrawals():
        return {item["Key"].split("/")[1].removesuffix(".json") for item in objects("withdrawals/")}

    withdrawn = withdrawals()
    blocked = set()
    if withdrawn:
        for item in objects("index/"):
            index = INDEX.fullmatch(item["Key"])
            require(index)
            if index[1] in withdrawn:
                blocked.add(pair_code(*index.groups()))
    boundary = cutoff(now)
    for item in objects("records/"):
        key, tag = item["Key"], item["ETag"]
        legacy, flat = LEGACY.fullmatch(key), FLAT.fullmatch(key)
        require((legacy or flat) and item["Size"] < MAX_BYTES)
        if (legacy and legacy[1] in withdrawn) or (flat and flat[3] in blocked):
            continue
        if "LastModified" in item and item["LastModified"].timestamp() * 1000 < boundary:
            continue
        name = sha(canonical([key, tag])) + ".json"
        path = cache / name
        cached = path.exists()
        if cached:
            doc = checked(key, path.read_bytes(), archived=True)
        else:
            response = s3.get_object(Bucket=bucket, Key=key, IfMatch=tag)
            with closing(response["Body"]) as source:
                data = source.read(MAX_BYTES)
            doc = checked(key, data, archived=True)
        row = doc["record"]
        version = {k: row[k] for k in RESEARCH["version"]}
        if version != RESEARCH["version"]:
            require(version in RESEARCH["compatibleVersions"])
            continue
        if not cached:
            write(path, data)
        if doc["ingested"] < boundary or row["participant"] in withdrawn:
            continue
        identity = row["participant"], row["mission"], row["kind"]
        if identity in entries:
            # Both keys can be visible during a verified move
            other = entries[identity][1]
            require(json.loads((cache / other).read_bytes()) == doc)
            if legacy:
                continue
        entries[identity] = key, name

    # Catch withdrawals during a long download
    withdrawn.update(withdrawals())
    catalog = {key: name for (p, _, _), (key, name) in entries.items() if p not in withdrawn}
    wanted = set(catalog.values())
    for file in cache.iterdir():
        if re.fullmatch(r"[0-9a-f]{64}\.json(\.tmp)?", file.name) and file.name not in wanted:
            file.unlink()
    write(root / "catalog.json", canonical(catalog))
    pending.unlink()


def dataset(root, now=None):
    if (root / "sync.pending").exists():
        raise ValueError("Download interrupted. Run download again before exporting.")
    catalog = json.loads((root / "catalog.json").read_bytes())
    records, expired = [], []
    boundary = cutoff(now or datetime.now(UTC))
    for key, name in sorted(catalog.items()):
        require(re.fullmatch(r"[a-f0-9]{64}\.json", name))
        path = root / "research-cache" / name
        doc = checked(key, path.read_bytes())
        if doc["ingested"] < boundary:
            expired.append(key)
        else:
            records.append(doc)
    if expired:
        invalidate(root)
        stale = [catalog.pop(key) for key in expired]
        write(root / "catalog.json", canonical(catalog))
        for name in stale:
            (root / "research-cache" / name).unlink(missing_ok=True)
    return records


def joined(records):
    pairs = {}
    for doc in records:
        row = doc["record"]
        key = (row["participant"], row["revision"], row["mission"])
        pair = pairs.setdefault(key, {"mission": None, "survey": None})
        kind = row["kind"]
        require(pair[kind] is None or pair[kind] == doc)
        pair[kind] = doc
    for _, pair in sorted(pairs.items()):
        if pair["mission"] and pair["survey"]:
            mission = pair["mission"]["record"]
            survey = pair["survey"]["record"]
            require(mission["surveyDue"] and survey["linked"])
            fields = (*RESEARCH["version"], "first", "condition", "position")
            require(all(mission[k] == survey[k] for k in fields))
        yield pair
