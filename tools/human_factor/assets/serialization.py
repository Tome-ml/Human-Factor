import hashlib
import json
import shutil
import struct
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from .verification import FAILED, INHERITED, MISSING, record, serialized


def asset_bytes(path, *, expected=None, item=None):
    header = path.with_suffix(".uasset").read_bytes()
    data = path.with_suffix(".uexp").read_bytes()
    digest = hashlib.sha256(header)
    digest.update(data)
    actual = digest.hexdigest()
    if item is not None:
        item["input"] = actual
    if expected is not None and actual != expected:
        record(item, "fingerprint", FAILED, True, actual, expected)
        raise ValueError(f"{path}: unrecognized build 155543 source fingerprint")
    return header, data, actual


def companions(path, target):
    for file in sorted(path.parent.glob(path.stem + ".*")):
        if file.suffix in (".uasset", ".uexp", ".json"):
            continue
        if file.suffix not in (".ubulk", ".uptnl"):
            raise ValueError(f"Unrecognized package companion {file.name}")
        dest = target.parent / file.name
        if not dest.exists():
            shutil.copyfile(file, dest)
        elif dest.read_bytes() != file.read_bytes():
            raise ValueError(f"Changed companion {file.name}")


def package_index(index):
    if isinstance(index, dict):
        index = index.get("Index")
    if type(index) is not int:
        raise ValueError("Invalid package index")
    return index


def checked_export(document, name):
    exports = [e for e in document["Exports"] if e["ObjectName"] == name]
    if len(exports) != 1 or not isinstance(exports[0].get("Data"), list):
        raise ValueError(f"Expected one readable export {name}")
    export = exports[0]
    owner = package_index(export.get("OuterIndex"))
    if not 0 <= owner <= len(document["Exports"]):
        raise ValueError(f"{name}: missing or invalid export owner")
    if owner and (
        document["Exports"][owner - 1] is export or name.startswith(("AP_", "Default__"))
    ):
        raise ValueError(f"{name}: unexpected outer export")
    if owner and package_index(document["Exports"][owner - 1]["OuterIndex"]) != 0:
        raise ValueError(f"{name}: unverified component owner")
    return export


def property_named(data, field):
    matches = [item for item in data if item.get("Name") == field]
    if len(matches) > 1:
        raise ValueError(f"Ambiguous property {field}")
    return matches[0] if matches else None


def single(value):
    return struct.unpack("<f", struct.pack("<f", value))[0]


def typed(prop, kind):
    return prop and prop.get("$type", "").split(",")[0].split(".")[-1] == kind + "PropertyData"


def imported_class(document, entry):
    index = package_index(entry.get("ClassIndex"))
    if not -len(document.get("Imports", [])) <= index < 0:
        raise ValueError("Unresolved class import")
    return document["Imports"][-index - 1]["ObjectName"]


def decode(file, editor, mappings):
    out = file.with_suffix(".json")
    generated = file.stem + "_C"
    for _ in range(2):
        out.unlink(missing_ok=True)
        subprocess.run(
            [editor, "tojson", file, out, "VER_UE5_3", mappings], check=True, timeout=180
        )
        if not out.is_file():
            raise ValueError(f"{file.name}: no export from UAssetGUI, check version and .usmap")
        document = json.loads(out.read_text(encoding="utf-8-sig"))
        # UAssetGUI can exit successfully with an unreadable generated class
        if all(
            "ClassDefaultObject" in e and "SuperStruct" in e
            for e in document["Exports"]
            if e["ObjectName"] == generated
        ):
            return document
    raise ValueError(
        f"{file.name}: UAssetGUI could not resolve {generated} parent and class default object"
    )


def scalar(prop, kind):
    if typed(prop, kind):
        value = prop["Value"]
        if kind == "Bool" and type(value) is bool:
            return value
        if kind == "Float":
            if value in ("+0", "-0"):
                return float(value)
            if type(value) in (float, int):
                return single(value)
    raise ValueError(f"Expected {kind}PropertyData for {prop and prop.get('Name')}")


def mapped_readback(document, prop):
    fields = checked_export(document, prop["export"])["Data"]
    path = prop["path"]
    if path.startswith("Action."):
        fields = property_named(fields, "Action")["Value"]
        if path.startswith("Action.Considerations["):
            index = int(path.split("[")[1].split("]")[0])
            fields = property_named(fields, "Considerations")["Value"][index]["Value"]
    field = path.partition(" (")[0].rsplit(".", 1)[1]
    data = property_named(fields, field)
    return scalar(data, "Bool" if type(prop["requested"]) is bool else "Float")


def semantic_hash(document):
    def normalize(obj):
        if isinstance(obj, list):
            return [normalize(x) for x in obj]
        if isinstance(obj, dict):
            if typed(obj, "Float") and type(obj.get("Value")) in (float, int):
                return obj | {"Value": single(obj["Value"])}
            return {k: normalize(v) for k, v in obj.items()}
        return obj

    return hashlib.sha256(
        json.dumps(normalize(document), sort_keys=True, allow_nan=False).encode()
    ).hexdigest()


def verify_layout(expected, actual, resized, original, target):
    before = original.with_suffix(".uexp").read_bytes()
    after = target.with_suffix(".uexp").read_bytes()
    header = original.stat().st_size
    if header != target.stat().st_size:
        raise ValueError("Unexpected change to package header size")
    shift = cursor = 0
    pairs = zip(expected["Exports"], actual["Exports"], strict=True)
    for old, new in sorted(pairs, key=lambda pair: pair[0]["SerialOffset"]):
        if (
            old["SerialOffset"]
            == old["SerialSize"]
            == new["SerialOffset"]
            == new["SerialSize"]
            == 0
        ):
            continue
        start, size = old["SerialOffset"] - header, old["SerialSize"]
        length = new["SerialSize"]
        if (
            new["SerialOffset"] != old["SerialOffset"] + shift
            or start < cursor
            or length < 0
            or start + size > len(before)
            or start + shift + length > len(after)
            or before[cursor:start] != after[cursor + shift : start + shift]
        ):
            raise ValueError(f"Unexpected export layout at {old['ObjectName']}")
        if old["ObjectName"] not in resized and (
            size != length
            or before[start : start + size] != after[start + shift : start + shift + length]
        ):
            raise ValueError(f"Unrelated export changed: {old['ObjectName']}")
        old.update(SerialOffset=new["SerialOffset"], SerialSize=length)
        shift += length - size
        cursor = start + size
    if before[cursor:] != after[cursor + shift :]:
        raise ValueError("Unexpected export trailer change")


def mapped_package(source, stage, path, editor, mappings, edit, item=None, *, expected=None):
    def convert(*args):
        subprocess.run([editor, *args, mappings], check=True, timeout=180)

    original = (source / path).with_suffix(".uasset")
    target = (stage / path).with_suffix(".uasset")
    header, data, _ = asset_bytes(original, expected=expected, item=item)
    document = decode(original, editor, mappings)
    if "/Game/" + path.relative_to("ReadyOrNot/Content").as_posix() not in document["NameMap"]:
        raise ValueError(f"Unexpected package identity: {path}")
    with TemporaryDirectory(dir=source) as folder:
        check = Path(folder) / original.name
        convert("fromjson", original.with_suffix(".json"), check)
        if check.read_bytes() != header or check.with_suffix(".uexp").read_bytes() != data:
            raise ValueError(f"{path}: mapping failed byte-exact round trip")
        count = edit(document)
        if not count and not (item and "classes" in item):
            serialized(item)
            return
        target.parent.mkdir(parents=True, exist_ok=True)
        input_json = check.with_suffix(".json")
        input_json.write_text(json.dumps(document, allow_nan=False), encoding="utf-8")
        convert("fromjson", input_json, target)
        companions(original, target)
        actual = decode(target, editor, mappings)
        target.with_suffix(".json").unlink()

        if item and "classes" in item:
            changed = {
                p["export"]
                for p in item["properties"]
                if "modification" in p and p["modification"] != "equivalent"
            }
            verify_layout(document, actual, changed, original, target)
        digest = semantic_hash(actual)
        if digest != semantic_hash(document) or not target.with_suffix(".uexp").is_file():
            raise ValueError(f"{path}: serialized properties differ from requested edits")
        serialized(item)
        if item and "classes" in item:
            item["document"] = digest
            for prop in item["properties"]:
                if "serialized" in prop:
                    prop["serialized"] = mapped_readback(actual, prop)


def action_fields(name, header, data, schema, considerations, omitted=None, indices=None):
    """Offsets cover only stored scalar floats without curves."""

    def require(valid):
        if not valid:
            raise ValueError(f"{name}: incompatible cooked action preset")

    def integer(offset):
        return struct.unpack_from("<i", header, offset)[0]

    magic = b"\xc1\x83\x2a\x9e"
    require(header[:4] == data[-4:] == magic and integer(4) == -8 and integer(28) == len(header))
    summary = 36 + integer(32)
    require(header[36 : summary - 1].decode() == "/Game/Blueprints/AI/ActionPresets/" + name)
    flags, count, cursor, *_, exports, table, imports, objects, end = struct.unpack_from(
        "<12I", header, summary
    )
    require(flags & 0x2000 and table + exports * 96 == end and objects + imports * 32 == table)
    names = []
    for _ in range(count):
        size = integer(cursor)
        require(size > 0)
        names.append(header[cursor + 4 : cursor + 3 + size].decode())
        cursor += size + 8
    require(cursor == objects)

    def imported(index):
        require(-imports <= index < 0)
        index = integer(objects + (-index - 1) * 32 + 20)
        require(0 <= index < len(names))
        return names[index]

    (root,) = (
        i for i in range(table, end, 96) if integer(i + 12) == 0 and names[integer(i + 16)] == name
    )
    require(imported(integer(root)) == "AIActionPresetData")
    size, offset = struct.unpack_from("<qq", header, root + 28)
    cursor = offset - len(header)
    stop = cursor + size
    require(0 <= cursor < stop <= len(data) - 4)

    def read(fmt):
        nonlocal cursor
        (value,) = struct.unpack_from("<" + fmt, data, cursor)
        cursor += struct.calcsize("<" + fmt)
        require(cursor <= stop)
        return value

    def fields(explicit=None):
        slots, masked, index = [], [], 0
        while True:
            fragment = read("H")
            index += fragment & 127
            for slot in range(index, index + (fragment >> 9)):
                slots.append(slot)
                if fragment & 128:
                    masked.append(slot)
            index += fragment >> 9
            if fragment & 256:
                break
        bits = len(masked)
        size = 0 if not bits else 1 if bits <= 8 else 2 if bits <= 16 else 4 * ((bits + 31) // 32)
        mask = sum(read("B") << (8 * i) for i in range(size))
        zero = {slot for i, slot in enumerate(masked) if mask & (1 << i)}
        if explicit is not None:
            explicit.update(slots)
        return [slot for slot in slots if slot not in zero]

    def array():
        length = read("i")
        require(0 <= length <= 256)
        return range(length)

    referenced = set()

    def reference():
        obj = read("i")
        require(obj not in referenced)
        referenced.add(obj)
        require(
            0 < obj <= exports and integer(table + (obj - 1) * 96 + 12) == (root - table) // 96 + 1
        )
        return imported(integer(table + (obj - 1) * 96))

    require(fields() == [0])
    explicit = set()
    slots = fields(explicit)
    require({0, 1, 7}.issubset(slots) and max(slots) <= 26)
    expected_type, custom, _, _ = schema
    require((2 in slots) == bool(custom))
    offsets, flags = {}, set()
    for slot in slots:
        if slot == 0:
            require(read("I") < count and read("I") == 0)
        elif slot == 1:
            require(read("B") == expected_type)
        elif slot == 2:
            require(imported(read("i")) == custom)
        elif slot in (4, 18, 24):
            length = read("i")
            require(0 <= length <= stop - cursor)
            cursor += length
        elif slot in (5, 6, 7, 8, 16, 22):
            if slot in (7, 16, 22):
                offsets[{7: "Weight", 16: "CommitTime", 22: "Cooldown"}[slot]] = cursor
            read("f")
        elif slot == 14:
            read("i")
        elif slot == 20:
            for _ in array():
                require(fields() == [0] and read("I") < count)
                read("I")
        elif slot == 25:
            for _ in array():
                for index in fields():
                    if index == 0:
                        reference()
                    elif index == 3:
                        read("f")
                    else:
                        require(index < 6 and read("B") <= 1)
        elif slot == 26:
            for index in array():
                props = fields()
                require(2 in props and max(props) == 2)
                offset = cursor
                if 0 in props:
                    read("f")
                if 1 in props:
                    read("B")
                kind = reference()
                if name == "AP_Cover_Precombat" and 0 in props:
                    offsets[f"consideration-{index}-{kind}"] = offset
                if 0 in props and kind in considerations:
                    require(kind not in offsets)
                    offsets[kind] = offset
                    if indices is not None:
                        indices[kind] = index
        else:
            flag = read("B")
            require(flag <= 1)
            if flag:
                flags.add(slot)
    require(cursor + 4 == stop and read("I") == 0)
    if omitted is not None:
        if "CommitTime" not in offsets:
            omitted["CommitTime"] = MISSING
        if "Cooldown" not in offsets:
            omitted["Cooldown"] = MISSING
        if 26 not in slots:
            omitted["Considerations"] = MISSING
        for key in considerations:
            if key not in offsets:
                omitted[key] = MISSING
    if omitted is not None:
        if "CommitTime" in offsets and not {15, 17} <= explicit:
            omitted["CommitTime"] = INHERITED
        if "Cooldown" in offsets and not {21, 23} <= explicit:
            omitted["Cooldown"] = INHERITED
    if not {15, 17} <= explicit or flags & {15, 17} or 18 in slots:
        offsets.pop("CommitTime", None)
    if not {21, 23} <= explicit or 21 not in flags or 23 in flags or 24 in slots:
        offsets.pop("Cooldown", None)
    return offsets
