#!/usr/bin/env python3
"""Tests for macos/Scripts/audit-bundle.sh.

Fixtures are disposable bundles compiled for arm64 (and, when the toolchain
allows it, a cross-compiled x86_64 slice) in a temporary directory. No real
app, core or signing material is used.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "audit-bundle.sh"

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Test</string>
</dict></plist>
"""

CLEAN_PBXPROJ = """// !$*UTF8*$!
{
    archiveVersion = 1;
    objects = {
    };
    rootObject = 000000000000000000000000;
}
"""

CLEAN_WORKFLOW = """name: clean
on: [push]
jobs:
  build:
    runs-on: macos-26
    steps:
      - run: xcodebuild -version
"""


def run_tool(*args, env=None):
    return subprocess.run(
        ["bash", str(SCRIPT), *args],
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )


def write_source(path, body):
    path.write_text(body, encoding="utf-8")
    return path


def compile_macho(source, output, arch="arm64", minos="13.0", extra=()):
    return subprocess.run(
        [
            "clang",
            "-arch",
            arch,
            "-mmacosx-version-min=" + minos,
            "-Wl,-headerpad_max_install_names",
            "-o",
            str(output),
            str(source),
            *extra,
        ],
        check=False,
        capture_output=True,
        text=True,
    )


def compile_dylib(source, output, arch="arm64", minos="13.0"):
    return subprocess.run(
        [
            "clang",
            "-arch",
            arch,
            "-mmacosx-version-min=" + minos,
            "-Wl,-headerpad_max_install_names",
            "-dynamiclib",
            "-install_name",
            "@rpath/libfoo.dylib",
            "-o",
            str(output),
            str(source),
        ],
        check=False,
        capture_output=True,
        text=True,
    )


class AuditBundleTests(unittest.TestCase):
    def setUp(self):
        self._temporary = tempfile.TemporaryDirectory()
        self.root = Path(self._temporary.name)

    def tearDown(self):
        self._temporary.cleanup()

    def build_app(
        self,
        exe_arch="arm64",
        exe_minos="13.0",
        core_arch="arm64",
        core_minos="13.0",
        lock_arch=None,
    ):
        app = self.root / "Test.app"
        macos = app / "Contents" / "MacOS"
        macos.mkdir(parents=True)
        (app / "Contents" / "Info.plist").write_text(
            INFO_PLIST, encoding="utf-8"
        )
        main_c = write_source(self.root / "main.c", "int main(void) { return 0; }\n")
        core_c = write_source(
            self.root / "core.c", "int main(void) { return 0; }\n"
        )
        result = compile_macho(
            main_c, macos / "Test", arch=exe_arch, minos=exe_minos
        )
        if result.returncode != 0:
            self.skipTest("cannot compile fixture: " + result.stderr)
        result = compile_macho(
            core_c, macos / "zju-connect", arch=core_arch, minos=core_minos
        )
        if result.returncode != 0:
            self.skipTest("cannot compile core fixture: " + result.stderr)
        os.chmod(macos / "zju-connect", 0o755)
        core_sha = subprocess.run(
            ["shasum", "-a", "256", str(macos / "zju-connect")],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.split()[0]
        lock = self.root / "CoreBinary.lock.json"
        lock.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "arch": lock_arch or core_arch,
                    "binary": {
                        "sha256": core_sha,
                        "minOS": core_minos,
                    },
                }
            ),
            encoding="utf-8",
        )
        return app, lock, macos / "zju-connect"

    def test_passes_for_thin_x86_64_bundle_with_arch_option(self):
        app, lock, _ = self.build_app(exe_arch="x86_64", core_arch="x86_64")
        result = run_tool(
            "--app", str(app), "--lock", str(lock), "--arch", "x86_64"
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("AUDIT PASS", result.stdout)
        self.assertIn("arch: x86_64", result.stdout)
        self.assertIn("core: Contents/MacOS/zju-connect", result.stdout)
        self.assertIn("lockCheck: sha256=", result.stdout)

    def test_fails_when_otool_cannot_read_macho(self):
        app, lock, _ = self.build_app()
        tools = self.root / "tools"
        tools.mkdir()
        otool = tools / "otool"
        env = os.environ.copy()
        env["PATH"] = str(tools) + os.pathsep + env["PATH"]
        for option, message in (("-l", "runtime search paths"), ("-L", "dependencies")):
            with self.subTest(option=option):
                otool.write_text(
                    f'#!/bin/bash\n[ "$1" != "{option}" ] || exit 1\nexec /usr/bin/otool "$@"\n',
                    encoding="utf-8",
                )
                otool.chmod(0o755)
                result = run_tool("--app", str(app), "--lock", str(lock), env=env)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(f"cannot read Mach-O {message}", result.stdout)
                self.assertIn("AUDIT FAIL", result.stdout)

    def test_rejects_arm64_bundle_when_auditing_x86_64(self):
        app, lock, _ = self.build_app()
        result = run_tool(
            "--app", str(app), "--lock", str(lock), "--arch", "x86_64"
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "main executable is not a thin x86_64 binary", result.stdout
        )
        self.assertIn("core is not a thin x86_64 binary", result.stdout)
        self.assertIn(
            "lock architecture arm64 does not match --arch x86_64",
            result.stdout,
        )

    def test_rejects_x86_64_bundle_when_auditing_arm64(self):
        app, lock, _ = self.build_app(exe_arch="x86_64", core_arch="x86_64")
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "main executable is not a thin arm64 binary", result.stdout
        )
        self.assertIn("core is not a thin arm64 binary", result.stdout)
        self.assertIn(
            "lock architecture x86_64 does not match --arch arm64",
            result.stdout,
        )

    def test_rejects_unsupported_arch_option(self):
        result = run_tool("--arch", "universal")
        self.assertEqual(result.returncode, 2)
        self.assertIn("unsupported --arch", result.stderr)

    def test_passes_for_thin_arm64_bundle_and_matching_lock(self):
        app, lock, _ = self.build_app()
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("AUDIT PASS", result.stdout)
        self.assertIn("archs: arm64", result.stdout)
        self.assertIn("core: Contents/MacOS/zju-connect", result.stdout)
        self.assertIn("lockCheck: sha256=", result.stdout)

    def test_allows_universal_sparkle_framework_and_checks_the_arm64_slice(self):
        app, lock, _ = self.build_app()
        framework = app / "Contents/Frameworks/Sparkle.framework"
        framework.mkdir(parents=True)
        executable = framework / "Autoupdate"
        source = self.root / "main.c"
        slices = [self.root / "sparkle-x86", self.root / "sparkle-arm"]
        result = compile_macho(source, slices[0], arch="x86_64")
        self.assertEqual(result.returncode, 0, result.stderr)

        for minos, expected in [("13.0", 0), ("14.0", 1)]:
            with self.subTest(minos=minos):
                result = compile_macho(source, slices[1], minos=minos)
                self.assertEqual(result.returncode, 0, result.stderr)
                subprocess.run(["lipo", "-create", *map(str, slices), "-output", str(executable)], check=True)
                result = run_tool("--app", str(app), "--lock", str(lock))
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                if expected != 0:
                    self.assertIn("minimum macOS 14.0 is newer than --max-minos 13.0", result.stdout)

    def test_checks_sparkle_x86_64_slice_minos(self):
        app, lock, _ = self.build_app(exe_arch="x86_64", core_arch="x86_64")
        framework = app / "Contents/Frameworks/Sparkle.framework"
        framework.mkdir(parents=True)
        executable = framework / "Autoupdate"
        source = self.root / "main.c"
        slices = [self.root / "sparkle-x86", self.root / "sparkle-arm"]
        result = compile_macho(source, slices[1], arch="arm64")
        if result.returncode != 0:
            self.skipTest("cannot compile arm64 slice: " + result.stderr)
        result = compile_macho(source, slices[0], arch="x86_64")
        if result.returncode != 0:
            self.skipTest("cannot compile x86_64 slice: " + result.stderr)

        for minos, expected in [("13.0", 0), ("14.0", 1)]:
            with self.subTest(minos=minos):
                result = compile_macho(
                    source, slices[0], arch="x86_64", minos=minos
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                subprocess.run(
                    ["lipo", "-create", *map(str, slices), "-output", str(executable)],
                    check=True,
                )
                result = run_tool(
                    "--app", str(app), "--lock", str(lock), "--arch", "x86_64"
                )
                self.assertEqual(
                    result.returncode, expected, result.stdout + result.stderr
                )
                if expected != 0:
                    self.assertIn(
                        "minimum macOS 14.0 is newer than --max-minos 13.0",
                        result.stdout,
                    )

    def test_reports_missing_core(self):
        app, lock, core = self.build_app()
        core.unlink()
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("pinned core is missing", result.stdout)
        self.assertIn("AUDIT FAIL", result.stdout)

    def test_reports_lock_sha_mismatch(self):
        app, lock, _ = self.build_app()
        data = json.loads(lock.read_text(encoding="utf-8"))
        data["binary"]["sha256"] = "0" * 64
        lock.write_text(json.dumps(data), encoding="utf-8")
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("core SHA-256 does not match lock", result.stdout)

    def test_reports_extra_arch(self):
        app, lock, _ = self.build_app(core_arch="x86_64")
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("not a thin arm64 binary", result.stdout)

    def test_reports_minos_newer_than_limit(self):
        app, lock, _ = self.build_app(exe_minos="14.0")
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("newer than --max-minos 13.0", result.stdout)

    def test_reports_non_arm64_main_executable(self):
        app, lock, _ = self.build_app(exe_arch="x86_64")
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn(
            "main executable is not a thin arm64 binary", result.stdout
        )

    def test_reports_qt_framework_and_translation(self):
        app, lock, _ = self.build_app()
        qt_framework = (
            app
            / "Contents"
            / "Frameworks"
            / "QtCore.framework"
            / "Versions"
            / "A"
        )
        qt_framework.mkdir(parents=True)
        (qt_framework / "QtCore").write_bytes(b"not really Qt")
        translations = app / "Contents" / "Resources" / "translations"
        translations.mkdir(parents=True)
        (translations / "qtbase_zh_CN.qm").write_bytes(b"qm")
        (app / "Contents" / "Resources" / "qt.conf").write_text(
            "[Paths]\n", encoding="utf-8"
        )
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("QtCore.framework", result.stdout)
        self.assertIn("qtbase_zh_CN.qm", result.stdout)
        self.assertIn("qt.conf", result.stdout)

    def test_reports_symlink_escaping_the_bundle(self):
        app, lock, _ = self.build_app()
        resources = app / "Contents" / "Resources"
        resources.mkdir()
        os.symlink("/etc/hosts", resources / "hosts-link")
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("symlink escapes the bundle", result.stdout)

    def test_reports_development_paths(self):
        app, lock, _ = self.build_app()
        venv = (
            app
            / "Contents"
            / "Resources"
            / "venv"
            / "lib"
            / "python3.14"
            / "site-packages"
        )
        venv.mkdir(parents=True)
        (venv / "helper.py").write_text("x = 1\n", encoding="utf-8")
        executable = app / "Contents" / "MacOS" / "Test"
        subprocess.run(
            [
                "install_name_tool",
                "-change",
                "/usr/lib/libSystem.B.dylib",
                "/tmp/ez4connect-venv/lib/libSystem.B.dylib",
                str(executable),
            ],
            check=True,
            capture_output=True,
        )
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("development artifact inside bundle", result.stdout)
        self.assertIn("build-host path", result.stdout)

    def test_reports_homebrew_dependency(self):
        app, lock, _ = self.build_app()
        executable = app / "Contents" / "MacOS" / "Test"
        subprocess.run(
            [
                "install_name_tool",
                "-change",
                "/usr/lib/libSystem.B.dylib",
                "/opt/homebrew/lib/libSystem.B.dylib",
                str(executable),
            ],
            check=True,
            capture_output=True,
        )
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("build-host path", result.stdout)

    def test_reports_unresolved_rpath(self):
        app, lock, _ = self.build_app()
        executable = app / "Contents" / "MacOS" / "Test"
        subprocess.run(
            [
                "install_name_tool",
                "-add_rpath",
                "@executable_path/../Frameworks",
                str(executable),
            ],
            check=True,
            capture_output=True,
        )
        subprocess.run(
            [
                "install_name_tool",
                "-change",
                "/usr/lib/libSystem.B.dylib",
                "@rpath/libmissing.dylib",
                str(executable),
            ],
            check=True,
            capture_output=True,
        )
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 1)
        self.assertIn("unresolved @rpath dependency", result.stdout)

    def test_resolves_bundle_rpath_dependency(self):
        app, lock, _ = self.build_app()
        frameworks = app / "Contents" / "Frameworks"
        frameworks.mkdir()
        foo_c = write_source(
            self.root / "foo.c", "int foo(void) { return 7; }\n"
        )
        result = compile_dylib(foo_c, frameworks / "libfoo.dylib")
        if result.returncode != 0:
            self.skipTest("cannot compile dylib fixture: " + result.stderr)
        main_c = write_source(
            self.root / "main-rpath.c",
            "extern int foo(void);\nint main(void) { return foo(); }\n",
        )
        result = compile_macho(
            main_c,
            app / "Contents" / "MacOS" / "Test",
            extra=(
                "-L",
                str(frameworks),
                "-lfoo",
                "-Wl,-rpath,@executable_path/../Frameworks",
            ),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        result = run_tool("--app", str(app), "--lock", str(lock))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("libfoo.dylib [bundle]", result.stdout)

    def test_scans_xcode_project_and_workflow_inputs(self):
        pbx = self.root / "project.pbxproj"
        pbx.write_text(CLEAN_PBXPROJ, encoding="utf-8")
        workflow = self.root / "ci.yml"
        workflow.write_text(CLEAN_WORKFLOW, encoding="utf-8")

        result = run_tool(
            "--project", str(pbx), "--workflow", str(workflow)
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("checked Xcode project", result.stdout)
        self.assertIn("checked workflow", result.stdout)

        pbx.write_text(CLEAN_PBXPROJ + "OTHER_LDFLAGS = -lQt6Core;\n")
        result = run_tool(
            "--project", str(pbx), "--workflow", str(workflow)
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("Qt build/link input", result.stdout)

        pbx.write_text(CLEAN_PBXPROJ, encoding="utf-8")
        workflow.write_text(
            CLEAN_WORKFLOW + "      - uses: jurplel/install-qt-action@v4\n",
            encoding="utf-8",
        )
        result = run_tool(
            "--project", str(pbx), "--workflow", str(workflow)
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("Qt build/link input", result.stdout)

    def test_report_is_not_overwritten_without_force(self):
        app, lock, _ = self.build_app()
        report = self.root / "audit.txt"
        result = run_tool(
            "--app", str(app), "--lock", str(lock), "--report", str(report)
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        first = report.read_text(encoding="utf-8")
        self.assertIn("AUDIT PASS", first)

        result = run_tool(
            "--app", str(app), "--lock", str(lock), "--report", str(report)
        )
        self.assertEqual(result.returncode, 2)
        self.assertEqual(report.read_text(encoding="utf-8"), first)

        result = run_tool(
            "--app",
            str(app),
            "--lock",
            str(lock),
            "--report",
            str(report),
            "--force",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("AUDIT PASS", report.read_text(encoding="utf-8"))

    def test_requires_a_source(self):
        result = run_tool()
        self.assertEqual(result.returncode, 2)
        self.assertIn("at least one of", result.stderr)


if __name__ == "__main__":
    unittest.main()
