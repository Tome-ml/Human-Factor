import argparse
import hashlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tarfile
import unittest
import venv
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from email import message_from_bytes
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

if __name__ == "__main__" and "--wheels" in sys.argv:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))

from human_factor.data.overrides import MAPPED

from human_factor.assets import blueprints
from human_factor.assets.verification import fingerprint
from human_factor.build import acquire, artifacts, pe, release
from human_factor.build import compile as build
from human_factor.build.acquire import ROOT, inspect_semblance, pin, project
from human_factor.deployment import distribution
from human_factor.resources import MOD

SHA = "a" * 40
REPO = "Tome-ml/Human-Factor"
ARCHIVE_BASE = f"Human-Factor-{project()['project']['version']}-windows-x64"
PLAYER_ARCHIVE = f"HumanFactor-{project()['project']['version']}"
SOURCE = acquire.Source(Path("external source"), acquire.pin()["sha256"])
RUN = dict(
    id=10,
    path=artifacts.WORKFLOW,
    event="push",
    status="completed",
    conclusion="success",
    head_sha=SHA,
    head_branch="main",
    repository=dict(full_name=REPO, id=1),
    head_repository=dict(full_name=REPO, id=1),
)
ITEM = dict(
    id=20,
    workflow_run=dict(
        id=10, head_sha=SHA, head_branch="main", repository_id=1, head_repository_id=1
    ),
    name=ARCHIVE_BASE.lower() + "-production",
    expired=False,
    expires_at="2099-01-01T00:00:00Z",
    size_in_bytes=1,
    digest="sha256:" + "b" * 64,
)


class Fixture(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory(prefix="HF é "))).resolve()
        self.enterContext(patch.dict(os.environ, HF_REPOSITORY=REPO))


class ReleaseNotes(Fixture):
    def setUp(self):
        super().setUp()
        self.enterContext(patch.object(build, "ROOT", self.root))
        self.git = build.git
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "test@example.invalid")
        self.commit("Add an earlier feature")
        self.git("-c", "tag.gpgSign=false", "tag", "v0.1.10")
        self.previous = dict(
            tag_name="v0.1.10",
            target_commitish=self.git("rev-parse", "HEAD"),
            draft=False,
            prerelease=False,
        )

    def commit(self, subject):
        self.git("commit", "-q", "--no-gpg-sign", "--allow-empty", "-m", subject)

    def generate(self, pages, *, check=True):
        env = dict(os.environ, GITHUB_REPOSITORY=REPO, GITHUB_SHA=self.git("rev-parse", "HEAD"))
        return subprocess.run(
            [sys.executable, "-I", ROOT / ".github/release_notes.py", "v0.2.0"],
            cwd=self.root,
            input=json.dumps(pages),
            capture_output=True,
            encoding="utf-8",
            env=env,
            check=check,
        )

    def test_notes_since_latest_published_version(self):
        self.commit("Add menu settings")
        self.git("switch", "-qc", "topic")
        self.commit("Add implementation detail")
        side = self.git("rev-parse", "HEAD")
        self.git("-c", "tag.gpgSign=false", "tag", "v0.1.11")
        self.git("switch", "-q", "main")
        title = "Merge pull request #2 from topic\n\nFix focus"
        self.git("merge", "--no-gpg-sign", "--no-ff", "-qm", title, "topic")
        self.commit("Fix focus (#2)")
        self.commit("Update UE4SS\n\nResearch: Require opt-in\nBREAKING CHANGE: Remove old API")
        self.commit("Remove old API")
        self.commit("Prepare Human Factor 0.2.0")
        pages = [
            [
                self.previous | dict(tag_name="v0.1.9"),
                self.previous | dict(tag_name="v0.1.11", draft=True),
                self.previous | dict(tag_name="v0.2.0-rc1", prerelease=True),
            ],
            [self.previous],
        ]
        self.assertEqual(
            self.generate(pages).stdout.strip(),
            "## Added\n- Add menu settings\n\n## Changed\n- Update UE4SS\n\n"
            "## Fixed\n- Fix focus\n\n## Research\n- Require opt-in\n\n"
            "## Breaking Changes\n- Remove old API",
        )
        unrelated = self.previous | dict(tag_name="v0.1.11", target_commitish=side)
        self.assertIn("first-parent history", self.generate([[unrelated]], check=False).stderr)

    def test_release_notes_preserve_unicode(self):
        self.commit("Add Options → Human Factor")
        self.assertEqual(
            self.generate([[self.previous]]).stdout.strip(),
            "## Added\n- Add Options → Human Factor",
        )

    def test_reviewed_notes_cover_only_the_verified_range_through_the_review(self):
        self.commit("Add internal instrumentation")
        self.commit("Prepare Human Factor 0.2.0\n\nRelease notes v0.1.9..v0.2.0\n\n## Added\n- Old")
        pages = [[self.previous]]
        self.assertEqual(
            self.generate(pages).stdout.strip(), "## Added\n- Add internal instrumentation"
        )
        body = "## Added\n- Choose Red & Blue roles.\n\n## Upgrade\n- Keep your settings."
        self.commit(f"Prepare Human Factor 0.2.0\n\nRelease notes v0.1.10..v0.2.0\n\n{body}")
        expected = "## Added\n- Choose Red &amp; Blue roles\n\n## Upgrade\n- Keep your settings"
        self.assertEqual(self.generate(pages).stdout.strip(), expected)
        invalid = self.previous | dict(target_commitish=SHA)
        self.assertIn("published revision", self.generate([[invalid]], check=False).stderr)
        self.commit("Fix order cancellation")
        self.assertEqual(
            self.generate(pages).stdout.strip(),
            expected.replace("## Upgrade", "## Fixed\n- Fix order cancellation\n\n## Upgrade"),
        )

    def test_review_trims_only_bullet_endings(self):
        body = "## Upgrade\n- Update from 0.1.10. Keep your settings.\n- Use version 0.2.0"
        self.commit(f"Prepare Human Factor 0.2.0\n\nRelease notes v0.1.10..v0.2.0\n\n{body}")
        self.assertEqual(
            self.generate([[self.previous]]).stdout.strip(),
            "## Upgrade\n- Update from 0.1.10. Keep your settings\n- Use version 0.2.0",
        )

    def test_incomplete_review_cannot_erase_release_notes(self):
        for text in ("## Fixed", "## Fixed\n- .", "## Unknown\n- Change", "- No heading"):
            self.commit(f"Prepare Human Factor 0.2.0\n\nRelease notes v0.1.10..v0.2.0\n\n{text}")
            result = self.generate([[self.previous]], check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("bullets" if text == "## Fixed" else "Invalid bullet", result.stderr)
        body = "## Fixed\n- Preserve queued orders."
        self.commit(f"Prepare Human Factor 0.2.0\n\nRelease notes v0.1.10..v0.2.0\n\n{body}")
        self.assertEqual(
            self.generate([[self.previous]]).stdout.strip(), "## Fixed\n- Preserve queued orders"
        )

    def test_history_boundaries(self):
        self.assertEqual(self.generate([[]]).stdout.strip(), "## Added\n- Add an earlier feature")
        self.commit("Bump version to 0.2.0")
        self.assertEqual(
            self.generate([[self.previous]]).stdout.strip(),
            f"[Full comparison](https://github.com/{REPO}/compare/v0.1.10...v0.2.0)",
        )
        self.assertIn(
            "published revision",
            self.generate([[self.previous | dict(target_commitish=SHA)]], check=False).stderr,
        )
        self.assertIn(
            "must be newer",
            self.generate([[self.previous | dict(tag_name="v0.2.1")]], check=False).stderr,
        )


class BuildWorkflow(Fixture):
    def test_release_uses_notes_and_verifies_the_zip(self):
        workflow = (ROOT / artifacts.WORKFLOW).read_text(encoding="utf-8")
        publish = workflow.split("\n  release:\n", 1)[1]
        self.assertIn("- *checkout", publish)
        self.assertIn('.github/release_notes.py" "$tag"', publish)
        self.assertIn('-f name="$tag" -f body="$notes"', publish)
        self.assertIn("sha256sum -c -", publish)
        self.assertIn(".assets[0].digest == $hash", publish)
        self.assertIn(".assets[0].size == $size", publish)
        self.assertIn("select(.tag_name == $tag and .draft) | .id", publish)
        self.assertIn('.author.login == "github-actions[bot]"', publish)
        self.assertIn('.assets[0].uploader.login == "github-actions[bot]"', publish)
        self.assertIn('"$state" == published && "$tag_sha" == "$GITHUB_SHA"', publish)
        self.assertIn('if ! gh api -X PATCH "$repo/releases/$id" -F draft=false', publish)
        self.assertTrue(publish.rstrip().endswith("exit 1"))

    def test_generated_file_survives_failed_replacement(self):
        target = self.root / "receipt.json"
        acquire.write_changed(target, b"old")
        with patch.object(Path, "replace", side_effect=OSError):
            acquire.write_changed(target, b"old")
            with self.assertRaises(OSError):
                acquire.write_changed(target, b"new")
        self.assertEqual(target.read_bytes(), b"old")

    def test_sdk_extraction_keeps_lua_build_inputs(self):
        path = self.root / "sdk.zip"
        needed = {
            "cmake/modules/IDEVisibility.cmake",
            "deps/first/LuaRaw/CMakeLists.txt",
            "deps/first/LuaRaw/src/lua.c",
            "UE4SS/include/GUI/GUITab.hpp",
        }
        with zipfile.ZipFile(path, "w") as archive:
            for name in needed | {"deps/first/CMakeLists.txt", "deps/first/example/Cargo.lock"}:
                archive.writestr("sdk/" + name, b"input")
        acquire.extract_inputs(path, self.root)
        sdk = self.root / "sdk"
        extracted = {p.relative_to(sdk).as_posix() for p in sdk.rglob("*") if p.is_file()}
        self.assertEqual(extracted, needed)

    def test_standalone_checkout(self):
        self.assertEqual(build.ROOT, Path(__file__).resolve().parents[2])
        self.assertEqual(build.DIST, build.ROOT / "dist")
        self.assertEqual(artifacts.bundle.SCRIPTS, MOD / "Scripts")
        if not os.environ.get("HF_SOURCE_ROOT"):
            self.assertEqual(MOD, build.ROOT / "mod")
        self.enterContext(patch.object(build, "ROOT", self.root))
        subprocess.run(["git", "init", "-q", self.root], check=True)
        (self.root / ".gitignore").write_bytes((acquire.ROOT / ".gitignore").read_bytes())
        (self.root / "pyproject.toml").write_bytes((acquire.ROOT / "pyproject.toml").read_bytes())
        for name in (
            "review.json",
            "private.pak",
            "test.usmap",
            "session.json",
            "first-build.log",
            "cursor.json",
            "health.tmp",
            "build.ninja",
            ".env.local",
            "mod.zip.sha256",
            "dependencies/sdk/CMakeLists.txt",
            "ReadyOrNot/Config/DefaultGame.ini",
        ):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"local")
        self.assertEqual(
            build.git("ls-files", "--others", "--exclude-standard").splitlines(),
            [".gitignore", "pyproject.toml"],
        )
        native = self.root / "src/runtime.cpp"
        native.parent.mkdir()
        native.write_bytes(b"initial")
        build.git("add", ".")
        build.git(
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--no-gpg-sign",
            "-qm",
            "fixture",
        )
        sha, clean = build.checkout()
        self.assertIsNone(clean)
        for name in ("dist", "out", "build"):
            (self.root / name).mkdir()
            (self.root / name / "cache").write_bytes(b"ignored")
        self.assertEqual(build.checkout(), (sha, None))
        native.write_bytes(b"changed")
        changed = build.checkout()[1]
        self.assertIsNotNone(changed)
        build.git("add", "src")
        self.assertEqual(build.checkout()[1], changed)
        new = self.root / "tools/human_factor/build/extra.py"
        new.parent.mkdir(parents=True)
        new.write_bytes(b"new")
        self.assertNotEqual(build.checkout()[1], changed)
        new.unlink()
        native.unlink()
        self.assertNotIn(build.checkout()[1], (None, changed))
        with patch.object(build, "ROOT", native.parent), self.assertRaises(ValueError):
            build.checkout()

    def test_unversioned_sources_always_compile_locally(self):
        (self.root / "pyproject.toml").touch()
        source = self.root / "src/mod.cpp"
        source.parent.mkdir()
        source.write_text("first")
        with patch.object(build, "ROOT", self.root):
            sha, digest = build.checkout()
            self.assertIsNone(sha)
            source.write_text("changed")
            self.assertNotEqual(build.checkout()[1], digest)
        with self.assertRaises(ValueError):
            artifacts.identity(sha, "production")
        with (
            patch.object(build, "cmake", side_effect=ValueError("local compile")),
            patch.object(artifacts, "download_runtime") as download,
            self.assertRaisesRegex(ValueError, "local compile"),
        ):
            build.runtime(build.arguments([]), sha, digest, "production", self.root, SOURCE)
        download.assert_not_called()

    def prepared_source(self):
        root = self.root / "prepared input"
        version = acquire.pin()["version"]
        inputs = {
            "pyproject.toml": (
                f'[project]\nname="tome-ml-semblance"\nversion = "{version}"\n'
                'license="Apache-2.0"\nlicense-files=["LICENSE"]'
            ),
            "CMakeLists.txt": f"project(Semblance VERSION {version} LANGUAGES CXX)",
            "MANIFEST.in": "include DESIGN.md\ninclude tests/python/test_*.py\n",
            "DESIGN.md": "design\n",
            "native/include/semblance/semblance.hpp": "header\n",
            "native/src/adaptation.cpp": "adaptation\n",
            "native/src/agent.cpp": "agent\n",
            "native/src/character.cpp": "character\n",
            "native/src/decisions.cpp": "decisions\n",
            "native/src/internal.hpp": "internal\n",
            "native/src/learning.cpp": "learning\n",
            "native/src/outcomes.cpp": "outcomes\n",
            "native/src/physiology.cpp": "physiology\n",
            "native/src/random.cpp": "random\n",
            "native/src/restore.cpp": "restore\n",
            "native/src/serialization.hpp": "serialization\n",
            "native/src/social.cpp": "social\n",
            "native/src/state.cpp": "state\n",
            "src/semblance/__init__.py": "reference\n",
            "src/semblance/_native_agent.py": "native agent\n",
            "src/semblance/_validation.py": "validation\n",
            "src/semblance/agent.py": "agent\n",
            "src/semblance/character.py": "character\n",
            "src/semblance/py.typed": "",
            "src/semblance/ranking.py": "ranking\n",
            "src/semblance/learning/__init__.py": "learning\n",
            "src/semblance/learning/_native.py": "native learning\n",
            "src/semblance/learning/expectations.py": "expectations\n",
            "src/semblance/learning/outcomes.py": "outcomes\n",
            "src/semblance/learning/preferences.py": "preferences\n",
            "LICENSE": "a",
            "README.md": "c",
        }
        for name, text in inputs.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(text.encode())
        return root, inputs

    def test_dependency_pin(self):
        version = pin()["version"]
        self.assertIn(
            f"find_package(Semblance {version} EXACT CONFIG REQUIRED)",
            (ROOT / "CMakeLists.txt").read_text(),
        )
        study = json.loads((ROOT / "data/research.json").read_text())["version"]
        self.assertEqual(study["semblance"], version)
        self.assertEqual(study["mod"], project()["project"]["version"])
        self.assertIn("tome-ml-semblance==" + version, project()["project"]["dependencies"])
        for change in (
            dict(repository="fork/Semblance"),
            dict(revision="main"),
            dict(revision="a" * 12),
            dict(sha256=""),
        ):
            with (
                patch.dict(pin(), change),
                self.assertRaisesRegex(ValueError, "commit and source SHA-256"),
            ):
                pin()

    def test_sdk_version_from_metadata(self):
        root, _ = self.prepared_source()
        cmake = root / "CMakeLists.txt"
        project_line = "project(Semblance VERSION ${CMAKE_MATCH_1} LANGUAGES CXX)"
        cmake.write_text(project_line)
        with self.assertRaisesRegex(ValueError, "Semblance"):
            acquire.inspect_semblance(root)
        cmake.write_text(
            'file(STRINGS pyproject.toml package_version REGEX "^version = ")\n'
            'if(NOT package_version MATCHES "^version = \\"([0-9.]+)\\"$")\nendif()\n'
            + project_line
        )
        acquire.inspect_semblance(root)
        metadata = root / "pyproject.toml"
        original = metadata.read_text()
        metadata.write_text(original.replace("version = ", "version="))
        with self.assertRaisesRegex(ValueError, "Semblance"):
            acquire.inspect_semblance(root)
        metadata.write_text(original.replace(pin()["version"], "0.9.1"))
        with self.assertRaisesRegex(ValueError, "Semblance"):
            acquire.inspect_semblance(root)

    def test_dependency_content(self):
        root, inputs = self.prepared_source()
        original = acquire.inspect_semblance(root)
        records = (
            name.encode() + b"\0" + hashlib.sha256(text.encode()).digest()
            for name, text in sorted(inputs.items())
        )
        self.assertEqual(original.sha256, hashlib.sha256(b"".join(records)).hexdigest())
        with patch.dict(acquire.pin(), sha256=original.sha256):
            self.assertTrue(original.pinned)
            cache = root / "src/semblance/__pycache__"
            cache.mkdir()
            (cache / "ignored.pyc").write_bytes(b"cache")
            metadata = root / "src/tome_ml_semblance.egg-info"
            metadata.mkdir()
            (metadata / "PKG-INFO").write_bytes(b"generated")
            (root / "src/semblance/__init__.py").write_bytes(b"reference\r\n")
            self.assertEqual(acquire.inspect_semblance(root), original)
            for name in inputs.keys() - {"pyproject.toml", "CMakeLists.txt"}:
                (root / name).unlink()
                with self.subTest(missing=name), self.assertRaisesRegex(ValueError, "Semblance"):
                    acquire.inspect_semblance(root)
                (root / name).write_bytes(b"modified")
                changed = acquire.inspect_semblance(root)
                self.assertFalse(changed.pinned)
                self.assertNotEqual(
                    artifacts.identity(SHA, "production", changed),
                    artifacts.identity(SHA, "production"),
                )
                (root / name).write_bytes(inputs[name].encode())
            (root / "native/src.cpp").write_bytes(b"new input")
            self.assertFalse(acquire.inspect_semblance(root).pinned)
        (root / "setup.py").touch()
        with self.assertRaisesRegex(ValueError, "Unexpected Semblance build input"):
            acquire.inspect_semblance(root)
        (root / "setup.py").unlink()
        (root / "CMakeLists.txt").write_bytes(b"project(Semblance VERSION 0.3.0)")
        with self.assertRaisesRegex(ValueError, "Semblance"):
            acquire.inspect_semblance(root)

    def test_external_cache_is_pinned_and_never_overwritten(self):
        root, inputs = self.prepared_source()
        digest = acquire.inspect_semblance(root).sha256
        cache = self.root / "external cache"
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w:gz") as tar:
            prefix = tarfile.TarInfo(f"Semblance-{pin()['revision']}/")
            prefix.type = tarfile.DIRTYPE
            tar.addfile(prefix)
            for name in inputs:
                tar.add(root / name, prefix.name + name)
            tar.add(root / "README.md", prefix.name + "evaluation/excluded")
            tar.add(root / "README.md", prefix.name + "other/excluded")
        archive.seek(0)
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            acquire.extract_semblance(archive, self.root / "wrong digest")
        archive.seek(0)
        with patch.dict(pin(), revision=SHA), self.assertRaisesRegex(ValueError, "revision"):
            acquire.extract_semblance(archive, self.root / "wrong revision")
        archive.seek(0)
        with (
            patch.dict(acquire.pin(), sha256=digest),
            patch.object(acquire.urllib.request, "urlopen", return_value=archive) as download,
        ):
            path = acquire.fetch_semblance(cache, cache=True)
            self.assertEqual(acquire.fetch_semblance(cache, cache=True), path)
            self.assertFalse((path / "evaluation").exists())
            self.assertFalse((path / "other").exists())
            self.assertTrue(acquire.inspect_semblance(path).pinned)
            license_file = path / "LICENSE"
            license_file.write_bytes(b"local edits")
            with self.assertRaisesRegex(ValueError, "overwrite"):
                acquire.fetch_semblance(cache, cache=True)
            self.assertEqual(license_file.read_bytes(), b"local edits")
            with self.assertRaisesRegex(ValueError, "outside"):
                acquire.fetch_semblance(acquire.ROOT / "build/forbidden")
            download.assert_called_once_with(
                f"https://codeload.github.com/Tome-ml/Semblance/tar.gz/{pin()['revision']}",
                timeout=180,
            )

    def test_unsafe_dependency_archive_entries_are_rejected(self):
        prefix = f"Semblance-{pin()['revision']}/"
        for name, kind in (
            ("../outside", tarfile.REGTYPE),
            ("native/src/agent.cpp", tarfile.SYMTYPE),
            ("src/semblance/agent.py", tarfile.LNKTYPE),
        ):
            with self.subTest(name=name), io.BytesIO() as archive, TemporaryDirectory() as tmp:
                with tarfile.open(fileobj=archive, mode="w:gz") as tar:
                    root = tarfile.TarInfo(prefix)
                    root.type = tarfile.DIRTYPE
                    tar.addfile(root)
                    entry = tarfile.TarInfo(prefix + name)
                    entry.type = kind
                    tar.addfile(entry)
                archive.seek(0)
                with self.assertRaisesRegex(ValueError, "Unexpected archive path"):
                    acquire.extract_semblance(archive, Path(tmp) / "source")

    def test_wrong_python_reference_is_rejected(self):
        root, _ = self.prepared_source()
        with patch("importlib.util.find_spec") as spec:
            spec.return_value.origin = str(self.root / "wrong package/__init__.py")
            with self.assertRaisesRegex(ValueError, "same Semblance"):
                acquire.local_semblance(root)
            spec.return_value.origin = str(root / "src/semblance/__init__.py")
            self.assertEqual(acquire.local_semblance(root), acquire.inspect_semblance(root))

    def test_verify_rejects_different_dependency_before_game_access(self):
        record = dict(sourceChanges=None, runtime=artifacts.identity(SHA, "production"))
        (self.root / "private.json").write_text(json.dumps(record))
        changed = acquire.Source(SOURCE.root, "1" * 64)
        with (
            patch.object(build, "WORK", self.root),
            patch.object(build, "HOME", self.root),
            patch.object(build, "checkout", return_value=(SHA, None)),
            patch.dict(os.environ, SEMBLANCE_ROOT=str(self.root)),
            patch.object(acquire, "local_semblance", return_value=changed),
            patch.object(build, "check_game") as game,
        ):
            with self.assertRaisesRegex(ValueError, "Distribution does not match"):
                build.build(build.arguments(["--verify"]), self.root)
            with self.assertRaisesRegex(ValueError, "pinned Semblance"):
                build.build(build.arguments(["--review", "review.json"]), self.root)
        game.assert_not_called()

    def test_research_build_is_explicit_and_separate(self):
        workflow = (ROOT / artifacts.WORKFLOW).read_text(encoding="utf-8")
        self.assertIn("human_factor.build.release --build native/production-research\n", workflow)
        self.assertFalse(build.arguments([]).research)
        self.assertTrue(build.arguments(["--verify", "--research"]).research)
        with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
            build.arguments(["--research", "--development"])
        with patch.object(release, "compile_project") as compile_project:
            for enabled in (True, False):
                folder = release.compile_runtime(self.root, self.root, self.root, research=enabled)
                self.assertEqual(folder.name, "production-research" if enabled else "production")
                flag = "ON" if enabled else "OFF"
                self.assertIn(f"-DHF_RESEARCH_APPROVED={flag}", compile_project.call_args.args)
            with self.assertRaises(ValueError):
                release.compile_runtime(self.root, self.root, self.root, True, research=True)

        (self.root / "CMakeCache.txt").write_text(
            "HF_CACHE:PATH=cache\nHF_DEVELOPMENT:BOOL=OFF\nHF_RESEARCH_APPROVED:BOOL=OFF\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(ValueError, "research-enabled"):
            release.release(self.root, self.root)

    def test_review_required(self):
        self.assertEqual(release.distribution_name(False, None), ARCHIVE_BASE + "-private")
        self.assertEqual(release.distribution_name(True, None), ARCHIVE_BASE + "-development")
        self.assertEqual(release.distribution_name(False, True), PLAYER_ARCHIVE)
        with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
            build.arguments(["--development", "--review", "unused"])
        invalid = dict(
            build=155543,
            gameArchiveSha256=build.ARCHIVE,
            notices=" ",
            ue4ssSha256=release.INPUTS[release.RUNTIME][1],
            redistributionApproved=True,
        )
        for bad in (
            {},
            dict(build=0),
            dict(gameArchiveSha256="another"),
            dict(ue4ssSha256="another"),
            dict(redistributionApproved=1),
            dict(notices=None),
        ):
            record = invalid | (dict(notices="fixture") if bad else {}) | bad
            with (
                patch.object(Path, "read_text", return_value=json.dumps(record)),
                self.assertRaises(ValueError),
            ):
                release.approval(self.root / "unused")

    def test_pak_only_uses_the_mod_files_without_a_game(self):
        repak = self.root / "repak.exe"
        with (
            patch.object(build, "DIST", self.root),
            patch.object(build.builder, "pack", return_value=b"mod") as pack,
            patch.object(build, "check_game") as game,
        ):
            build.prepare_pak(build.arguments(["--pakonly", "--repak", str(repak)]))
        game.assert_not_called()
        self.assertEqual(pack.call_args.args[:2], (repak, ROOT / "pak"))
        self.assertEqual((self.root / build.PACKAGE).read_bytes(), b"mod")

    def test_pak_rejects_missing_and_unexpected_files(self):
        source = shutil.copytree(ROOT / "pak", self.root / "pak")
        extra = source / "extra.ini"
        extra.write_bytes(b"extra")
        with self.assertRaisesRegex(ValueError, "extra.ini"):
            build.builder.pack_mod(None, source)
        extra.unlink()
        next(source.rglob("*.uexp")).unlink()
        with self.assertRaisesRegex(ValueError, "uexp"):
            build.builder.pack_mod(None, source)

    def test_archive_guard_and_sidecar(self):
        files = dict.fromkeys(release.FILES, b"synthetic")
        files[release.MOD + "enabled.txt"] = b""
        for name in ("HumanFactor.zip", ARCHIVE_BASE + ".zip", PLAYER_ARCHIVE + ".zip"):
            public = self.root / name
            with self.assertRaisesRegex(ValueError, "redistribution review"):
                release.archive(public, files)
            self.assertFalse(public.exists())
        private = self.root / (ARCHIVE_BASE + "-private.zip")
        with self.assertRaisesRegex(ValueError, "Incomplete release"):
            release.archive(private, files | {release.MOD + "enabled.txt": b"unexpected"})
        digest = release.archive(private, files)
        self.assertEqual(release.archive(private, files), digest)
        private.with_suffix(".zip.sha256").write_text(f"{digest}  other.zip")
        with self.assertRaisesRegex(ValueError, "checksum"):
            release.verify_checksum(private, digest)


class RuntimeArtifacts(Fixture):
    def test_build_requires_one_cache_path(self):
        cache = self.root / "CMakeCache.txt"
        for settings in ("", "HF_CACHE:PATH=", "HF_CACHE:PATH=a\nHF_CACHE:PATH=b"):
            cache.write_text(settings)
            with self.assertRaisesRegex(ValueError, "HF_CACHE"):
                release.build_settings(self.root)
        cache.write_text("HF_CACHE:PATH=cache=1\nHF_WORK:PATH=custom")
        path, settings = release.build_settings(self.root)
        self.assertEqual(path, Path("cache=1"))
        self.assertEqual(release.cmake_value(settings, "HF_WORK:PATH"), "custom")

    def test_selection(self):
        def select(run=RUN, items=None):
            responses = [dict(workflow_runs=[run])]
            if items is not None:
                responses.append(dict(artifacts=items))
            with patch.object(artifacts, "api", side_effect=responses):
                return artifacts.select(SHA, "production")

        for bad in (
            dict(event="pull_request"),
            dict(head_branch="feature"),
            dict(head_sha="b" * 40),
            dict(conclusion="failure"),
            dict(path="another.yml"),
            dict(head_repository={}),
            dict(status="in_progress"),
            dict(repository=dict(full_name="fork/human-factor")),
            dict(repository=dict(full_name=REPO, id=1), head_repository=dict(full_name=REPO, id=2)),
        ):
            with self.assertRaises(artifacts.Unavailable):
                select(RUN | bad)
        for items in (
            [],
            [ITEM | dict(expired=True)],
            [ITEM | dict(expires_at="2001-01-01T00:00:00Z")],
            [ITEM | dict(name=ARCHIVE_BASE.lower() + "-development")],
        ):
            with self.assertRaises(artifacts.Unavailable):
                select(items=items)
        for event in ("push", "workflow_dispatch"):
            self.assertEqual(select(RUN | dict(event=event), [ITEM]), ITEM)
        for items in (
            [ITEM, ITEM],
            [ITEM | dict(digest=None)],
            [ITEM | dict(size_in_bytes=0)],
            [ITEM | dict(workflow_run=None)],
            [ITEM | dict(workflow_run=dict(id=99))],
        ):
            with self.assertRaises(ValueError):
                select(items=items)

    def test_malformed_runtime_is_an_integrity_error(self):
        # The import entry needs all 128 header bytes
        header = bytearray(216)
        header[:2] = b"MZ"
        struct.pack_into("<I4sHH12xHHH", header, 60, 64, b"PE\0\0", 0x8664, 0, 127, 0x2000, 0x20B)
        with self.assertRaisesRegex(ValueError, "DLL"):
            pe.Image(header)
        for data in (b"", b"MZ", b"0" * 200, b"MZ" + bytes(62), b"MZ" + bytes(58) + b"\xff" * 4):
            with self.subTest(size=len(data)), self.assertRaisesRegex(ValueError, "DLL|PE header"):
                artifacts.validate_mod(data, b"unused")

    def test_artifact_integrity(self):
        loader = self.root / "loader.zip"
        with zipfile.ZipFile(loader, "w") as z:
            z.writestr("ue4ss/UE4SS.dll", b"fixture loader")
        self.enterContext(patch.object(artifacts, "download", return_value=loader))
        validate = self.enterContext(patch.object(artifacts, "validate_mod"))
        licenses = self.enterContext(patch.object(artifacts, "validate_licenses"))
        path = self.root / "actions.zip"
        files = {
            "Scripts/main.lua": b"\x1bLua\x54 HFSubmit HFFrame HFWork HFCombatLayout HFShotConeScale RegisterCustomProperty"
            b" HFSettings W_Options_UE5_C StaticConstructObject"
            b" MainMenuActor_C W_MainMenu_V3_C W_StandardModal Help improve AI behavior"
            b" Accept All Save Preferences View Research Notice consent 1 %d %d %d"
            b" Common/W_Popup_Base RichTextStyles/TutorialTextStyle.TutorialTextStyle"
            b" FindPathToLocationSynchronously bRecalculatePathOnBlocked"
            b" MoveToLocation NavigationRaycast GetCurrentPath redTeam blueTeam"
            b" SWAT command hooks GiveCollectEvidenceCommand GiveRestrainCommand"
            b" GiveReportTargetCommand adminVerified survey idle "
            b" AddMovementInput K2_ProjectPointToNavigation SphereTraceSingle"
            b" GiveOpenDoorCommand BaseActivity:SetLocation",
            "dlls/main.dll": b"fixture",
            **dict.fromkeys(release.LICENSES, b"fixture"),
            "enabled.txt": b"",
        }
        data = dict(
            artifacts.identity(SHA, "production"),
            compiler="MSVC",
            cmake="3.24",
            generator="VS",
            sha256=release.file_hashes(files),
        )

        def archive(contents, meta):
            with zipfile.ZipFile(path, "w") as z:
                for key, value in contents.items():
                    z.writestr(key, value)
                z.writestr("manifest.json", json.dumps(meta))
            return ITEM | dict(
                size_in_bytes=path.stat().st_size, digest="sha256:" + fingerprint(path)
            )

        target = self.root / "mod"
        item = archive(files, data)
        self.assertEqual(artifacts.unpack(path, item, SHA, "production", target), data)
        validate.assert_called_once_with(b"fixture", b"fixture loader", False)
        licenses.assert_called_once_with(files, self.root)
        for marker in (
            b"MainMenuActor_C",
            b"W_MainMenu_V3_C",
            b"W_StandardModal",
            b"Common/W_Popup_Base",
            b"RichTextStyles/TutorialTextStyle.TutorialTextStyle",
            b"Help improve AI behavior",
            b"Accept All",
            b"Save Preferences",
            b"View Research Notice",
            b"consent 1 %d %d %d",
        ):
            with self.subTest(marker=marker), self.assertRaisesRegex(ValueError, "Missing native"):
                artifacts.bundle.check(files["Scripts/main.lua"].replace(marker, b""))
        for marker in (
            b"ui/cinematic",
            b"ui/technical",
            b"INTERVENTIONS",
            b"EVENT LOG",
            b"pendingCount",
            b"combatSample",
            b"RECENT EXPERIENCE",
            b"UPDATED ESTIMATE",
            b"MODEL SCORES",
            b"Rajdhani/rajdhani.rajdhani",
            b"recentA",
            b"stressResponse",
            b"learnedAt",
            b"meanPollMs",
            b"roundTripGameMs",
            b"frameReceived",
            b"adminEligible",
            b"trialSeq",
            b"specialty",
        ):
            with self.subTest(marker=marker), self.assertRaisesRegex(ValueError, "Development"):
                artifacts.bundle.check(files["Scripts/main.lua"] + marker)
        licenses.side_effect = ValueError("Invalid runtime license")
        with self.assertRaisesRegex(ValueError, "runtime license"):
            artifacts.unpack(path, item, SHA, "production", target)
        licenses.side_effect = None
        missing = files | {
            "Scripts/main.lua": files["Scripts/main.lua"].replace(b"MoveToLocation", b"")
        }
        with self.assertRaisesRegex(ValueError, "Missing native Lua bindings"):
            artifacts.unpack(
                path,
                archive(missing, data | dict(sha256=release.file_hashes(missing))),
                SHA,
                "production",
                target,
            )
        with self.assertRaises(ValueError):
            artifacts.unpack(path, ITEM, SHA, "production", target)
        for change in (
            dict(license="Apache-2.0"),
            dict(semblanceLicense="MIT"),
            dict(repository="fork/Human-Factor"),
            dict(project="Other"),
            dict(distribution="other"),
            dict(commit="d" * 40),
            dict(configuration="development"),
            dict(architecture="arm64"),
            dict(ue4ssRevision="untrusted"),
            dict(sha256={}),
            dict(semblance={}),
            dict(semblance=data["semblance"] | dict(repository="fork/model")),
            dict(semblance=data["semblance"] | dict(sha256="different")),
        ):
            with self.assertRaises(ValueError):
                artifacts.unpack(path, archive(files, data | change), SHA, "production", target)
        for changed in (files | {"../other": b"x"}, files | {"dlls/main.dll": b"changed"}, {}):
            with self.assertRaises(ValueError):
                artifacts.unpack(path, archive(changed, data), SHA, "production", target)


class LocalBuild(Fixture):
    def test_combat_defaults_match_native_difficulty_inputs(self):
        from human_factor.assets.configuration import CONFIG, encounter_settings, settings

        inputs = {
            "Casual": (0.6, 1.3, 1.3, 0.4, 0.5, 0.045, 0.08),
            "Standard": (0.2, 0.5, 0.6, 0.1, 0.5, 0.04, 0),
            "Hard": (0.2, 0.25, 0.4, 0.05, 0.1, 0.035, 0),
        }
        fields = (
            "SuspectSightStimulusReactionTime",
            "SuspectAlertReactionTimeMultiplier",
            "SuspectSuspiciousReactionTimeMultiplier",
            "SuspectRequiredTimeSpentOnTarget",
            "SuspectTimeWithWeaponUpBeforeFiring",
            "SuspectAccuracyLostPerMeterSecond",
            "SuspectAccuracyLostPerTenMetersToTarget",
        )
        previous = None
        for level, values in inputs.items():
            path = ROOT / "pak" / CONFIG / f"{level}Difficulty.ini"
            sections = path.read_text(encoding="utf-8").split("[Global]")[1].split("\n[")
            shipped = settings(sections[0])
            native = dict(zip(fields, values, strict=True))
            native.update(
                SightDetectionAccuracy=1,
                LOSConeDegrees=0.12,
                SuspectEngagementTimeResetOnLOSLossTime=1,
                SuspectTrackLastKnownPositionTime=90,
                SwatTrackLastKnownPositionTime=5,
                SwatAccuracyLostPerMeterSecond=0.25 if level == "Casual" else 0.1,
                SwatAccuracy=3.5 if level == "Standard" else 3.2,
                SwatSightStimulusReactionTime=0.1,
                PerpetualCoverFireTime=60,
                GunShotForgetTime=30,
                SuspectRifleSemiAutoFireRateMultiplierEnd=1,
                SuspectSMGSemiAutoFireRateMultiplierEnd=1,
                SuspectLMGSemiAutoFireRateMultiplierEnd=1,
            )
            defaults = shipped | {k.casefold(): [str(v)] for k, v in native.items()}
            plan = {}
            encounter_settings(defaults, defaults, None, (), None, plan, [])
            for name in native:
                key = name.casefold()
                self.assertEqual(plan[key], shipped[key], (level, name))
            self.assertEqual(
                float(shipped["swatrequiredtimespentontarget"][0]),
                0.03 if level == "Casual" else 0.05,
            )
            self.assertLess(float(shipped["swattracklastknownpositiontime"][0]), 5)
            self.assertLess(
                float(shipped["swataccuracylostpermetersecond"][0]),
                native["SwatAccuracyLostPerMeterSecond"],
            )
            for section in sections:
                current = shipped | settings(section)
                sight, alert, suspicious, acquire, raise_time, movement, loss = (
                    float(current[k.casefold()][0]) for k in fields
                )
                self.assertTrue(0 < sight * alert < sight * suspicious < sight)
                self.assertTrue(0 < acquire < 1 and 0 < raise_time < 1)
                self.assertGreater(movement, values[5])
                self.assertGreater(loss, 0)
                memory = float(current["suspecttracklastknownpositiontime"][0])
                self.assertTrue(0 < float(current["perpetualcoverfiretime"][0]) < memory < 15)
                self.assertLess(float(current["gunshotforgettime"][0]), memory)
            reaction = float(shipped[fields[0].lower()][0]) * float(shipped[fields[1].lower()][0])
            if previous:
                self.assertLess(reaction, previous)
            previous = reaction
            self.assertEqual(float(shipped["gunshothearingrange"][0]), 2000)

    def test_interrupted_configuration_is_replaced_then_reused(self):
        (self.root / "CMakeCache.txt").touch()
        (self.root / "configure.json").write_bytes(b"[")
        with patch.object(release, "run") as run:
            release.compile_project(self.root, self.root, testing=False)
            release.compile_project(self.root, self.root, testing=False)
        commands = [call.args[1] for call in run.call_args_list]
        self.assertEqual(commands, ["-S", "--build", "--build"])

    def test_reused_dependency_still_checks_each_import(self):
        system = self.root / "System32"
        system.mkdir()
        (system / "shared.dll").touch()
        with (
            patch.dict(os.environ, SystemRoot=str(self.root)),
            patch.object(distribution, "Image") as image,
        ):
            image.return_value.imports.side_effect = [
                [("shared.dll", {"first"})],
                [("shared.dll", {"missing"})],
            ]
            image.return_value.exports.return_value = {"first"}
            with self.assertRaisesRegex(ValueError, "shared.dll for second.dll"):
                distribution.dependencies(self.root, {"first.dll": b"1", "second.dll": b"2"})
            image.return_value.exports.assert_called_once_with(ordinals=True)

    def test_arguments_and_fallback(self):
        for argv in (
            "--launch",
            "--clean --verify",
            "--rollback --install",
            "--pakonly --development",
            "--pakonly --review review.json --install",
            "--verify --analyze",
            "--preferences",
        ):
            with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
                build.arguments(argv.split())
        args = build.arguments(["--development", "--install", "--launch"])
        local = build.arguments(["--development", "--local", "--install", "--launch"])
        self.assertTrue(local.development and local.local and local.install and local.launch)
        with (
            patch.object(build, "cmake"),
            patch.object(release, "compile_sdk") as sdk,
            patch.object(release, "compile_runtime", return_value=self.root) as compile,
            patch.object(artifacts, "manifest"),
            patch.object(artifacts, "download_runtime") as download,
            patch.object(
                build,
                "git",
                side_effect=lambda *a: "origin" if len(a) == 1 else f"https://github.com/{REPO}",
            ),
        ):
            build.runtime(args, SHA, "changed", "development", self.root, SOURCE)
            work = sdk.call_args.args[1]
            modified = acquire.Source(SOURCE.root, "0" * 64)
            build.runtime(args, SHA, None, "development", self.root, modified)
            self.assertNotEqual(work, sdk.call_args.args[1])
            with patch.dict(os.environ, HF_REPOSITORY=""):
                build.runtime(args, SHA, None, "development", self.root, SOURCE)
            with patch.object(
                build, "git", side_effect=["origin", "https://github.com/fork/human-factor"]
            ):
                build.runtime(args, SHA, None, "development", self.root, SOURCE)
            build.runtime(local, SHA, None, "development", self.root, SOURCE)
            build.runtime(build.arguments(["--clean"]), SHA, None, "production", self.root, SOURCE)
            download.assert_not_called()
            self.assertEqual(compile.call_count, 6)
            self.assertEqual(
                build.runtime(args, SHA, None, "development", self.root, SOURCE),
                (self.root, download.return_value),
            )
            download.assert_called_once_with(SHA, "development", build.CACHE, self.root / "mod")
            download.reset_mock()
            download.side_effect = artifacts.Unavailable("expired")
            build.runtime(args, SHA, None, "development", self.root, SOURCE)
            download.assert_called_once()
            download.side_effect = ValueError("integrity failure")
            with self.assertRaisesRegex(ValueError, "integrity failure"):
                build.runtime(args, SHA, None, "development", self.root, SOURCE)
            self.assertEqual(compile.call_count, 7)

    def test_asset_cache_and_blueprint_pin(self):
        inputs = dict(tools={"python": "3.12", "editorSha256": "abc"}, mappings="xyz")
        audit = dict(inputs, build="full", options=[], strength=1)
        with patch.object(build, "verified_package", return_value=audit) as verify:
            self.assertEqual(build.cached_assets(self.root, None, inputs), audit)
            self.assertTrue(verify.call_args.kwargs["private"])
            build.cached_assets(self.root, None, inputs, private=False)
            self.assertFalse(verify.call_args.kwargs["private"])
            for change in (
                dict(mappings="abc"),
                dict(tools={}),
                dict(build="ini-only"),
                dict(options=["player"]),
            ):
                verify.return_value = audit | change
                with self.assertRaises(ValueError):
                    build.cached_assets(self.root, None, inputs)
        name = next(iter(MAPPED))
        with self.assertRaisesRegex(ValueError, "unrecognized Blueprint"):
            blueprints.tune_exports({}, name, 1, audit={"input": "changed"})

    def test_clean_retains_only_intact_mappings(self):
        args = build.arguments(["--clean"])
        folder = self.root / build.ARCHIVE
        folder.mkdir()
        file = folder / (hashlib.sha256(b"metadata").hexdigest() + ".usmap")
        file.write_bytes(b"metadata")
        with (
            patch.object(build, "CACHE", self.root),
            patch.dict(os.environ, LOCALAPPDATA=str(self.root)),
        ):
            self.assertEqual(build.mapping(args, self.root, None, (), self.root), file)
            file.write_bytes(b"corrupt")
            with self.assertRaisesRegex(ValueError, "No verified mapping"):
                build.mapping(build.arguments(["--verify"]), self.root, None, (), self.root)

    def test_missing_tool_and_launch_diagnostics(self):
        with self.assertRaisesRegex(ValueError, "CMake"):
            build.cmake(self.root / "absent.exe")
        log = self.root / distribution.WIN / "ue4ss/UE4SS.log"
        log.parent.mkdir(parents=True)
        marker = (
            "UE4SS - v4.0.0 - Git SHA #30afe5ff\n[Human Factor] Native bindings initialized\n"
            "[Human Factor] Semblance adaptive frame received"
        )
        log.write_text(marker)
        with (
            patch.dict(os.environ, LOCALAPPDATA=str(self.root)),
            patch.object(distribution, "HOME", self.root),
            patch.object(os, "startfile", create=True) as steam,
            patch.object(distribution, "running", side_effect=[False, True, False, False, True]),
            patch.object(distribution.time, "sleep"),
        ):
            with self.assertRaisesRegex(ValueError, "exited"):
                distribution.launch(self.root, False)
            steam.side_effect = lambda url: log.write_text(marker + "\n" + marker)
            distribution.launch(self.root, False)
            steam.assert_called_with("steam://rungameid/1144200")


class RecordingWorkflow(Fixture):
    def test_live_listener_uses_no_replay_seed(self):
        from human_factor.cli import main

        path = self.root / "human-factor.jsonl"
        with patch("human_factor.reference.engine.run", autospec=True) as run:
            main(["listen", str(path), "--adaptive"])
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0], path)
        self.assertTrue(run.call_args.kwargs["adaptive_start"])
        self.assertNotIn("seed", run.call_args.kwargs)

    def test_latest_native_session(self):
        folder = self.root / "Development"
        folder.mkdir()
        with (folder / "human-factor.jsonl").open("w") as trace:
            for session in ("1-2-3", "4-5-6"):
                for seq, event in enumerate(("character", "shadowTick"), 1):
                    trace.write(
                        json.dumps(
                            dict(
                                event=event,
                                session=session,
                                seq=seq,
                                gameSeconds=seq,
                                id=1,
                                role="civilian",
                                eligibleIds=[1],
                                stages={"1": "alert"},
                                diagnostic={"1": {}} if seq == 2 else None,
                            )
                        )
                        + "\n"
                    )
        with (
            patch.object(distribution, "HOME", self.root),
            patch.object(distribution, "running", return_value=False),
        ):
            distribution.analyze()
        result = json.loads((folder / "analysis.json").read_bytes())
        self.assertEqual(result["session"], "4-5-6")
        self.assertEqual(result["recorded"]["actorTicks"], 1)
        self.assertIsNone(result["recorded"]["modelObservations"])
        self.assertEqual(result["offline"]["actorTicks"], 1)
        self.assertFalse(result["live"])
        trace = folder / "human-factor.jsonl"
        with trace.open("ab") as writer:
            writer.write(b'{"session":"7-8-9","seq":1,')
            writer.flush()
            before = trace.read_bytes()
            with (
                patch.object(distribution, "HOME", self.root),
                patch.object(distribution, "running", return_value=True),
            ):
                distribution.analyze()
                snapshot = json.loads((folder / "analysis.json").read_bytes())
                self.assertEqual((snapshot["session"], snapshot["lastSeq"]), ("4-5-6", 2))
                self.assertTrue(snapshot["live"])
                self.assertEqual(trace.read_bytes(), before)
                writer.write(b'"event":"snapshot","gameSeconds":0}\n')
                writer.flush()
                self.assertEqual(distribution.analyze(), 2)
                self.assertEqual(
                    json.loads((folder / "analysis.json").read_bytes())["session"], "7-8-9"
                )

    def test_crash_after_registration(self):
        folder = self.root / "Tome.ml/HumanFactor/Development"
        folder.mkdir(parents=True)
        path = self.root / "ReadyOrNot/Saved/Crashes/test/CrashContext.runtime-xml"
        path.parent.mkdir(parents=True)
        path.write_text(
            "<FGenericCrashContext><RuntimeProperties><GameName>UE-ReadyOrNot</GameName>"
            "<CrashType>Crash</CrashType><ProcessId>12</ProcessId><SecondsSinceStart>80</SecondsSinceStart>"
            "<ErrorMessage>EXCEPTION_ACCESS_VIOLATION at private-location</ErrorMessage>"
            "</RuntimeProperties></FGenericCrashContext>"
        )
        end = int(path.stat().st_mtime)
        health = dict(
            started=end - 80,
            updated=end - 1,
            session="1-1-1",
            transitions=[],
            stages={"poll": dict(last=end - 1, count=1, ms=1)},
        )
        actor = dict(
            session="1-1-1",
            event="character",
            seq=1,
            gameSeconds=1,
            id=1,
            role="suspect",
            stage="calm",
        )
        tick = dict(
            session="1-1-1",
            event="shadowTick",
            seq=2,
            gameSeconds=2,
            mode="adaptive",
            diagnostic={"1": {"proposal": "1 sensitive 0.00000000 0.00000000"}},
        )
        trace = folder / "human-factor.jsonl"
        trace.write_text(json.dumps(actor) + "\n")
        output = io.StringIO()
        with (
            patch.object(distribution, "HOME", folder.parent),
            patch.object(distribution, "running", return_value=False),
            redirect_stdout(output),
        ):
            self.assertEqual(distribution.analyze(), 2)
            self.assertTrue(output.getvalue().startswith("SESSION INVALID"))
            self.assertNotIn("PSYCHOLOGY", output.getvalue())
            (folder / "health.json").write_text(json.dumps(health))
            self.assertEqual(distribution.analyze(), 2)
            report = json.loads((folder / "analysis.json").read_bytes())
            self.assertEqual(report["crash"]["exception"], "EXCEPTION_ACCESS_VIOLATION")
            self.assertNotIn("private-location", str(report))
            with trace.open("a") as stream:
                stream.write(json.dumps(tick) + "\n")
            for pid, start, expected in [(12, end - 80, 2), (13, end - 80, 0), (12, end - 200, 0)]:
                (folder / "health.json").write_text(
                    json.dumps(health | dict(pid=pid, started=start))
                )
                self.assertEqual(distribution.analyze(), expected)
            (folder / "health.json").write_text(json.dumps(health))
            with patch.object(distribution, "running", return_value=True):
                self.assertEqual(distribution.analyze(), 0)

    def test_new_launch_without_a_world_does_not_reuse_an_old_mission(self):
        from human_factor.analysis.recording import health_snapshot

        groups = {"1-2-3": [dict(utc="2026-01-01T00:00:00Z")]}
        health = dict(started=1800000000, updated=1800000001)
        (self.root / "health.json").write_text(json.dumps(health))
        health_snapshot(self.root, groups, False)
        self.assertFalse(groups)

    def test_malformed_health_cannot_discard_the_recording(self):
        from human_factor.analysis.recording import health_snapshot

        groups = {"1-2-3": [dict(utc="2026-01-01T00:00:00Z")]}
        path = self.root / "health.json"
        health = dict(started=1800000000, updated=1800000001)
        for invalid in (
            dict(stages=[]),
            dict(stages={"poll": dict(last=1800000001)}),
            dict(session=13),
            dict(started="yesterday"),
            dict(updated=10**30),
            dict(transitions=[{}]),
            dict(moraleHooks={"Possess": True}),
        ):
            with self.subTest(invalid=invalid):
                path.write_text(json.dumps(health | invalid))
                self.assertEqual(
                    health_snapshot(self.root, groups, False)["warnings"],
                    ["unreadable health snapshot"],
                )
                self.assertIn("1-2-3", groups)

    def invalid_recording(self, rows):
        from human_factor.analysis.recording import analyze_recording

        (self.root / "human-factor.jsonl").write_text(
            "".join(
                json.dumps({"session": "1-1-1", "seq": i, "gameSeconds": i, **r}) + "\n"
                for i, r in enumerate(rows, 1)
            )
        )
        with redirect_stdout(io.StringIO()):
            self.assertEqual(analyze_recording(self.root, False, False), 2)
        return json.loads((self.root / "analysis.json").read_bytes())

    def test_recording_requires_ticks_and_clean_interventions(self):
        sample = {"proposal": "1 sensitive 0.00000000 0.00000000"}
        actor = dict(event="character", id=1, role="suspect", stage="calm", model=sample)
        tick = dict(event="shadowTick", mode="shadow", diagnostic={"1": sample})
        malformed = dict(fear=0.3, arousal=0.2, learning=[{"target": []}])
        for rows, failed in (
            ([actor, dict(event="snapshot")], "sufficientEvidence"),
            ([actor, tick, dict(event="stackPreferenceApplied")], "runtime"),
            ([actor, tick, dict(event="responseUnresolved", id=1)], "runtime"),
            ([actor, tick | {"diagnostic": {"1": {"fear": 0.3}}}], "integrity"),
            ([actor | {"model": malformed}, tick], "integrity"),
            ([actor | {"nativeArchetype": ["bad"]}, tick], "integrity"),
            ([actor, tick | {"ownerPrediction": {"issued": 1}}], "integrity"),
            ([actor, tick | {"stages": ["combat"]}], "integrity"),
            ([actor, tick | {"stages": {"2147483648": "combat"}}], "integrity"),
            ([actor, tick | {"combatNative": {"1": {"shotConeSeq": []}}}], "integrity"),
        ):
            with self.subTest(rows=rows):
                result = self.invalid_recording(rows)
                self.assertFalse(result["checks"][failed])

    def test_invalid_observation_invalidates_the_capture(self):
        rows = [
            dict(event="character", id=1, role="swat"),
            dict(event="adminOwner", targetId=1.0),
            dict(event="character", id=2, role="swat", officerKind=[]),
            dict(event="actionObservationUnavailable", reason={}),
            dict(event="change", id=1, stage=[]),
            dict(event="responseProposal", id=1, field=["bad"]),
            dict(event="shadowTick", contactIds=[True]),
            dict(event="shadowTick", travel=1),
        ]
        result = self.invalid_recording(rows)
        self.assertEqual(result["issues"]["invalid native observation"], len(rows) - 1)
        self.assertTrue(result["registrationOnly"])
        self.assertEqual(result["modes"], {})

    def test_preference_replay_includes_other_sessions_in_the_launch(self):
        choice = dict(event="commandChoice", team="red", source="player", action="explicit")
        rows = [
            dict(choice, session="1-1-1", seq=1, gameSeconds=1, style="left"),
            dict(session="1-1-1", event="character", seq=2, gameSeconds=2, id=1, role="swat"),
            dict(choice, session="1-1-2", seq=1, gameSeconds=1, style="right"),
        ]
        result = self.invalid_recording(rows)
        self.assertEqual(result["session"], "1-1-1")
        self.assertEqual(result["coverage"]["recordedEvents"], 3)
        self.assertEqual([r["priorCount"] for r in result["preferenceReplay"]], [0, 1])

    def test_overlapping_forecasts_freeze_the_baseline_at_issue(self):
        from collections import Counter

        from human_factor.analysis.validation.behavior import Behavior
        from human_factor.analysis.validation.learning import research

        rows = []
        for seq, actor in enumerate((1, 2, 1, 2, 2), 1):
            update = dict(target="seen flight", prediction=0.5, eligible=True)
            if seq <= 2:
                update.update(issued=seq)
            else:
                update.update(
                    seq=seq, forecastSeq=actor, posterior=0.6, outcome=True, witnessed=True
                )
            rows.append(
                dict(
                    event="character",
                    role="civilian",
                    id=actor,
                    seq=seq,
                    gameSeconds=seq,
                    model=dict(fear=0, arousal=0, learning=[update]),
                )
            )
        learning = research(rows, Behavior({}), Counter())["learning"]
        self.assertEqual((learning["accepted"], len(learning["unpaired"])), (2, 1))
        scores = learning["scores"]["seen flight"]
        self.assertEqual((scores["n"], scores["priorRateBrier"]), (2, 0.25))
        self.assertEqual((scores["meanPrediction"], scores["meanPosterior"]), (0.5, 0.6))
        self.assertIsNone(scores["meanUncertaintyChange"])

    def test_learning_link_requires_matching_recorded_update(self):
        from human_factor.analysis.recording import highlights
        from human_factor.analysis.validation.behavior import Behavior
        from human_factor.analysis.validation.learning import linked_edits

        field = "CallForHelpCoolDownDuration"
        rows = [
            dict(event="shadowTick", seq=3, diagnostic={"1": dict(evidenceSeq=2)}),
            dict(event="responseProposal", seq=4, frameSeq=3, original=10, requested=11.4),
            dict(event="responseEnd", seq=7, proposalSeq=4, id=1, field=field, result="restored"),
        ]
        diff = [dict(seq=3, id=1, BC={"help": [15, 14]})]
        game = Behavior({})
        game.confirmed_edits.add(("1-1-1", 1, 4, field))
        game.held.update(game.confirmed_edits)
        self.assertEqual(linked_edits(rows, game, diff, [dict(id=2, seq=2)]), [])
        self.assertEqual(linked_edits(rows, game, diff, [dict(id=1, seq=2, paired=False)]), [])
        (link,) = linked_edits(rows, game, diff, [dict(id=1, seq=2, paired=True)])
        self.assertEqual((link["BC"], link["persisted"], link["end"]), ([15, 14], True, "restored"))
        self.assertEqual(highlights(dict(characters={}, offline=dict(differences=diff))), [])
        rows[0] = dict(event="earlyResponse", seq=3, id=2, model=dict(evidenceSeq=2))
        self.assertFalse(linked_edits(rows, game, diff, [dict(id=1, seq=2, paired=True)]))

    def test_recovery_needs_same_officer_and_destination_progress(self):
        from human_factor.analysis.validation.administration import navigation
        from human_factor.analysis.validation.behavior import Behavior
        from human_factor.analysis.validation.report import Metrics

        rows = [
            dict(
                event="navigation",
                session="1-1-1",
                id=1,
                episode=1,
                gameSeconds=i,
                state=state,
                action="yield",
                responsibility="move",
            )
            for i, state in enumerate(
                (
                    "stall",
                    "attempted",
                    "accepted",
                    "movement resumed",
                    "arrived",
                    "progress restored",
                )
            )
        ]
        rows[3].update(displacementCm=100, gainCm=-100)
        rows[4].update(id=2, displacementCm=160, gainCm=160)
        rows[5].update(displacementCm=80, gainCm=75)

        def score():
            return navigation(rows, Behavior({}).admin, Metrics())["recovery"]

        self.assertEqual(score()["medianSeconds"], 5)
        self.assertEqual(score()["nativeComplete"], 0)
        rows.append(dict(rows[-1], state="activity complete", gameSeconds=6))
        self.assertEqual(score()["nativeComplete"], 1)
        rows.insert(3, dict(rows[2], state="player interruption"))
        self.assertEqual(score()["nativeComplete"], 0)
        del rows[3]
        del rows[-2:]
        self.assertEqual(score()["accepted"], 1)
        self.assertEqual(score()["progress"], 0)
        self.assertIsNone(score()["medianSeconds"])
        rows.append(dict(rows[3], state="progress restored", segmentGainCm=70, gameSeconds=8))
        self.assertEqual(score()["progress"], 1)
        rows[2].update(state="request sent", action="activity refresh")
        self.assertEqual(score()["accepted"], 0)
        self.assertEqual(score()["progressAfterRefresh"], 1)

    def test_model_output_is_distinct_from_application_and_native_response(self):
        from human_factor.analysis.replay import differences
        from human_factor.analysis.validation.behavior import Behavior, effects
        from human_factor.analysis.validation.report import Metrics

        field = "FocusTurnSpeed"
        frame = {"proposal": "1 sensitive 0 0\nK 1 0.25 0 -0.12 -1"}
        rows = [
            dict(event="visualContact", model=frame),
            dict(event="shadowTick", diagnostic={"1": frame}),
            dict(event="responseProposal", field=field, original=10, requested=10.025),
            dict(
                event="responseAttempt",
                action=field,
                proposalSeq=3,
                callOk=True,
                after=10,
                unchanged=True,
                confirmed=False,
            ),
            dict(event="nativeResponse", expression="flight"),
        ]
        game, metrics = Behavior({}), Metrics()
        for i, row in enumerate(rows, 1):
            row.update(session="1-1-1", seq=i, id=1, gameSeconds=i)
            game.observe(row, "adaptive", metrics)
        table = effects(rows, game)
        self.assertEqual(game.opportunities, {"visualContact": 1})
        self.assertEqual(table[field]["proposed"], 2)
        self.assertEqual(table[field]["eligible"], 1)
        self.assertEqual(table[field]["attempted"], 1)
        self.assertEqual(table[field]["rejected"], 1)
        self.assertEqual(table[field]["confirmed"], 0)
        self.assertEqual(table["LastKnownTrackingTime"]["eligible"], 0)
        self.assertEqual(table["RequiredTimeTrackingTarget"]["proposed"], 0)
        self.assertEqual(table["HFShotConeScale"]["proposed"], 0)
        self.assertEqual(game.effects, {"flight": 1})
        self.assertEqual(differences({"turn": 0.25}, {"turn": 0.26}), {"turn": [0.25, 0.26]})

    def test_repeated_call_result_is_one_attempt(self):
        from human_factor.analysis.validation.behavior import Behavior, combat_psychology, effects
        from human_factor.analysis.validation.report import Metrics
        from human_factor.analysis.validation.session import read_native

        field = "FocusTurnSpeed"
        rows = [
            dict(event="character", role="suspect"),
            dict(event="responseProposal", field=field, combatTiming=True),
            *[
                dict(event="responseAttempt", action=field, proposalSeq=2, callOk=False)
                for _ in range(2)
            ],
        ]
        for i, row in enumerate(rows, 1):
            row.update(session="1-1-1", seq=i, id=1, gameSeconds=i)
        game, metrics = Behavior({}), Metrics()
        read_native(rows, "adaptive", game, metrics)
        self.assertEqual(metrics.errors["duplicate attempt"], 1)
        for counts in (effects(rows, game)[field], combat_psychology(rows, game)["adjustments"]):
            self.assertEqual(
                (counts["attempted"], counts["rejected"], counts["confirmed"]), (1, 1, 0)
            )

    def test_combat_attribution_and_slew_limit(self):
        from human_factor.analysis.validation.behavior import Behavior, combat_psychology
        from human_factor.analysis.validation.learning import linked_edits

        field = "FocusTurnSpeed"
        rows = [dict(event="character", id=1, role="suspect", seq=1, gameSeconds=0)]
        for seq, stage in enumerate(("alert", "combat", "combat", "combat", "calm"), 2):
            rows.append(
                dict(
                    event="shadowTick",
                    seq=seq,
                    gameSeconds=seq if seq < 5 else seq + 6,
                    stages={"1": stage},
                    contactIds=[1] if stage == "alert" else [],
                    diagnostic={
                        "1": dict(evidenceSeq=2, performance=dict(pressure=0.5, motor=0.8))
                    },
                )
            )
        rows.extend(
            [
                dict(
                    event="responseProposal",
                    seq=7,
                    id=1,
                    gameSeconds=12,
                    frameSeq=4,
                    original=10,
                    requested=9.4,
                    combatTiming=True,
                    previousPercent=0,
                    appliedPercent=-6,
                    field=field,
                ),
                dict(
                    event="responseAttempt",
                    seq=8,
                    id=1,
                    gameSeconds=12,
                    proposalSeq=7,
                    action=field,
                    callOk=True,
                ),
                dict(
                    event="responseEnd",
                    seq=9,
                    id=1,
                    gameSeconds=13,
                    proposalSeq=7,
                    field=field,
                    result="native override",
                ),
            ]
        )
        game = Behavior({})
        game.confirmed_edits.update({("1-1-1", 1, 7, field), ("1-1-1", 2, 7, field)})
        report = combat_psychology(rows, game)
        self.assertEqual((report["exposureSeconds"], report["contacts"]), (1, 1))
        self.assertEqual(report["adjustments"]["confirmed"], 1)
        self.assertEqual(report["adjustments"]["overridden"], 1)
        self.assertEqual(report["actors"][1]["recoveredMotor"]["last"], 0.8)
        updates = [dict(id=1, seq=2, paired=True)]
        diff = [dict(seq=4, id=1, BC={"turn": [-7, -9]})]
        self.assertFalse(linked_edits(rows, game, diff, updates))
        diff[0]["BC"]["turn"] = [-3, -9]
        self.assertEqual(len(linked_edits(rows, game, diff, updates)), 1)
        game.confirmed_edits = {("1-1-1", 1, 7, "HFShotConeScale")}
        rows[6].update(field="HFShotConeScale", handlingFraction=0.25, appliedPercent=10)
        diff[0]["BC"] = {"cone": [2, 4]}
        self.assertFalse(linked_edits(rows, game, diff, updates))
        rows[6].update(previousPercent=10, appliedPercent=18)
        self.assertEqual(len(linked_edits(rows, game, diff, updates)), 1)
        rows[6]["handlingFraction"] = -1
        self.assertFalse(linked_edits(rows, game, diff, updates))

    def test_mission_trace_after_return(self):
        folder = self.root / "Development"
        folder.mkdir()
        trace = folder / "human-factor.jsonl"
        mission = "ron_gas_barricadedsuspects_core"
        rows = [
            dict(session="1-1-1", seq=1, event="snapshot", gameSeconds=12),
            dict(
                session="1-1-2",
                seq=1,
                event="character",
                gameSeconds=1,
                world=mission,
                id=1,
                role="civilian",
                stage="calm",
            ),
            dict(session="1-1-2", seq=2, event="shadowTick", gameSeconds=3, mode="adaptive"),
            dict(session="1-1-3", seq=1, event="snapshot", gameSeconds=0),
        ]
        with (
            patch.object(distribution, "HOME", self.root),
            patch.object(distribution, "running", return_value=False),
        ):
            trace.write_text("".join(json.dumps(r) + "\n" for r in rows))
            self.assertEqual(distribution.analyze(), 2)
            report = json.loads((folder / "analysis.json").read_bytes())
            self.assertEqual(report["session"], "1-1-2")
            self.assertIsNone(report["checks"]["replayAgreement"])
            self.assertFalse(report["checks"]["sufficientEvidence"])
            self.assertIsNone(report["recorded"]["actorTicks"])
            self.assertEqual(report["offline"]["actorTicks"], 1)
            rows[2]["diagnostic"] = {"1": {"proposal": "1 sensitive 0.00000000 0.00000000"}}
            rows.append(dict(session="1-1-3", seq=4, event="runtimeError", gameSeconds=150))
            rows.append(dict(session="1-1-3", seq=3, event="snapshot", gameSeconds=10))
            rows.append(dict(session="1-1-3", seq=5, event="snapshot", gameSeconds=-1))
            trace.write_text("".join(json.dumps(r) + "\n" for r in rows))
            self.assertEqual(distribution.analyze(), 0)
            with trace.open("a") as writer:
                writer.write(
                    json.dumps(
                        dict(session="1-1-4", seq=1, event="snapshot", gameSeconds=0, world=mission)
                    )
                    + "\n"
                )
            self.assertEqual(distribution.analyze(), 2)
            self.assertEqual(
                json.loads((folder / "analysis.json").read_bytes())["session"], "1-1-4"
            )


def metadata(data, name, version, license_id):
    info = message_from_bytes(data)
    assert (info["Name"], info["Version"]) == (name, version)
    assert info["Requires-Python"] == ">=3.12"
    assert info["License-Expression"] == license_id
    assert info.get_all("License-File") == ["LICENSE"]
    if name == "tome-ml-human-factor":
        assert info["Author"] == "Tome.ml"
        assert f"Repository, https://github.com/{REPO}" in info.get_all("Project-URL")
        required = [v.replace(" ", "") for v in info.get_all("Requires-Dist") if ";" not in v]
        assert required == ["tome-ml-semblance==" + pin()["version"]], required
    else:
        assert not info.get_all("Requires-Dist")


def check_package(out, source):
    version = project()["project"]["version"]
    cmake = (ROOT / "CMakeLists.txt").read_text()
    assert f"project(HumanFactor VERSION {version} " in " ".join(cmake.split())
    assert f'HOMEPAGE_URL "https://github.com/{REPO}"' in cmake
    assert f"find_package(Semblance {pin()['version']} EXACT CONFIG REQUIRED)" in cmake
    workflow = (ROOT / artifacts.WORKFLOW).read_text(encoding="utf-8")
    runtime = "human-factor-${{ steps.version.outputs.version }}-windows-x64"
    for config in ("production", "development"):
        assert f"name: {runtime}-{config}" in workflow
    assert f'ModVersion = STR("{version}")' in (ROOT / "src/mod.cpp").read_text(encoding="utf-8")
    assert "DEV  " + version in (ROOT / "mod/Scripts/ui/inspector.lua").read_text(encoding="utf-8")
    assert f"badge/version-{version}-" in (ROOT / "README.md").read_text(encoding="utf-8")
    schema = ROOT / "tools/human_factor/assets/Schema.csproj"
    assert f"<Version>{version}</Version>" in schema.read_text(encoding="utf-8")
    base = "tome_ml_human_factor-" + version
    with (
        tarfile.open(out / (base + ".tar.gz")) as src,
        zipfile.ZipFile(out / (base + "-py3-none-any.whl")) as wheel,
    ):
        info = base + ".dist-info/"
        for data in (src.extractfile(base + "/PKG-INFO").read(), wheel.read(info + "METADATA")):
            metadata(data, "tome-ml-human-factor", version, "MIT")
        license_text = (ROOT / "LICENSE").read_bytes()
        assert (
            src.extractfile(base + "/LICENSE").read()
            == wheel.read(info + "licenses/LICENSE")
            == license_text
        )
        assert b"human-factor = human_factor.cli:main" in wheel.read(info + "entry_points.txt")
        assert all(
            n.split("/", 2)[1]
            in {
                "tools",
                "data",
                "mod",
                "LICENSE",
                "PKG-INFO",
                "README.md",
                "pyproject.toml",
                "setup.cfg",
            }
            for n in src.getnames()
            if "/" in n
        ), "Unexpected sdist resource"
        resources = [
            "mod/enabled.txt",
            "data/action_presets.csv",
            "data/gameplay.json",
            "data/research.json",
            "tools/human_factor/analysis/probe.lua",
            "tools/human_factor/assets/Schema.cs",
            "tools/human_factor/assets/Schema.csproj",
        ]
        for pattern in ("data/*.py", "mod/Scripts/**/*.lua", "tools/human_factor/**/*.py"):
            resources.extend(p.relative_to(ROOT).as_posix() for p in ROOT.glob(pattern))
        packaged = []
        for name in resources:
            path = (
                name.removeprefix("tools/") if name.startswith("tools/") else "human_factor/" + name
            )
            packaged.append(path)
            assert (
                src.extractfile(base + "/" + name).read()
                == wheel.read(path)
                == (ROOT / name).read_bytes()
            ), name
        assert sorted(n for n in wheel.namelist() if not n.startswith(info)) == sorted(packaged)
    print("Verified Human Factor metadata, MIT license, entry point and packaged resources")

    if source:
        assert inspect_semblance(source).pinned
        base = "tome_ml_semblance-" + pin()["version"]
        with zipfile.ZipFile(out / (base + "-py3-none-any.whl")) as wheel:
            info = base + ".dist-info/"
            metadata(
                wheel.read(info + "METADATA"), "tome-ml-semblance", pin()["version"], "Apache-2.0"
            )
            assert wheel.read(info + "licenses/LICENSE") == (source / "LICENSE").read_bytes()
            sources = {
                p.relative_to(source / "src").as_posix(): p
                for p in (source / "src/semblance").rglob("*.py")
            }
            sources["semblance/py.typed"] = source / "src/semblance/py.typed"
            assert sorted(n for n in wheel.namelist() if not n.startswith(info)) == sorted(sources)
            for name, path in sources.items():
                assert wheel.read(name) == path.read_bytes()
        print("Verified pinned Semblance Python sources and Apache-2.0 license")


def test_install(out, destination, *, integration):
    destination = destination.resolve()
    if destination.is_relative_to(ROOT) or destination.exists():
        raise ValueError("Choose a new venv directory outside this checkout")
    # Some Linux distributions omit ensurepip
    venv.create(destination)
    bindir = destination / ("Scripts" if os.name == "nt" else "bin")
    python = bindir / ("python.exe" if os.name == "nt" else "python")
    env = dict(
        os.environ, HF_SOURCE_ROOT=str(ROOT), PATH=str(bindir) + os.pathsep + os.environ["PATH"]
    )
    env.pop("PYTHONPATH", None)

    def run(*args):
        subprocess.run(args, check=True, cwd=destination, env=env)

    (hf,) = out.resolve().glob("tome_ml_human_factor-*.whl")
    pip = [sys.executable, "-I", "-m", "pip", "--python", python]
    install = [*pip, "install", "--no-index"]
    tests = [python, "-I", "-m", "unittest", "discover", "-s", ROOT / "tests/python"]
    workflow = [python, "-I", ROOT / "tests/python/test_workflow.py"]
    if integration:
        (model,) = out.resolve().glob("tome_ml_semblance-*.whl")
        run(*install, model, hf)
        run(*pip, "check")
        run(*tests)
        run(python, "-I", "-m", "human_factor", "--help")
        cli = bindir / ("human-factor.exe" if os.name == "nt" else "human-factor")
        for command in ("build", "replay"):
            run(cli, command, "--help")
    else:
        run(*install, "--no-deps", hf)
        run(*tests, "-p", "test_blueprints.py")
        run(*workflow, "BuildWorkflow", "RuntimeArtifacts", "LocalBuild")

    query = 'from human_factor.resources import MOD; print(MOD / "Scripts")'
    scripts = subprocess.check_output(
        [python, "-I", "-X", "utf8", "-c", query], cwd=destination, env=env, encoding="utf-8"
    ).strip()
    if not Path(scripts).resolve().is_relative_to(destination):
        raise ValueError("Expected Lua resources from the installed wheel")
    env["HF_SCRIPTS"] = scripts
    for suite in ("runtime.lua", "assistance.lua"):
        run("lua", ROOT / "tests/lua" / suite)


if __name__ == "__main__":
    if "--wheels" not in sys.argv:
        unittest.main()
    parser = argparse.ArgumentParser(description="Check source and wheel distributions")
    parser.add_argument("--wheels", required=True, type=Path)
    parser.add_argument("--semblance", type=Path)
    parser.add_argument(
        "--venv", type=Path, help="Test the wheels in a new external virtual environment"
    )
    args = parser.parse_args()
    check_package(args.wheels, args.semblance)
    if args.venv:
        test_install(args.wheels, args.venv, integration=args.semblance is not None)
