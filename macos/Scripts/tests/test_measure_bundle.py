#!/usr/bin/env python3
"""Tests for macos/Scripts/measure-bundle.py.

The tests build disposable bundles in temp directories. They intentionally do
not create or ship a historical app baseline; any baseline used here is
generated from a temporary fixture and deleted with it.
"""

import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "measure-bundle.py"

# Minimal 64-bit little-endian Mach-O headers understood by lipo.
MACHO_ARM64_HEADER = struct.pack(
    "<IiiIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0
)
MACHO_X86_64_HEADER = struct.pack(
    "<IiiIIII", 0xFEEDFACF, 0x01000007, 3, 2, 0, 0, 0
)

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Test</string>
</dict></plist>
"""


def write_macho(path, size=1000, header=MACHO_ARM64_HEADER):
    data = header
    if len(data) < size:
        data += b"\x00" * (size - len(data))
    path.write_bytes(data)
    return data


def build_bundle(root, core_size=1000, exe_size=500, resource_size=200):
    app = root / "Test.app"
    macos = app / "Contents" / "MacOS"
    resources = app / "Contents" / "Resources"
    macos.mkdir(parents=True)
    resources.mkdir(parents=True)
    (app / "Contents" / "Info.plist").write_text(
        INFO_PLIST, encoding="utf-8"
    )
    core = macos / "zju-connect"
    core_data = write_macho(core, core_size)
    write_macho(macos / "Test", exe_size)
    (resources / "asset.bin").write_bytes(b"R" * resource_size)
    return app, core, core_data


def run_tool(*args):
    return subprocess.run(
        [sys.executable, "-I", str(SCRIPT), *args],
        check=False,
        capture_output=True,
        text=True,
    )


def load_json(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


class MeasureBundleTests(unittest.TestCase):
    def setUp(self):
        self._temporary = tempfile.TemporaryDirectory()
        self.root = Path(self._temporary.name)

    def tearDown(self):
        self._temporary.cleanup()

    def test_counts_regular_files_skips_symlinks_and_converts_units(self):
        app, core, core_data = build_bundle(self.root)
        info_size = (app / "Contents" / "Info.plist").stat().st_size

        outside_file = self.root / "outside.bin"
        outside_file.write_bytes(b"X" * 50000)
        outside_dir = self.root / "outside-dir"
        outside_dir.mkdir()
        (outside_dir / "big.bin").write_bytes(b"Y" * 60000)
        os.symlink(outside_file, app / "Contents" / "Resources" / "outside-file")
        os.symlink(outside_dir, app / "Contents" / "Resources" / "outside-dir")

        dmg = self.root / "Test.dmg"
        dmg.write_bytes(b"D" * 4096)
        report_path = self.root / "report.json"

        result = run_tool(
            "--app", str(app), "--dmg", str(dmg), "--out", str(report_path)
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        report = load_json(report_path)

        self.assertEqual(report["appBytes"], 1700 + info_size)
        self.assertEqual(report["coreBytes"], 1000)
        self.assertEqual(report["clientBytes"], 700 + info_size)
        self.assertEqual(report["dmgBytes"], 4096)
        self.assertEqual(
            report["coreSha256"], hashlib.sha256(core_data).hexdigest()
        )
        self.assertEqual(report["coreArchs"], ["arm64"])
        self.assertEqual(report["mainExecutablePath"], "Contents/MacOS/Test")
        self.assertEqual(report["mainExecutableArchs"], ["arm64"])

        directory_bytes = {
            entry["path"]: entry["bytes"] for entry in report["directories"]
        }
        self.assertEqual(directory_bytes["Contents/MacOS"], 1500)
        self.assertEqual(directory_bytes["Contents/Resources"], 200)

        # du reports integer KiB; the byte figure must be that conversion.
        self.assertEqual(
            report["duAllocatedBytes"], report["duAllocatedKiB"] * 1024
        )
        self.assertGreaterEqual(report["duAllocatedKiB"], 1)
        self.assertEqual(
            report["baselineComparison"], {"status": "not-requested"}
        )
        self.assertEqual(report["signingStage"], "unverified")
        self.assertEqual(report["compression"], "unverified")

    def test_missing_core_is_rejected(self):
        app, core, _ = build_bundle(self.root)
        core.unlink()
        report_path = self.root / "missing-core.json"

        result = run_tool("--app", str(app), "--out", str(report_path))

        self.assertEqual(result.returncode, 1)
        self.assertIn("core", result.stderr.lower())
        self.assertFalse(report_path.exists())

    def test_symlinked_core_is_rejected(self):
        app, core, _ = build_bundle(self.root)
        outside_core = self.root / "outside-core"
        write_macho(outside_core, 1000)
        core.unlink()
        os.symlink(outside_core, core)

        result = run_tool("--app", str(app))

        self.assertEqual(result.returncode, 1)
        self.assertIn("symlink", result.stderr.lower())

    def test_wrong_basis_refuses_comparison(self):
        app, core, core_data = build_bundle(self.root)
        baseline_dmg = self.root / "baseline.dmg"
        baseline_dmg.write_bytes(b"D" * 4096)
        baseline_path = self.root / "baseline.json"

        baseline_result = run_tool(
            "--app",
            str(app),
            "--dmg",
            str(baseline_dmg),
            "--signing-stage",
            "developer-id",
            "--compression",
            "UDZO",
            "--out",
            str(baseline_path),
        )
        self.assertEqual(baseline_result.returncode, 0, baseline_result.stderr)

        current_path = self.root / "current.json"

        with self.subTest(basis="signing stage"):
            result = run_tool(
                "--app",
                str(app),
                "--dmg",
                str(baseline_dmg),
                "--signing-stage",
                "adhoc",
                "--compression",
                "UDZO",
                "--baseline",
                str(baseline_path),
                "--out",
                str(current_path),
            )
            self.assertEqual(result.returncode, 2, result.stderr)
            comparison = load_json(current_path)["baselineComparison"]
            self.assertEqual(comparison["status"], "not-comparable")
            self.assertIn("signing stage", " ".join(comparison["reasons"]))
            self.assertEqual(comparison["metrics"], {})
            self.assertIn("appBytes", comparison["notCompared"])
            self.assertIn("dmgBytes", comparison["notCompared"])

        with self.subTest(basis="compression"):
            result = run_tool(
                "--app",
                str(app),
                "--dmg",
                str(baseline_dmg),
                "--signing-stage",
                "developer-id",
                "--compression",
                "ULFO",
                "--baseline",
                str(baseline_path),
                "--out",
                str(current_path),
            )
            self.assertEqual(result.returncode, 2, result.stderr)
            comparison = load_json(current_path)["baselineComparison"]
            self.assertEqual(comparison["status"], "not-comparable")
            self.assertIn("compression", " ".join(comparison["reasons"]))
            self.assertIn("appBytes", comparison["metrics"])
            self.assertNotIn("dmgBytes", comparison["metrics"])
            self.assertIn("dmgBytes", comparison["notCompared"])

        # Keep the current file the same size but change its content, so only
        # the core digest makes the baseline unusable.
        changed = bytearray(core_data)
        changed[-1] ^= 0xFF
        core.write_bytes(bytes(changed))

        with self.subTest(basis="core digest"):
            result = run_tool(
                "--app",
                str(app),
                "--dmg",
                str(baseline_dmg),
                "--signing-stage",
                "developer-id",
                "--compression",
                "UDZO",
                "--baseline",
                str(baseline_path),
                "--out",
                str(current_path),
            )
            self.assertEqual(result.returncode, 2, result.stderr)
            comparison = load_json(current_path)["baselineComparison"]
            self.assertEqual(comparison["status"], "not-comparable")
            self.assertIn("core SHA-256", " ".join(comparison["reasons"]))
            self.assertEqual(comparison["metrics"], {})

    def test_comparable_baseline_reports_real_deltas(self):
        app, core, _ = build_bundle(self.root)
        info_size = (app / "Contents" / "Info.plist").stat().st_size
        baseline_app = 1700 + info_size
        current_app = 1600 + info_size
        baseline_dmg = self.root / "baseline.dmg"
        baseline_dmg.write_bytes(b"D" * 4096)
        baseline_path = self.root / "baseline.json"

        baseline_result = run_tool(
            "--app",
            str(app),
            "--dmg",
            str(baseline_dmg),
            "--signing-stage",
            "developer-id",
            "--compression",
            "UDZO",
            "--out",
            str(baseline_path),
        )
        self.assertEqual(baseline_result.returncode, 0, baseline_result.stderr)

        # Shrink the resource file by 100 bytes and the DMG by 2048 bytes.
        (app / "Contents" / "Resources" / "asset.bin").write_bytes(b"R" * 100)
        current_dmg = self.root / "current.dmg"
        current_dmg.write_bytes(b"D" * 2048)
        current_path = self.root / "current.json"

        result = run_tool(
            "--app",
            str(app),
            "--dmg",
            str(current_dmg),
            "--signing-stage",
            "developer-id",
            "--compression",
            "UDZO",
            "--baseline",
            str(baseline_path),
            "--out",
            str(current_path),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        report = load_json(current_path)
        comparison = report["baselineComparison"]
        self.assertEqual(comparison["status"], "compared")
        self.assertTrue(comparison["basis"]["core"]["match"])
        self.assertTrue(comparison["basis"]["arch"]["match"])
        self.assertTrue(comparison["basis"]["mainExecutableArch"]["match"])
        self.assertTrue(comparison["basis"]["signingStage"]["match"])
        self.assertTrue(comparison["basis"]["compression"]["match"])

        self.assertEqual(report["appBytes"], current_app)
        self.assertEqual(report["clientBytes"], 600 + info_size)
        app_metric = comparison["metrics"]["appBytes"]
        self.assertEqual(app_metric["baseline"], baseline_app)
        self.assertEqual(app_metric["current"], current_app)
        self.assertEqual(app_metric["deltaBytes"], -100)
        self.assertEqual(
            app_metric["percentOfBaseline"],
            round(current_app * 100.0 / baseline_app, 2),
        )

        dmg_metric = comparison["metrics"]["dmgBytes"]
        self.assertEqual(dmg_metric["baseline"], 4096)
        self.assertEqual(dmg_metric["current"], 2048)
        self.assertEqual(dmg_metric["deltaBytes"], -2048)
        self.assertEqual(dmg_metric["percentOfBaseline"], 50.0)
        self.assertEqual(comparison["notCompared"], [])

    def test_main_executable_arch_mismatch_refuses_comparison(self):
        app, core, _ = build_bundle(self.root)
        baseline_path = self.root / "baseline-main-arch.json"
        baseline_result = run_tool(
            "--app",
            str(app),
            "--signing-stage",
            "developer-id",
            "--out",
            str(baseline_path),
        )
        self.assertEqual(baseline_result.returncode, 0, baseline_result.stderr)

        write_macho(
            app / "Contents" / "MacOS" / "Test",
            500,
            MACHO_X86_64_HEADER,
        )

        current_path = self.root / "current-main-arch.json"
        result = run_tool(
            "--app",
            str(app),
            "--signing-stage",
            "developer-id",
            "--baseline",
            str(baseline_path),
            "--out",
            str(current_path),
        )

        self.assertEqual(result.returncode, 2, result.stderr)
        comparison = load_json(current_path)["baselineComparison"]
        self.assertEqual(comparison["status"], "not-comparable")
        self.assertFalse(comparison["basis"]["mainExecutableArch"]["match"])
        self.assertIn(
            "main executable architecture",
            " ".join(comparison["reasons"]),
        )
        self.assertEqual(comparison["metrics"], {})

    def test_baseline_without_dmg_does_not_invent_dmg_delta(self):
        app, core, _ = build_bundle(self.root)
        baseline_path = self.root / "baseline-app-only.json"

        baseline_result = run_tool(
            "--app",
            str(app),
            "--signing-stage",
            "developer-id",
            "--out",
            str(baseline_path),
        )
        self.assertEqual(baseline_result.returncode, 0, baseline_result.stderr)

        current_dmg = self.root / "current.dmg"
        current_dmg.write_bytes(b"D" * 2048)
        current_path = self.root / "current.json"
        result = run_tool(
            "--app",
            str(app),
            "--dmg",
            str(current_dmg),
            "--signing-stage",
            "developer-id",
            "--baseline",
            str(baseline_path),
            "--out",
            str(current_path),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        comparison = load_json(current_path)["baselineComparison"]
        self.assertEqual(comparison["status"], "partial")
        self.assertIn("appBytes", comparison["metrics"])
        self.assertNotIn("dmgBytes", comparison["metrics"])
        self.assertIn("dmgBytes", comparison["notCompared"])
        self.assertIn("baseline dmgBytes", " ".join(comparison["reasons"]))


if __name__ == "__main__":
    unittest.main()
