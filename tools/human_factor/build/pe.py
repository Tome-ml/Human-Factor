from struct import unpack_from


class Image:
    def __init__(self, data):
        self.data = data
        if len(data) < 64 or data[:2] != b"MZ":
            raise ValueError("Expected Windows x64 DLL")
        pe = unpack_from("<I", data, 60)[0]
        if pe < 64 or pe + 24 > len(data):
            raise ValueError("Invalid PE header offset")
        signature, machine, count, size, flags = unpack_from("<4sHH12xHH", data, pe)
        if (
            signature != b"PE\0\0"
            or size < 128  # Export and import entries start after 112 bytes
            or pe + 24 + size + 40 * count > len(data)
            or machine != 0x8664
            or not flags & 0x2000
            or unpack_from("<H", data, pe + 24)[0] != 0x20B
        ):
            raise ValueError("Expected Windows x64 DLL")
        self.sections = [
            unpack_from("<IIII", data, pe + 24 + size + 40 * i + 8) for i in range(count)
        ]
        self.directory = pe + 24 + 112

    def offset(self, address):
        for _, start, size, file in self.sections:
            if start <= address < start + size:
                return file + address - start
        raise ValueError("Invalid PE address")

    def name(self, address):
        begin = self.offset(address)
        return self.data[begin : self.data.index(0, begin)].decode("ascii")

    def exports(self, *, ordinals=False):
        (address,) = unpack_from("<I", self.data, self.directory)
        base, size, count, table, names = unpack_from("<5I", self.data, self.offset(address) + 16)
        result = {self.name(n) for n in unpack_from(f"<{count}I", self.data, self.offset(names))}
        if ordinals:
            functions = unpack_from(f"<{size}I", self.data, self.offset(table))
            result.update(f"#{i}" for i, rva in enumerate(functions, base) if rva)
        return result

    def imports(self):
        (table,) = unpack_from("<I", self.data, self.directory + 8)
        pos = self.offset(table)
        while True:
            names, module, fallback = unpack_from("<I8xII", self.data, pos)
            if not module:
                return
            dll = self.name(module).lower()
            cursor = self.offset(names or fallback)
            functions = set()
            while key := unpack_from("<Q", self.data, cursor)[0]:
                functions.add(self.name(key + 2) if key < 2**63 else f"#{key & 65535}")
                cursor += 8
            yield dll, functions
            pos += 20


def verify(blob, ue=None):
    image = Image(blob)
    imports = {}
    for name, symbols in image.imports():
        imports.setdefault(name, set()).update(symbols)
    system = {
        "kernel32",
        "user32",
        "shell32",
        "oleaut32",
        "ntdll",
        "imm32",
        "psapi",
        "dbghelp",
        "gdi32",
        "d3d11",
        "d3dcompiler_47",
        "bcryptprimitives",
        "crypt32",
        "winhttp",
        "bcrypt",
        "advapi32",
        "ole32",
    }
    runtime = {
        "msvcp140",
        "msvcp140_atomic_wait",
        "msvcp140_codecvt_ids",
        "vcruntime140",
        "vcruntime140_1",
    }
    if ue is not None:
        if image.exports() != {"start_mod", "uninstall_mod"}:
            raise ValueError("Unexpected mod entry points")
        requested = imports.pop("ue4ss.dll", set())
        if not requested or requested - Image(ue).exports():
            raise ValueError("UE4SS ABI mismatch")
        for hook in ("register_on_lua_start", "register_on_lua_stop", "register_on_ue4ss_update"):
            if not any(hook in name for name in requested):
                raise ValueError(f"Missing callback {hook}")
    allowed = {name + ".dll" for name in system | runtime}
    for name in imports:
        if not name.startswith("api-ms-win-") and name not in allowed:
            raise ValueError(f"Unexpected DLL dependency {name}")
    return sorted(imports)


def validate_mod(data, ue, development=False):
    imports = verify(data, ue)
    frame = b"HFDevelopmentFrame" if development else b"HFFrame"
    if not all(
        key in data for key in (frame, b"HFSubmit", b"HFWork", b"HFCombatLayout", b"HFSettings")
    ):
        raise ValueError("Missing in-process callbacks")
    if (
        (b"HFDevelopmentFrame" in data) != development
        or (b"HFHealth" in data) != development
        or any(
            key in data
            for key in (b"register_keydown_event", b"RegisterKeyBind", b"semblance-shadow.txt")
        )
    ):
        raise ValueError("Mismatched mod configuration")
    if not development and any(
        key in data
        for key in (
            b"human-factor.jsonl",
            b"health.json",
            b"learnedAt=",
            b"stressResponse=",
            b"recent{}=",
            b"pendingCount=",
            b"experiences=",
            b"frameCost=",
        )
    ):
        raise ValueError("Development output in production mod")
    return imports


if __name__ == "__main__":
    import sys
    from pathlib import Path

    deps = validate_mod(
        Path(sys.argv[1]).read_bytes(), Path(sys.argv[2]).read_bytes(), sys.argv[3] == "1"
    )
    print("Validated x64 UE4SS imports and dependencies", ", ".join(deps))
