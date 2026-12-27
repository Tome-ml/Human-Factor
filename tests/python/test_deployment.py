import ast
import json
import shutil
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import semblance

from human_factor.assets.package import verified_package
from human_factor.assets.presets import inventory
from human_factor.assets.verification import fingerprint, summary
from human_factor.build import release
from human_factor.deployment import distribution, install
from human_factor.resources import DATA, MOD, ROOT, RUNTIME, builder_sources, runtime_sources


class Deployment(unittest.TestCase):
    def test_semblance_boundary(self):
        for path in ROOT.rglob("*.py"):
            for node in ast.walk(ast.parse(path.read_bytes())):
                if isinstance(node, ast.ImportFrom) and not node.level:
                    modules = [node.module]
                    if node.module == "semblance":
                        for item in node.names:
                            self.assertIn(item.name, semblance.__all__, path)
                elif isinstance(node, ast.Import):
                    modules = [alias.name for alias in node.names]
                else:
                    continue
                for name in modules:
                    self.assertFalse(name.startswith("semblance."), path)

    def test_manifest(self):
        audit = {}
        self.assertTrue(inventory(audit))
        self.assertEqual(len(audit["presets"]), 91)
        sources = runtime_sources()
        self.assertEqual(sources["human_factor/data/psychology.py"], DATA / "psychology.py")
        self.assertEqual(builder_sources()["data/overrides.py"], DATA / "overrides.py")
        self.assertIn("human_factor/analysis/validation/session.py", sources)
        self.assertTrue(all(path.is_file() for path in sources.values()))
        self.assertEqual(
            set(RUNTIME),
            {"enabled.txt"}
            | {p.relative_to(MOD).as_posix() for p in (MOD / "Scripts").rglob("*.lua")},
        )

    def package_fixture(self, build):
        root = Path(self.enterContext(TemporaryDirectory()))
        vanilla, package = root / "vanilla", root / "mod"
        vanilla.touch()
        package.touch()
        audit = dict(
            schema=1,
            status="Verified",
            inspect=False,
            target=155543,
            build=build,
            sha256=fingerprint(package),
            assets=[],
            source=dict(name=vanilla.name, size=0, mtime=vanilla.stat().st_mtime_ns),
        )
        return vanilla, package, root / "receipt", audit

    def test_ini_receipt_cannot_include_an_unreviewed_asset(self):
        from human_factor.data.missions import SCENARIOS

        from human_factor.assets.configuration import CONFIG
        from human_factor.assets.verification import APPLIED

        vanilla, package, receipt, audit = self.package_fixture("ini-only")
        prop = dict(
            path="global.value",
            status=APPLIED,
            required=True,
            requested=1,
            serialized=1,
            readback=1,
        )
        configs = [
            dict(
                level=level,
                path=(CONFIG / (level + "Difficulty.ini")).as_posix(),
                sections={k: v.key for k, v in SCENARIOS.items()},
                missingModes=[],
                properties=[prop],
            )
            for level in ("Casual", "Standard", "Hard")
        ]
        audit["configs"] = configs
        audit["files"] = {group["path"]: audit["sha256"] for group in configs}
        audit["summary"] = summary(audit)
        receipt.write_text(json.dumps(audit))
        verified_package(receipt, package, vanilla, False)
        audit["files"]["arbitrary.uasset"] = fingerprint(package)
        receipt.write_text(json.dumps(audit))
        with self.assertRaisesRegex(ValueError, "Unexpected packaged files"):
            verified_package(receipt, package, vanilla, False)

    def test_full_receipt_requires_cooked_coverage(self):
        vanilla, package, receipt, audit = self.package_fixture("full")
        audit["configs"] = [dict(level=x, properties=[]) for x in ("Casual", "Standard", "Hard")]
        inventory(audit)
        audit["summary"] = summary(audit)
        receipt.write_text(json.dumps(audit), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "Incomplete cooked coverage"):
            verified_package(receipt, package, vanilla, False)

    def test_pack_preserves_existing_receipts(self):
        from human_factor.assets import builder

        root = Path(self.enterContext(TemporaryDirectory()))
        output = root / "notes.pak"
        for inspect, suffix in ((False, ".json"), (True, ".inspect.json")):
            receipt = output.with_suffix(suffix)
            receipt.write_bytes(b"original")
            with self.assertRaises(FileExistsError):
                builder.build(None, root / "missing", output, inspect=inspect)
            self.assertEqual(receipt.read_bytes(), b"original")
        failed = root / "other.failed.json"
        failed.write_bytes(b"original")
        with self.assertRaisesRegex(FileNotFoundError, "vanilla archive"):
            builder.build(None, root / "missing", root / "other.pak")
        self.assertEqual(failed.read_bytes(), b"original")

    def test_transfer_preserves_late_target_changes(self):
        target = Path(self.enterContext(TemporaryDirectory())) / "enabled.txt"
        target.write_bytes(b"original")
        previous = fingerprint(target)
        target.write_bytes(b"external")
        with self.assertRaises(FileExistsError):
            install.transfer(b"", target, replace=False)
        with self.assertRaisesRegex(ValueError, "changed during transfer"):
            install.transfer(b"new", target, previous=previous)
        self.assertEqual(target.read_bytes(), b"external")

    def test_failed_install_keeps_a_late_file_even_if_its_digest_matches(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        game, backup = root / "game", root / "backup"
        paks = game / "Content/Paks"
        paks.mkdir(parents=True)
        old, package = paks / "HumanFactor-old.pak", paks / install.PACKAGE
        old.write_bytes(b"old")
        transfer = install.transfer

        def collide(source, target, *args, **kwargs):
            if target == package:
                target.write_bytes(b"new")
            return transfer(source, target, *args, **kwargs)

        with (
            patch.object(install, "transfer", collide),
            self.assertRaisesRegex(ValueError, "Unexpected change"),
        ):
            install.commit(game, backup, "native", {old: None, package: b"new"}, None)
        self.assertEqual(package.read_bytes(), b"new")
        self.assertEqual(old.read_bytes(), b"old")
        self.assertTrue((backup / "restore.json").is_file())
        package.rename(root / "external")
        install.rollback(game, backup)
        self.assertFalse(backup.exists())

    def test_rollback_preflights_all_targets_and_preserves_untracked_files(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        game, backup = root / "game", root / "backup"
        mod = game / "Binaries/Win64/ue4ss/Mods/human-factor"
        paks = game / "Content/Paks"
        paks.mkdir(parents=True)
        vanilla, old = paks / "pakchunk0-Windows.pak", paks / "HumanFactor-old.pak"
        vanilla.write_bytes(b"game")
        old.write_bytes(b"old")
        package = root / "candidate"
        package.write_bytes(b"new")
        install.install(game, package, mod, [old], backup, True, native_only=True)
        manifest = backup / "restore.json"
        record = json.loads(manifest.read_text())
        for item in (
            [str(vanilla.relative_to(game)), None, fingerprint(vanilla)],
            record["changes"][0],
        ):
            changes = [*record["changes"], item]
            manifest.write_text(json.dumps(record | {"changes": changes}))
            with self.assertRaises(ValueError):
                install.rollback(game, backup)
            self.assertEqual(vanilla.read_bytes(), b"game")
            self.assertFalse(old.exists())
        manifest.write_text(json.dumps(record))
        extra = backup / "unrelated"
        extra.touch()
        with self.assertRaises(ValueError):
            install.rollback(game, backup)
        extra.unlink()
        saved = backup / old.relative_to(game)
        old.write_bytes(b"old")
        saved.write_bytes(b"unrelated")
        with self.assertRaisesRegex(ValueError, "Rollback copy changed"):
            install.rollback(game, backup)
        self.assertEqual(saved.read_bytes(), b"unrelated")
        saved.write_bytes(b"old")
        old.unlink()
        with (
            patch.object(install, "transfer"),
            self.assertRaisesRegex(ValueError, "Restored file differs"),
        ):
            install.rollback(game, backup)
        self.assertEqual(saved.read_bytes(), b"old")
        install.rollback(game, backup)
        self.assertEqual(old.read_bytes(), b"old")
        self.assertFalse(backup.exists())

    def test_strict_override_check_requires_inspection(self):
        paks = Path(self.enterContext(TemporaryDirectory()))
        (paks / "pakchunk0-Windows.pak").touch()
        install.check_overrides(None, paks, [], ["settings.ini"], strict=True)
        (paks / "Other.PAK").touch()
        with self.assertRaisesRegex(ValueError, "without repak"):
            install.check_overrides(None, paks, [], ["settings.ini"], strict=True)

    def test_development_link(self):
        game = Path(self.enterContext(TemporaryDirectory())).resolve()
        checkout = game / "code with spaces"
        adapter = checkout / "mod"
        shutil.copytree(MOD, adapter)
        marker = checkout / "pyproject.toml"
        marker.write_text("original")
        link = game / "Mods/human-factor"
        link.parent.mkdir()
        install.link_directory(link, checkout)
        with patch.object(install, "MOD", adapter):
            with self.assertRaisesRegex(ValueError, "Legacy"):
                install.adapter_mode(game, link)
            with (
                patch.object(install, "link_directory", side_effect=OSError("interrupted")),
                self.assertRaises(OSError),
            ):
                install.junction(game, link)
            self.assertEqual(link.resolve(), checkout)
            install.junction(game, link)
            install.junction(game, link)
            self.assertEqual(link.resolve(), adapter)
            self.assertEqual(install.adapter_mode(game, link), "development")
            install.unlink_directory(link)
            link.mkdir()
            with self.assertRaises(ValueError):
                install.junction(game, link)
            self.assertEqual(marker.read_text(), "original")
            self.assertTrue((adapter / "Scripts/main.lua").is_file())

    def test_distribution_transaction(self):
        root = Path(self.enterContext(TemporaryDirectory(prefix="HF transaction "))).resolve()
        game, home = root / "game", root / "home"
        paks, mods = game / distribution.PAKS, game / distribution.MODS
        (paks / "~mods").mkdir(parents=True)
        (mods / "Other").mkdir(parents=True)
        other = mods / "Other/enabled.txt"
        other.write_bytes(b"preserve")
        previous = paks / "~mods/pakchunk99-HumanFactor-Continuity_P.pak"
        previous.write_bytes(b"previous")
        package = root / "staged.pak"
        package.write_bytes(b"fixture")
        receipt = root / "receipt.json"
        files = dict.fromkeys(release.FILES, b"fixture")
        files[release.MOD + "dlls/main.dll"] = b"HFSubmit HFWork"
        files[release.MOD + "Scripts/main.lua"] = b"HFSubmit"
        files[release.MOD + "enabled.txt"] = b""
        receipt.write_text(json.dumps(dict(files=release.file_hashes(files))))
        link = mods / "human-factor"
        adapter = root / "code/mod"
        adapter.mkdir(parents=True)
        marker = adapter / "original"
        marker.write_bytes(b"source")
        install.link_directory(link, adapter)
        proxy = game / distribution.WIN / "dwmapi.dll"
        proxy.write_bytes(b"different")
        with (
            patch.object(distribution, "HOME", home),
            patch.object(distribution, "MOD", adapter),
            patch.object(install, "MOD", adapter),
            patch.object(distribution, "running", return_value=False) as alive,
        ):

            def deploy():
                distribution.deploy(game, files, receipt, None, package, {})

            def verify():
                return distribution.inspect(
                    game, release.file_hashes(files), None, package, {}, verify=True
                )

            with self.assertRaisesRegex(ValueError, "verified receipt"):
                distribution.deploy(
                    game, files | {release.PAK: b"changed"}, receipt, None, package, {}
                )
            with self.assertRaisesRegex(ValueError, "loader"):
                deploy()
            proxy.unlink()
            alive.return_value = True
            with self.assertRaisesRegex(ValueError, "Close"):
                deploy()
            alive.return_value = False
            transfer = install.transfer

            def fail(source, target, expected=None, **kwargs):
                if target == proxy:
                    raise OSError("simulated failure")
                return transfer(source, target, expected, **kwargs)

            with (
                patch.object(install, "transfer", fail),
                self.assertRaisesRegex(OSError, "simulated"),
            ):
                deploy()
            self.assertEqual(link.resolve(), adapter)
            self.assertEqual(previous.read_bytes(), b"previous")
            settings = proxy.parent / "ue4ss/UE4SS-settings.ini"
            settings.write_bytes(b"stock")
            with patch.object(distribution, "STOCK_SETTINGS", {fingerprint(settings)}):
                deploy()
            self.assertTrue(verify())
            installed = home / "rollback/installed.json"
            installed.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "Rollback receipt changed"):
                distribution.restore(game)
            self.assertEqual(installed.read_bytes(), b"changed")
            installed.write_bytes(receipt.read_bytes())
            marker_file = mods / "HumanFactor/enabled.txt"
            for data in (b"modified", None):
                if data is None:
                    marker_file.unlink()
                else:
                    marker_file.write_bytes(data)
                with self.assertRaises(ValueError):
                    verify()
            marker_file.write_bytes(b"")
            extra = mods / "HumanFactor/Scripts/foreign.lua"
            extra.write_bytes(b"unmanaged")
            with self.assertRaisesRegex(ValueError, "Unrecognized"):
                deploy()
            self.assertEqual(extra.read_bytes(), b"unmanaged")
            extra.unlink()
            self.assertFalse(link.exists())
            self.assertFalse(previous.exists())
            runtime = proxy.parent / "ue4ss/UE4SS.dll"
            runtime.unlink()
            settings.unlink()
            with self.assertRaisesRegex(ValueError, "Orphaned"):
                verify()
            flat = proxy.with_name("UE4SS.dll")
            flat.write_bytes(files[release.UE + "UE4SS.dll"])
            deploy()
            self.assertFalse(flat.exists())
            self.assertTrue(runtime.exists())
            distribution.restore(game)
            self.assertTrue(flat.exists())
            flat.rename(runtime)
            files[release.MOD + "dlls/main.dll"] += b"upgrade"
            receipt.write_text(json.dumps(dict(files=release.file_hashes(files))))
            deploy()
            distribution.restore(game)
            self.assertEqual((mods / "HumanFactor/dlls/main.dll").read_bytes(), b"HFSubmit HFWork")
            distribution.restore(game)
            self.assertEqual(settings.read_bytes(), b"stock")
            settings.unlink()
            self.assertEqual(previous.read_bytes(), b"previous")
            self.assertEqual(link.resolve(), adapter)
            self.assertEqual(other.read_bytes(), b"preserve")
            self.assertEqual(marker.read_bytes(), b"source")
            install.unlink_directory(link)
            previous.unlink()
            with self.assertRaisesRegex(ValueError, "not installed"):
                verify()
            legacy = {
                release.MOD + name: name.encode()
                for name in ("Semblance-NOTICE", "Semblance-LICENSE", "Runtime-NOTICE")
            }
            files.update(legacy)
            receipt.write_text(json.dumps(dict(files=release.file_hashes(files))))
            with patch.object(release, "FILES", set(files)):
                deploy()
            for name in legacy:
                del files[name]
            receipt.write_text(json.dumps(dict(files=release.file_hashes(files))))
            edited = mods / "HumanFactor/Runtime-NOTICE"
            edited.write_bytes(b"edited")
            with self.assertRaisesRegex(ValueError, "Previous installation changed"):
                deploy()
            self.assertEqual(edited.read_bytes(), b"edited")
            edited.write_bytes(legacy[release.MOD + edited.name])
            deploy()
            for name in legacy:
                self.assertFalse((mods / "HumanFactor" / Path(name).name).exists())
            self.assertTrue(verify())
            distribution.restore(game)
            for name, data in legacy.items():
                self.assertEqual((mods / "HumanFactor" / Path(name).name).read_bytes(), data)
            distribution.restore(game)
            with self.assertRaisesRegex(ValueError, "not installed"):
                verify()
