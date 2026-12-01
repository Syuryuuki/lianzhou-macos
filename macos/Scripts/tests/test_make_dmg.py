#!/usr/bin/env python3
"""Tests for macos/Scripts/make-dmg.sh.

Each test builds a tiny disposable .app bundle. DMG creation uses the system
hdiutil tool; no network, signing material or real app is involved.
"""

import hashlib
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "make-dmg.sh"


def run_tool(*args):
    return subprocess.run(
        ["bash", str(SCRIPT), *args],
        check=False,
        capture_output=True,
        text=True,
    )


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


class MakeDmgTests(unittest.TestCase):
    def setUp(self):
        self._temporary = tempfile.TemporaryDirectory()
        self.root = Path(self._temporary.name)

    def tearDown(self):
        self._temporary.cleanup()

    def build_app(self, display_name=None):
        app = self.root / "Test.app"
        macos = app / "Contents" / "MacOS"
        macos.mkdir(parents=True)
        info = {"CFBundleExecutable": "Test", "CFBundleIdentifier": "com.example.fixture"}
        if display_name is not None:
            info["CFBundleDisplayName"] = display_name
        (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
        core = macos / "zju-connect"
        core.write_bytes(b"core")
        os.chmod(core, 0o755)
        (macos / "Test").write_bytes(b"main")
        return app, core

    def image_format(self, dmg):
        result = subprocess.run(
            ["hdiutil", "imageinfo", str(dmg)],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        match = re.search(r"^Format:\s*(\S+)\s*$", result.stdout, re.MULTILINE)
        self.assertIsNotNone(match)
        return match.group(1)

    def test_creates_udzo_dmg_and_reports_digest(self):
        app, core = self.build_app()
        core_before = core.read_bytes()
        dmg = self.root / "out.dmg"

        result = run_tool(
            "--app", str(app), "--out", str(dmg), "--verify"
        )

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(dmg.is_file())
        self.assertEqual(core.read_bytes(), core_before)
        self.assertIn("staged: Test.app/ + Applications -> /Applications", result.stdout)
        self.assertIn("compression: UDZO", result.stdout)
        self.assertEqual(self.image_format(dmg), "UDZO")
        reported = re.search(r"^sha256: ([0-9a-f]{64})$", result.stdout, re.M)
        self.assertIsNotNone(reported)
        self.assertEqual(reported.group(1), sha256_file(dmg))
        reported_bytes = re.search(r"^bytes: (\d+)$", result.stdout, re.M)
        self.assertIsNotNone(reported_bytes)
        self.assertEqual(int(reported_bytes.group(1)), dmg.stat().st_size)

    def test_packages_app_under_its_display_name(self):
        app, _ = self.build_app(display_name="连舟")
        dmg = self.root / "out.dmg"
        result = run_tool("--app", str(app), "--out", str(dmg))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        mounted = self.root / "mounted"
        mounted.mkdir()
        subprocess.run(
            ["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
             "-mountpoint", str(mounted), str(dmg)],
            check=True, capture_output=True, text=True,
        )
        try:
            self.assertEqual(list(mounted.glob("*.app")), [mounted / "连舟.app"])
            packaged_info = mounted / "连舟.app/Contents/Info.plist"
            self.assertEqual(packaged_info.read_bytes(), (app / "Contents/Info.plist").read_bytes())
        finally:
            subprocess.run(["hdiutil", "detach", str(mounted)], check=True, capture_output=True, text=True)
        self.assertTrue(app.is_dir())

    def test_rejects_a_display_name_containing_a_path(self):
        app, _ = self.build_app(display_name="../连舟")
        dmg = self.root / "out.dmg"
        result = run_tool("--app", str(app), "--out", str(dmg))
        self.assertEqual(result.returncode, 1)
        self.assertIn("CFBundleDisplayName", result.stderr)
        self.assertFalse(dmg.exists())

    def test_refuses_existing_output_without_force(self):
        app, _ = self.build_app()
        dmg = self.root / "out.dmg"
        dmg.write_bytes(b"KEEP")

        result = run_tool("--app", str(app), "--out", str(dmg))

        self.assertEqual(result.returncode, 1)
        self.assertIn("output already exists", result.stderr)
        self.assertEqual(dmg.read_bytes(), b"KEEP")

    def test_force_replaces_existing_regular_output(self):
        app, _ = self.build_app()
        dmg = self.root / "out.dmg"
        dmg.write_bytes(b"OLD")

        result = run_tool(
            "--app", str(app), "--out", str(dmg), "--force"
        )

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotEqual(dmg.read_bytes(), b"OLD")
        self.assertEqual(self.image_format(dmg), "UDZO")

    def test_refuses_symlinked_output(self):
        app, _ = self.build_app()
        target = self.root / "target.bin"
        target.write_bytes(b"TARGET")
        dmg = self.root / "out.dmg"
        os.symlink(target, dmg)

        result = run_tool("--app", str(app), "--out", str(dmg), "--force")

        self.assertEqual(result.returncode, 1)
        self.assertIn("symlinked output", result.stderr)
        self.assertEqual(target.read_bytes(), b"TARGET")

    def test_refuses_missing_core(self):
        app, core = self.build_app()
        core.unlink()
        result = run_tool(
            "--app", str(app), "--out", str(self.root / "out.dmg")
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("pinned core is missing", result.stderr)

    def test_refuses_symlinked_app(self):
        app, _ = self.build_app()
        link = self.root / "Linked.app"
        os.symlink(app, link)
        result = run_tool(
            "--app", str(link), "--out", str(self.root / "out.dmg")
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("symlinked app bundle", result.stderr)

    def test_requires_dmg_suffix_and_existing_directory(self):
        app, _ = self.build_app()
        result = run_tool(
            "--app", str(app), "--out", str(self.root / "out.img")
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("must end with .dmg", result.stderr)

        result = run_tool(
            "--app",
            str(app),
            "--out",
            str(self.root / "missing" / "out.dmg"),
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("output directory does not exist", result.stderr)

    def test_requires_arguments(self):
        result = run_tool()
        self.assertEqual(result.returncode, 2)
        self.assertIn("--app is required", result.stderr)


if __name__ == "__main__":
    unittest.main()
