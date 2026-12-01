#!/usr/bin/env python3
"""Tests for macos/Scripts/stage-core.sh.

Fixtures are disposable .app bundles and thin Mach-O files compiled for
arm64 and x86_64 (cross-compiled when the toolchain allows it) in a
temporary directory. No real app, core or signing material is used.
"""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "stage-core.sh"

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Test</string>
</dict></plist>
"""


def run_tool(*args):
    return subprocess.run(
        ["bash", str(SCRIPT), *args],
        check=False,
        capture_output=True,
        text=True,
    )


def write_source(path, body):
    path.write_text(body, encoding="utf-8")
    return path


def compile_macho(source, output, arch, minos="12.0"):
    return subprocess.run(
        [
            "clang",
            "-arch",
            arch,
            "-mmacosx-version-min=" + minos,
            "-o",
            str(output),
            str(source),
        ],
        check=False,
        capture_output=True,
        text=True,
    )


def sha256(path):
    completed = subprocess.run(
        ["shasum", "-a", "256", str(path)],
        check=True,
        capture_output=True,
        text=True,
    )
    return completed.stdout.split()[0]


def binary_minos(path):
    completed = subprocess.run(
        ["vtool", "-show-build", str(path)],
        check=False,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0:
        return None
    version = None
    for line in completed.stdout.splitlines():
        fields = line.split()
        if fields[:1] == ["minos"]:
            return fields[1]
        if fields[:1] == ["version"]:
            version = fields[1]
    return version


class StageCoreTests(unittest.TestCase):
    def setUp(self):
        self._temporary = tempfile.TemporaryDirectory()
        self.root = Path(self._temporary.name)

    def tearDown(self):
        self._temporary.cleanup()

    def build_fixture(self, app_arch="arm64", core_arch=None, lock_arch=None):
        core_arch = core_arch or app_arch
        lock_arch = lock_arch or core_arch
        app = self.root / "Test.app"
        macos = app / "Contents" / "MacOS"
        macos.mkdir(parents=True)
        (app / "Contents" / "Info.plist").write_text(
            INFO_PLIST, encoding="utf-8"
        )
        main_c = write_source(
            self.root / "main.c", "int main(void) { return 0; }\n"
        )
        core_c = write_source(
            self.root / "core.c", "int main(void) { return 0; }\n"
        )
        result = compile_macho(main_c, macos / "Test", arch=app_arch)
        if result.returncode != 0:
            self.skipTest("cannot compile app fixture: " + result.stderr)
        core = self.root / "zju-connect"
        result = compile_macho(core_c, core, arch=core_arch)
        if result.returncode != 0:
            self.skipTest("cannot compile core fixture: " + result.stderr)
        os.chmod(core, 0o755)
        lock_data = {
            "schemaVersion": 1,
            "arch": lock_arch,
            "binary": {"sha256": sha256(core)},
        }
        minos = binary_minos(core)
        if minos:
            lock_data["binary"]["minOS"] = minos
        lock = self.root / "CoreBinary.lock.json"
        lock.write_text(json.dumps(lock_data), encoding="utf-8")
        return app, core, lock

    def stage(self, app, core, lock):
        return run_tool(
            "--lock", str(lock), "--core", str(core), "--app", str(app)
        )

    def test_stages_matching_x86_64_core(self):
        app, core, lock = self.build_fixture(app_arch="x86_64")
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("arch: x86_64 (thin)", result.stdout)
        staged = app / "Contents" / "MacOS" / "zju-connect"
        self.assertTrue(staged.is_file())
        self.assertEqual(sha256(staged), sha256(core))

    def test_stages_matching_arm64_core(self):
        app, core, lock = self.build_fixture(app_arch="arm64")
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("arch: arm64 (thin)", result.stdout)
        staged = app / "Contents" / "MacOS" / "zju-connect"
        self.assertTrue(staged.is_file())

    def test_rejects_arm64_app_with_x86_64_core(self):
        app, core, lock = self.build_fixture(
            app_arch="arm64", core_arch="x86_64"
        )
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "app main executable architecture (arm64) does not match "
            "core/lock architecture (x86_64)",
            result.stderr,
        )
        self.assertFalse((app / "Contents" / "MacOS" / "zju-connect").exists())

    def test_rejects_x86_64_app_with_arm64_core(self):
        app, core, lock = self.build_fixture(
            app_arch="x86_64", core_arch="arm64"
        )
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "app main executable architecture (x86_64) does not match "
            "core/lock architecture (arm64)",
            result.stderr,
        )
        self.assertFalse((app / "Contents" / "MacOS" / "zju-connect").exists())

    def test_rejects_core_architecture_not_matching_lock(self):
        app, core, lock = self.build_fixture(
            app_arch="x86_64", core_arch="arm64", lock_arch="x86_64"
        )
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "core must be a thin x86_64 Mach-O (found: arm64)",
            result.stderr,
        )

    def test_rejects_unsupported_lock_arch(self):
        app, core, lock = self.build_fixture(
            app_arch="x86_64", lock_arch="amd64"
        )
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "unsupported lock arch (expected arm64 or x86_64): amd64",
            result.stderr,
        )

    def test_rejects_app_without_info_plist(self):
        app, core, lock = self.build_fixture(app_arch="x86_64")
        (app / "Contents" / "Info.plist").unlink()
        result = self.stage(app, core, lock)
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing Contents/Info.plist", result.stderr)


if __name__ == "__main__":
    unittest.main()
