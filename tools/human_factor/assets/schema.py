import json
import re
import shutil
import subprocess
from io import TextIOWrapper
from pathlib import Path

from .serialization import (
    checked_export,
    imported_class,
    package_index,
    property_named,
    scalar,
    typed,
)
from .verification import fingerprint

API_SHA256 = "4048337707660c7c3d810b37747049c85c228d0ed602112685098047bd59dbab"


def schema_reader(work):
    if not shutil.which("dotnet"):
        raise ValueError("Full Blueprint builds need the .NET 8 SDK and UAssetAPI 1.1.0 (NuGet)")
    work.mkdir()
    for ext in (".cs", ".csproj"):
        shutil.copyfile(Path(__file__).with_name("Schema" + ext), work / ("Schema" + ext))
    subprocess.run(
        ["dotnet", "build", "Schema.csproj", "-c", "Release", "-o", "out", "--nologo"],
        cwd=work,
        check=True,
        timeout=240,
    )
    if fingerprint(work / "out/UAssetAPI.dll") != API_SHA256:
        raise ValueError("Unexpected UAssetAPI 1.1.0 binary")
    return work / "out/Schema.dll"


def read_schema(reader, file, mappings, targets, document):
    output = reader.parent / "slots.json"
    output.unlink(missing_ok=True)
    fields = {name: list(props) for name, props in targets.items()}
    subprocess.run(
        ["dotnet", reader, mappings, file, json.dumps(fields), output], check=True, timeout=180
    )
    layouts = json.loads(output.read_bytes())
    for name, wanted in fields.items():
        layout = layouts[name]
        data = checked_export(document, name)["Data"]
        slot_order(data, layout["slots"])
        gui = [p for p in data if p["Name"] in wanted]
        for prop, api in zip(gui, layout["scalars"], strict=True):
            kind = "Bool" if type(api["value"]) is bool else "Float"
            if (
                prop["Name"] != api["name"]
                or prop["ArrayIndex"] != api["index"]
                or prop["IsZero"] != api["zero"]
                or scalar(prop, kind) != api["value"]
            ):
                raise ValueError(f"{name}.{prop['Name']}: UAssetGUI and UAssetAPI disagree")
    return layouts


def reflection(path):
    def unique(pairs):
        result = {}
        for name, value in pairs:
            if name in result:
                raise ValueError(f"Duplicate JMAP member {name}")
            result[name] = value
        return result

    dump = json.loads(path.read_bytes(), object_pairs_hook=unique)
    meta = dump["metadata"]
    engine = meta["engine_version"]
    if (
        (engine["major"], engine["minor"]) != (5, 3)
        or not meta["source"].casefold().startswith("readyornot")
        or not isinstance(dump["objects"], dict)
    ):
        raise ValueError("Expected a Ready or Not UE 5.3 JMAP from an unmodified build 155543")
    return dump["objects"]


def object_path(doc, index):
    if not index:
        raise ValueError("Missing Blueprint object reference")
    parts = []
    seen = set()
    while index:
        if index in seen or not -len(doc["Imports"]) <= index <= len(doc["Exports"]):
            raise ValueError("Invalid Blueprint object reference")
        seen.add(index)
        obj = doc["Exports"][index - 1] if index > 0 else doc["Imports"][-index - 1]
        parts.append(obj["ObjectName"])
        index = package_index(obj["OuterIndex"])
    package = parts.pop() if parts[-1].startswith("/") else doc["FolderName"]
    return package + "." + ":".join(reversed(parts))


def hierarchy(doc, export, schema, objects, parent_package):
    cls = package_index(export["ClassIndex"])
    path = object_path(doc, cls)
    parent = None
    if cls > 0:
        generated = doc["Exports"][cls - 1]
        if package_index(generated["ClassDefaultObject"]) != doc["Exports"].index(export) + 1:
            raise ValueError(f"{path}: invalid class default object")
        parent = object_path(doc, package_index(generated["SuperStruct"]))
    chain = {}
    for layer in schema["chain"]:
        name, module = layer["name"], layer["module"]
        if objects is None and chain:
            path = module + "." + name
        if (
            not path
            or path.rsplit(".", 1)[-1] != name
            or name in chain
            or module
            and path != module + "." + name
        ):
            raise ValueError(f"{export['ObjectName']}: inconsistent schema for {name} at {path}")
        chain[name] = path
        if objects is None:
            if len(chain) == 2 and parent and path != parent:
                raise ValueError(f"{name}: cooked parent differs from schema")
            path = None
            continue
        entry = objects.get(path)
        if entry is None and path.startswith("/Game/"):
            if not parent:
                package = parent_package(path.rpartition(".")[0])
                (generated,) = [e for e in package["Exports"] if e["ObjectName"] == name]
                if (
                    package_index(generated["OuterIndex"])
                    or imported_class(package, generated) != "BlueprintGeneratedClass"
                ):
                    raise ValueError(f"Unverified parent class {path}")
                parent = object_path(package, package_index(generated["SuperStruct"]))
            path = parent
        else:
            if (
                not entry
                or entry["type"] != "Class"
                or (parent and entry["super_struct"] != parent)
            ):
                raise ValueError(f"Missing or incompatible JMAP class {path}")
            if sum(p["array_dim"] for p in entry["properties"]) != layer["count"]:
                raise ValueError(f"USMAP/JMAP property count differs for {path}")
            path = entry["super_struct"]
        parent = None
    if path or not chain or next(reversed(chain.values())) != "/Script/CoreUObject.Object":
        raise ValueError("Incomplete inherited schema")
    return chain


def slot_order(data, slots):
    indices = {(f["name"], f["element"]): f["slot"] for f in slots}
    if len(indices) != len(slots) or len(set(indices.values())) != len(slots):
        raise ValueError("Duplicate declaration or schema slot")
    order = [indices.get((p["Name"], p["ArrayIndex"])) for p in data]
    if None in order or order != sorted(set(order)):
        raise ValueError("Unmapped, duplicate or out-of-order serialized field")
    return order


def declaration(schema, chain, objects, name, kind):
    fields = [f for f in schema["slots"] if f["name"].casefold() == name.casefold()]
    if len(fields) != 1:
        raise ValueError(f"{name}: missing or ambiguous USMAP declaration")
    field = fields[0]
    owner = chain[field["owner"]]
    if (
        field["name"] != name
        or field["kind"] != kind
        or field["element"] != 0
        or field["dimension"] != 1
    ):
        raise ValueError(f"{name}: incompatible owner, type or array")
    flags_text = field["flags"]
    if objects is not None:
        members = [
            (path, p)
            for path in chain.values()
            for p in objects.get(path, {}).get("properties", ())
            if p["name"].casefold() == name.casefold()
        ]
        if len(members) != 1:
            raise ValueError(f"{name}: missing or ambiguous JMAP declaration")
        path, prop = members[0]
        if prop["name"] != name or owner != path or prop["type"] != kind or prop["array_dim"] != 1:
            raise ValueError(f"{name}: incompatible reflected owner, type or array")
        members = objects[owner]["properties"]
        if sum(p["array_dim"] for p in members[: members.index(prop)]) != field["index"]:
            raise ValueError(f"{owner}.{name}: mismatched reflected index")
        flags_text = prop["flags"]
    flags = set(re.findall(r"CPF_\w+", flags_text))
    mapped = set(re.findall(r"CPF_\w+", field["flags"])) - {"CPF_None"}
    if (
        mapped
        and mapped != flags
        or flags
        & {"CPF_Transient", "CPF_SkipSerialization", "CPF_Deprecated", "CPF_EditorOnly", "CPF_Parm"}
    ):
        raise ValueError(f"{name}: incompatible serialization flags")
    return dict(
        declaringClass=owner,
        propertyType=kind,
        schemaIndex=field["index"],
        slot=field["slot"],
        dimension=1,
        arrayIndex=0,
        flags=flags_text,
    )


def insert(data, schema, name, kind, value):
    order = slot_order(data, schema["slots"])
    (field,) = [f for f in schema["slots"] if f["name"] == name]
    if (
        field["kind"] != kind
        or field["dimension"] != 1
        or field["element"]
        or field["slot"] in order
        or kind not in ("BoolProperty", "FloatProperty")
    ):
        raise ValueError(f"Cannot insert {name}")
    prop = json.loads(field["prototype"])
    if (
        prop["Name"] != name
        or prop["ArrayIndex"] != 0
        or not typed(prop, kind.removesuffix("Property"))
    ):
        raise ValueError(f"Invalid UAssetAPI prototype for {name}")
    if (
        kind == "BoolProperty"
        and type(value) is not bool
        or kind == "FloatProperty"
        and type(value) is not float
    ):
        raise ValueError(f"Invalid value for {name}")
    prop.update(Value="+0" if kind == "FloatProperty" and value == 0 else value, IsZero=value == 0)
    data.insert(sum(i < field["slot"] for i in order), prop)
    return prop


def default_object(objects, path, entry):
    cls = objects[entry["class"]]
    return cls["class_default_object"] == path and "RF_ClassDefaultObject" in entry["object_flags"]


def inherited(doc, export, name, kind, chain, objects, parent_package):
    # SuperIndex tracks classes while TemplateIndex supplies defaults
    trace = []
    while index := package_index(export["TemplateIndex"]):
        path = object_path(doc, index)
        if path in trace or len(trace) >= 32:
            raise ValueError(f"Cyclic template {path}")
        trace.append(path)
        if path.startswith("/Script/"):
            entry = objects.get(path)
            if entry and entry["class"] in chain.values() and name in entry["property_values"]:
                if default_object(objects, path, entry) or (
                    ":" in path
                    and entry["outer"] == path.rpartition(":")[0]
                    and "RF_ArchetypeObject" in entry["object_flags"]
                ):
                    return entry["property_values"][name], "reflected template", trace
            break
        if index < 0:
            package = path.partition(".")[0]
            doc = parent_package(package)
            matches = [i for i in range(1, len(doc["Exports"]) + 1) if object_path(doc, i) == path]
            if len(matches) != 1:
                raise ValueError(f"Ambiguous template {path}")
            index = matches[0]
        export = doc["Exports"][index - 1]
        if object_path(doc, package_index(export["ClassIndex"])) not in chain.values():
            raise ValueError(f"Incompatible template {path}")
        field = property_named(export["Data"], name)
        if field is not None:
            if field["ArrayIndex"] != 0:
                raise ValueError(f"Unexpected array index for {name}")
            return scalar(field, kind), "serialized template", trace
    return None, None, trace


def effective(doc, export, name, kind, chain, objects, parent_package, path):
    target = objects.get(path)
    if target and name in target["property_values"]:
        cls = next(iter(chain.values()))
        if target["class"] != cls:
            raise ValueError(f"Unexpected reflected class for {path}")
        if default_object(objects, path, target):
            return target["property_values"][name], "reflected target CDO", [path]
        if (
            ":" in path
            and target["outer"] == path.rpartition(":")[0]
            and "RF_ArchetypeObject" in target["object_flags"]
        ):
            return target["property_values"][name], "reflected template", [path]
        raise ValueError(f"Unverified reflected default {path}")
    return inherited(doc, export, name, kind, chain, objects, parent_package)


def probe_values(log, identity):
    if not log:
        return {}
    started = False
    readings = {}
    begin = "[HF-vanilla] " + identity
    utf16 = (b"\xff\xfe", b"\xfe\xff")
    with (
        log.open("rb") as raw,
        TextIOWrapper(
            raw,
            encoding="utf-16" if raw.peek(2).startswith(utf16) else "utf-8-sig",
            errors="replace",
        ) as stream,
    ):
        for line in stream:
            _, marker, text = line.partition(begin)
            if not marker:
                continue
            text = text.strip()
            if text == "begin":
                started = True
                readings.clear()
                continue
            if not started or not text.startswith("default\t"):
                continue
            _, target, owner, field, sample, value = text.split("\t")
            samples = readings.setdefault((target, owner, field), {})
            tick = int(sample) if sample.isdecimal() else 0
            number = json.loads(value)
            if not 1 <= tick <= 60 or tick in samples or type(number) not in (int, float, bool):
                raise ValueError(f"Invalid probe sample {field}")
            samples[tick] = number
    if not started or not readings:
        raise ValueError("Expected vanilla default samples for the same archive and mapping inputs")
    result = {}
    for key, samples in readings.items():
        first = next(iter(samples.values()))
        if any(type(v) is not type(first) or v != first for v in samples.values()):
            raise ValueError(f"Unstable vanilla default {key}")
        if len(samples) >= 2:
            result[key] = first
    return result
