import sys
import tarfile
import tomllib
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from human_factor.build.acquire import REVISION, RUNTIME, download, fetch, write_changed

LICENSES = {
    "juliettef/IconFontCppHeaders/210b5a399a64270674560d633638952d1e8d804d/licence.txt": "8a0e8338ba1d9359adbbfe5ffb70d6423b169192d146dae12410adaff15aa67a",
    "icedland/iced/v1.21.0/LICENSE.txt": "93a47598376fd3f276b631e75149340087153c6ff1635a53c5790249e9124e2d",
    "stephenberry/glaze/v6.4.0/LICENSE": "5d49e66411a0807a7c8d6b911b9a26b59e940c71aebe561a3ad8b0b80ac4b7b6",
    "glfw/glfw/3.3.9/LICENSE.md": "149704059b5d0bf551637e50042dd4de9c2cae921021f6636298911e3a5f9462",
    "ocornut/imgui/v1.92.1/LICENSE.txt": "c80c5789748d955c4a650562baa0d750494e2c7128c2ca66aaebe2e3c4e198bf",
    "UE4SS-RE/ImGuiColorTextEdit/v1.2.0/LICENSE": "7d8a940bdfabdc84091e8d597811784f21eb453b1eba157597ac319f59ec2b19",
    "zyantific/zydis/v4.1.1/LICENSE": "e5e99718209e94baaf3e9cbf6f64aa3329c9e73c63b1ab47e10f29d81974e6f3",
    "stevemk14ebr/PolyHook_2_0/298d56210b9d9e66cde8f96481d6053925c6ae15/LICENSE": "c0dc0c2a852d986cd736c8bc12f45bf7062179fd84bce5154cfacf1cca228aec",
    "MolecularMatters/raw_pdb/8c6a7146393c83d27fa101e8bc8017f2a7f151df/LICENSE": "c44b526e4d03c1a7cbf6418e0183a62c7b57714dd7ee55204e1e35b146246634",
    "zyantific/zycore-c/0b2432ced0884fd152b471d97ecf0258ff4d859f/LICENSE": "7991ec4481a82c51d196f7440fda34c578aab51f8b9c7023935c6e03b57638bd",
    "asmjit/asmjit/a3199e8857792cd10b7589ff5d58343d2c9008ea/LICENSE.md": "8fc74133788bc8a7aa94168e9913a2d0b0e3f0a6064a0e72a0f1206d5ce9189e",
    "asmjit/asmtk/3bce8a48aa895e6d639501d1f1105ab5fe007753/LICENSE.md": "d79e47f50caf8dc61c7ea920e364b09a34d303862b4d4752f06789623ef7c1b7",
    "dav1dde/glad/v0.1.36/LICENSE": "3d6e8bb9a06887b182a1da966937678b69fb8faeacf05dbf058cec8d0e4dc872",
}


def runtime_prefix(cache):
    # Standalone builds embed UEHelpers and use UE4SS headers
    with zipfile.ZipFile(download(cache, RUNTIME)) as loader:
        ue = loader.read("ue4ss/LICENSE").decode()
    with zipfile.ZipFile(download(cache, "fmt.zip")) as archive:
        fmt = archive.read("fmt-11.2.0/LICENSE").decode()
    return "\n\n".join(
        [
            "Human Factor uses the MIT License (LICENSE). "
            "These licenses do not cover Ready or Not content.",
            "UE4SS 4.0.0 (including UEHelpers with Human Factor world lookup)\n" + ue,
            "nlohmann/json 3.12.0\n" + download(cache, "json-license").read_text(encoding="utf-8"),
            "fmt 11.2.0\n" + fmt,
            "Human Factor statically links Semblance (Copyright 2026 Tome.ml) under Apache-2.0.\n",
        ]
    ).encode()


def notices(cache):
    with zipfile.ZipFile(download(cache, "sdk.zip")) as source:

        def read(name):
            return source.read(f"RE-UE4SS-{REVISION}/{name}").decode()

        crates = tomllib.loads(read("deps/first/patternsleuth_bind/Cargo.lock"))["package"]
        khr = read("deps/third/glad/include/KHR/khrplatform.h").split("/*", 1)[1].split("*/", 1)[0]
        lua = (
            read("deps/first/LuaRaw/include/lua.h")
            .rsplit("/*", 1)[1]
            .split("*/", 1)[0]
            .strip("*\n")
        )
        usmap = read("UE4SS/src/USMapGenerator/LICENSE")
        apache = read("UE4SS/include/fonts/LICENSE_Droid.txt")
        ofl = read("UE4SS/include/fonts/LICENSE_Roboto.txt")
    items = [
        "UE4SS 4.0.0 and its dwmapi proxy (Copyright (C) 2023) use the bundled ue4ss/LICENSE.\n"
        "UE4SS dependencies retain their own terms.",
        "Lua 5.4.7\n" + lua,
        "Khronos headers\n" + khr,
        "USMapGenerator\n" + usmap,
        "Apache License 2.0\n"
        "patternsleuth and patternsleuth_scanner by trumank (https://github.com/trumank/patternsleuth)\n"
        "Roboto 2.137, Copyright 2011 Google Inc. All Rights Reserved.\nDroid\n" + apache,
        "SIL Open Font License 1.1\n"
        "Font Awesome Free 5.15.4 Solid by Dave Gandy, Copyright (c) Font Awesome (https://fontawesome.com)\n"
        "Roboto Mono, Copyright 2015 The Roboto Mono Project Authors (https://github.com/googlefonts/robotomono)\n"
        + ofl,
    ]
    for path, sha in LICENSES.items():
        file = fetch(
            cache, "notice-" + path.split("/")[1], "https://raw.githubusercontent.com/" + path, sha
        )
        items.append(path + "\n" + file.read_text(encoding="utf-8"))

    def crate(package):
        name = package["name"]
        if "checksum" not in package:
            return ""
        key = name + "-" + package["version"]
        url = f"https://static.crates.io/crates/{name}/{key}.crate"
        file = fetch(cache, key + ".crate", url, package["checksum"])
        with tarfile.open(file) as src:
            manifest = tomllib.loads(src.extractfile(key + "/Cargo.toml").read().decode())[
                "package"
            ]
            texts = [
                src.extractfile(member).read().decode()
                for member in src
                if member.isfile()
                and Path(member.name)
                .name.upper()
                .startswith(("LICENSE", "COPYING", "NOTICE", "UNLICENSE"))
            ]
            license_id = manifest.get("license", "see package terms")
            if not texts and name != "iced-x86":
                raise ValueError(f"Missing notice for {key} ({license_id})")
            return "\n".join([key, license_id, *texts])

    with ThreadPoolExecutor(4) as workers:
        items.extend(workers.map(crate, crates))
    return "\n\n".join(items).encode()


if __name__ == "__main__":
    cache, license_path, output = map(Path, sys.argv[1:])
    write_changed(output, runtime_prefix(cache) + license_path.read_bytes().replace(b"\r\n", b"\n"))
