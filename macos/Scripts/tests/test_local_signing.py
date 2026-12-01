#!/usr/bin/env python3
"""用独立临时钥匙串和真实系统工具验证固定发行签名，不访问用户凭据。"""

import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "local-signing.sh"
PACKAGE_SCRIPT = SCRIPT.with_name("package-release.sh")
REPO = SCRIPT.parents[2]
IDENTIFIER = "org.example.lianzhou-signing-fixture"


def run(*args, cwd=None):
    return subprocess.run(args, cwd=cwd, capture_output=True, text=True, check=False)


def checked(*args):
    result = run(*map(str, args))
    if result.returncode:
        raise AssertionError(result.stdout + result.stderr)
    return result


def keychain_search_list():
    entries = []
    for line in checked("security", "list-keychains", "-d", "user").stdout.splitlines():
        entry = line.strip()
        if entry.startswith('"') and entry.endswith('"'):
            entry = entry[1:-1]
        if entry:
            entries.append(entry)
    return entries


def restore_keychain_search_list(entries):
    checked("security", "list-keychains", "-d", "user", "-s", *entries)


def copy_script(root):
    scripts = root / "macos/Scripts"
    scripts.mkdir(parents=True)
    (root / "macos/Config").mkdir()
    script = scripts / SCRIPT.name
    shutil.copy2(SCRIPT, script)
    return script


def create_keychain(path):
    # 随机口令只用于当前测试的临时钥匙串，不打印、不读取用户密码。
    passphrase = secrets.token_hex(24)
    checked("security", "create-keychain", "-p", passphrase, path)
    checked("security", "unlock-keychain", "-p", passphrase, path)
    checked("security", "set-keychain-settings", "-lut", "3600", path)


def write_info(bundle, executable, identifier, framework=False):
    info = bundle / ("Resources/Info.plist" if framework else "Contents/Info.plist")
    info.parent.mkdir(parents=True, exist_ok=True)
    info.write_bytes(plistlib.dumps({
        "CFBundleExecutable": executable,
        "CFBundleIdentifier": identifier,
        "CFBundleName": executable,
        "CFBundleVersion": "1",
        "CFBundlePackageType": "FMWK" if framework else "APPL",
    }))


class LocalSigningTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="lianzhou-signing-tests-")
        cls.root = Path(cls.temporary.name)
        cls.keychain = cls.root / "signing.keychain-db"
        try:
            cls.script = copy_script(cls.root / "source")
            cls.certificate = cls.script.parent.parent / "Config/LocalSigning.cer"
            create_keychain(cls.keychain)
            checked("bash", cls.script, "init", "--keychain", cls.keychain)
            fingerprint = checked(
                "openssl", "x509", "-inform", "DER", "-in", cls.certificate,
                "-noout", "-fingerprint", "-sha1",
            ).stdout.strip().split("=")[-1]
            cls.fingerprint = fingerprint.replace(":", "").lower()
            # Sparkle 上游的辅助进程是双架构，测试也必须覆盖每个切片。
            source = cls.root / "helpers.c"
            source.write_text("int main(void) { return 0; }\n", encoding="utf-8")
            library = cls.root / "library.c"
            library.write_text("int fixture(void) { return 1; }\n", encoding="utf-8")
            executables, libraries = [], []
            for arch in ("arm64", "x86_64"):
                executable = cls.root / f"helper-{arch}"
                dylib = cls.root / f"library-{arch}"
                checked("clang", "-arch", arch, "-mmacosx-version-min=13.0",
                        "-o", executable, source)
                checked("clang", "-arch", arch, "-mmacosx-version-min=13.0",
                        "-dynamiclib", "-o", dylib, library)
                executables.append(executable)
                libraries.append(dylib)
            cls.helper = cls.root / "helper"
            cls.library = cls.root / "library"
            checked("lipo", "-create", *executables, "-output", cls.helper)
            checked("lipo", "-create", *libraries, "-output", cls.library)
            cls.resolve_codesign_search_list()
        except BaseException:
            run("security", "delete-keychain", str(cls.keychain))
            cls.temporary.cleanup()
            raise

    @classmethod
    def tearDownClass(cls):
        result = run("security", "delete-keychain", str(cls.keychain))
        cls.temporary.cleanup()
        if result.returncode:
            raise AssertionError("删除测试钥匙串失败：" + result.stderr)

    @classmethod
    def resolve_codesign_search_list(cls):
        # macOS 26 的 codesign 即使收到 --keychain，也只从用户钥匙串搜索列表解析身份。
        # 先做一次真实签名探针确认本机行为；只有探针确实失败时才临时加入测试钥匙串，
        # 并用类清理恢复原列表，避免在正常系统上改动用户搜索列表。
        probe = cls.root / "codesign-probe"
        shutil.copy2(cls.helper, probe)
        command = (
            "codesign", "--force", "--sign", cls.fingerprint,
            "--keychain", str(cls.keychain), "--timestamp=none",
            "--identifier", "org.example.lianzhou-signing-probe", str(probe),
        )
        result = run(*command)
        if result.returncode == 0:
            return
        probe_error = result.stdout + result.stderr
        if "no identity found" not in result.stderr:
            raise AssertionError("codesign 签名探针失败：" + probe_error)
        original = keychain_search_list()
        if not original:
            raise AssertionError(
                "codesign 找不到临时身份，且用户钥匙串搜索列表为空，无法安全地临时加入："
                + probe_error
            )
        if str(cls.keychain) not in original:
            checked("security", "list-keychains", "-d", "user", "-s",
                    str(cls.keychain), *original)
            cls.addClassCleanup(restore_keychain_search_list, original)
            print(
                "codesign 探针报错后已把临时钥匙串加入用户搜索列表："
                + probe_error.strip(),
                file=sys.stderr,
            )
        result = run(*command)
        if result.returncode:
            raise AssertionError(
                "临时钥匙串加入搜索列表后 codesign 仍找不到身份；搜索列表："
                + " ".join(original) + "\n" + result.stdout + result.stderr
            )

    def setUp(self):
        self.temporary_case = tempfile.TemporaryDirectory(dir=self.root)
        self.case = Path(self.temporary_case.name)
        self.keychains = []

    def tearDown(self):
        for keychain in self.keychains:
            result = run("security", "delete-keychain", str(keychain))
            self.assertEqual(result.returncode, 0, result.stderr)
        self.temporary_case.cleanup()

    def extra_keychain(self):
        keychain = self.case / f"extra-{len(self.keychains)}.keychain-db"
        self.keychains.append(keychain)
        create_keychain(keychain)
        return keychain

    def signing(self, command, *options, script=None, keychain=None):
        return run("bash", str(script or self.script), command,
                   "--keychain", str(keychain or self.keychain), *map(str, options))

    def build_app(self, name="Test", arch="arm64", value=0):
        app = self.case / f"{name}.app"
        macos = app / "Contents/MacOS"
        macos.mkdir(parents=True)
        (app / "Contents/Resources").mkdir()
        (app / "Contents/Resources/version.txt").write_text(str(value))
        write_info(app, "Test", IDENTIFIER)
        source = self.case / f"{name}.c"
        source.write_text(f"int main(void) {{ return {value}; }}\n", encoding="utf-8")
        checked("clang", "-arch", arch, "-mmacosx-version-min=13.0",
                "-o", macos / "Test", source)
        shutil.copy2(macos / "Test", macos / "zju-connect")

        framework = app / "Contents/Frameworks/Sparkle.framework"
        version = framework / "Versions/B"
        version.mkdir(parents=True)
        write_info(version, "Sparkle", "org.example.Sparkle", framework=True)
        shutil.copy2(self.library, version / "Sparkle")
        shutil.copy2(self.helper, version / "Autoupdate")
        for component, executable in (
            ("Updater.app", "Updater"),
            ("XPCServices/Downloader.xpc", "Downloader"),
            ("XPCServices/Installer.xpc", "Installer"),
        ):
            bundle = version / component
            binary = bundle / f"Contents/MacOS/{executable}"
            binary.parent.mkdir(parents=True)
            write_info(bundle, executable, f"org.example.{executable}")
            shutil.copy2(self.helper, binary)
        (framework / "Versions/Current").symlink_to("B")
        for item in ("Sparkle", "Resources", "Autoupdate", "Updater.app", "XPCServices"):
            (framework / item).symlink_to(f"Versions/Current/{item}")
        return app

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_init_keeps_existing_identity_and_public_pin(self):
        before = self.certificate.read_bytes()
        self.assert_success(self.signing("init"))
        self.assertEqual(self.certificate.read_bytes(), before)
        self.assert_success(self.signing("check"))
        self.assertEqual(list(self.certificate.parent.iterdir()), [self.certificate])
        self.assertEqual(self.certificate.stat().st_mode & 0o777, 0o644)

    def test_certificate_without_private_key_fails_without_replacing_pin_or_app(self):
        empty = self.extra_keychain()
        checked("security", "add-certificates", "-k", empty, self.certificate)
        before = self.certificate.read_bytes()
        app = self.build_app()
        binary = app / "Contents/MacOS/Test"
        binary_before = binary.read_bytes()
        for command, options in (("check", ()), ("init", ()), ("sign", ("--app", app))):
            with self.subTest(command=command):
                result = self.signing(command, *options, keychain=empty)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("缺少固定证书对应的私钥", result.stderr)
                self.assertEqual(self.certificate.read_bytes(), before)
                self.assertEqual(binary.read_bytes(), binary_before)

    def test_different_certificate_with_same_name_is_rejected(self):
        other = copy_script(self.case / "other")
        keychain = self.extra_keychain()
        self.assert_success(self.signing("init", script=other, keychain=keychain))
        different = other.parent.parent / "Config/LocalSigning.cer"
        self.assertNotEqual(different.read_bytes(), self.certificate.read_bytes())
        result = self.signing("check", keychain=keychain)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("缺少固定证书对应的私钥", result.stderr)

    def test_missing_pin_requires_explicit_initialization_and_never_rotates_existing_key(self):
        script = copy_script(self.case / "missing-pin")
        certificate = script.parent.parent / "Config/LocalSigning.cer"
        for command, options in (("check", ()), ("sign", ("--app", self.case / "Missing.app"))):
            result = self.signing(command, *options, script=script)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("缺少固定公有证书", result.stderr)
            self.assertFalse(certificate.exists())
        result = self.signing("init", script=script)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("已有同名证书", result.stderr)
        self.assertFalse(certificate.exists())

    def test_rejects_noncanonical_public_certificate(self):
        script = copy_script(self.case / "invalid-pin")
        certificate = script.parent.parent / "Config/LocalSigning.cer"
        certificate.write_bytes(self.certificate.read_bytes() + b"not a certificate")
        result = self.signing("check", script=script)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("纯公有 DER 证书", result.stderr)

    def test_different_contents_and_architectures_share_certificate_and_designated_requirement(self):
        requirements, hashes = [], []
        for name, arch, value in (("First", "arm64", 1), ("Next", "arm64", 2), ("Intel", "x86_64", 3)):
            app = self.build_app(name=name, arch=arch, value=value)
            self.assert_success(self.signing("sign", "--app", app))
            requirement = checked("codesign", "-d", "-r-", app).stdout.strip()
            requirements.append(requirement)
            self.assertIn(f'certificate leaf = H"{self.fingerprint}"', requirement)
            self.assertNotIn("cdhash", requirement)
            display = checked("codesign", "-d", "--verbose=4", app)
            hashes.append(re.search(r"^CDHash=(.+)$", display.stderr, re.M).group(1))
            checked("codesign", "--verify", "--deep", "--strict", "--all-architectures",
                    "-R", "=" + requirements[0].removeprefix("designated => "), app)
            # 只靠公有 pin 就能验签，不要求打包私钥。
            self.assert_success(self.signing("verify", "--app", app, keychain=self.case / "absent.keychain-db"))
        self.assertEqual(len(set(requirements)), 1)
        self.assertEqual(len(set(hashes)), 3)

    def test_preserves_nested_entitlements_and_runtime_flags(self):
        app = self.build_app()
        downloader = app / "Contents/Frameworks/Sparkle.framework/XPCServices/Downloader.xpc"
        entitlements = self.case / "entitlements.plist"
        expected = {"com.apple.security.app-sandbox": True}
        entitlements.write_bytes(plistlib.dumps(expected))
        checked("codesign", "--force", "--sign", "-", "--options", "runtime",
                "--entitlements", entitlements, downloader)
        self.assert_success(self.signing("sign", "--app", app))
        actual = checked("codesign", "-d", "--entitlements", "-", "--xml", downloader)
        self.assertEqual(plistlib.loads(actual.stdout.encode()), expected)
        display = checked("codesign", "-d", "--verbose=4", downloader)
        self.assertRegex(display.stderr, r"flags=0x[0-9a-f]+\(runtime\)")

    def test_verify_rejects_ad_hoc_and_requirement_without_certificate_constraint(self):
        app = self.build_app()
        self.assert_success(self.signing("sign", "--app", app))
        checked("codesign", "--force", "--sign", "-", app)
        self.assertNotEqual(self.signing("verify", "--app", app).returncode, 0)
        checked("codesign", "--force", "--sign", self.fingerprint,
                "--keychain", self.keychain, "--timestamp=none",
                "-r", f'=designated => identifier "{IDENTIFIER}"', app)
        result = self.signing("verify", "--app", app)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("DR 必须只包含固定标识和证书约束", result.stderr)

    def test_verify_rejects_modified_resources(self):
        app = self.build_app()
        self.assert_success(self.signing("sign", "--app", app))
        (app / "Contents/Resources/version.txt").write_text("tampered")
        self.assertNotEqual(self.signing("verify", "--app", app).returncode, 0)

    def test_private_keys_never_enter_source_or_signed_product(self):
        app = self.build_app()
        self.assert_success(self.signing("sign", "--app", app))
        tracked = checked("git", "-C", REPO, "ls-files", "-z").stdout.split("\0")
        paths = [REPO / name for name in tracked if name]
        paths.extend((self.script.parent.parent.parent).rglob("*"))
        paths.extend(app.rglob("*"))
        private_header = re.compile(b"-----BEGIN (?:RSA |EC |ENCRYPTED )?PRIVATE KEY-----")
        for path in paths:
            if path.is_file():
                self.assertNotIn(path.suffix.lower(), (".key", ".p12", ".pfx"), str(path))
                self.assertIsNone(private_header.search(path.read_bytes()), str(path))
        checked("openssl", "x509", "-inform", "DER", "-in", self.certificate, "-noout")

    def test_release_checks_pinned_identity_before_sparkle_or_output_creation(self):
        scripts = self.case / "macos/Scripts"
        scripts.mkdir(parents=True)
        package = scripts / PACKAGE_SCRIPT.name
        shutil.copy2(PACKAGE_SCRIPT, package)
        # 这个 mock 只覆盖发行入口的失败顺序；所有签名正确性都使用上面的真实工具测试。
        (scripts / SCRIPT.name).write_text(
            '#!/bin/bash\nprintf "固定私钥缺失\\n" >&2\nexit 23\n', encoding="utf-8"
        )
        output = self.case / "release"
        result = run("bash", str(package), "--out", str(output),
                     "--sparkle-bin", str(self.case / "missing-sparkle"))
        self.assertEqual(result.returncode, 23)
        self.assertIn("固定私钥缺失", result.stderr)
        self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
