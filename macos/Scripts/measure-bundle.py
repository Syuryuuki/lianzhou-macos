#!/usr/bin/env python3
"""Measure a macOS .app bundle and optionally compare it with a baseline.

Only the Python standard library is used. Symlinks inside the bundle are
never followed: logical bytes include regular files only, and the pinned core
must be a regular file.

Baseline comparison is only emitted when the core SHA-256, core architecture,
main executable architecture and signing stage match, plus DMG compression
when a DMG size is compared. Metadata that cannot be inferred is reported as
"unverified" unless the caller passes --signing-stage / --compression. Missing
baseline values are reported as not compared instead of being guessed.

Exit codes:
  0  report written; no baseline requested, or comparison was usable/partial
  1  measurement error (invalid path, missing core, unreadable input)
  2  usage error, invalid baseline, or baseline comparison basis mismatch
"""

import argparse
import hashlib
import json
import os
import stat
import subprocess
import sys
from datetime import datetime, timezone

SCHEMA_VERSION = 1
CORE_RELATIVE_PATH = "Contents/MacOS/zju-connect"
UNVERIFIED = "unverified"


class MeasurementError(Exception):
    """A real measurement could not be produced."""


class UsageError(Exception):
    """The caller supplied unusable arguments or baseline data."""


def lstat_regular(path, label):
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        raise MeasurementError("%s not found: %s" % (label, path))
    except OSError as exc:
        raise MeasurementError("cannot stat %s %s: %s" % (label, path, exc))
    if stat.S_ISLNK(info.st_mode):
        raise MeasurementError(
            "%s is a symlink; refusing to follow it: %s" % (label, path)
        )
    if not stat.S_ISREG(info.st_mode):
        raise MeasurementError("%s is not a regular file: %s" % (label, path))
    return info


def sha256_file(path):
    digest = hashlib.sha256()
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        descriptor = os.open(path, flags)
    except OSError as exc:
        raise MeasurementError("cannot open core %s: %s" % (path, exc))
    try:
        while True:
            chunk = os.read(descriptor, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    finally:
        os.close(descriptor)
    return digest.hexdigest()


def lipo_archs(path):
    """Read a Mach-O architecture list with the system lipo tool."""
    try:
        result = subprocess.run(
            ["lipo", "-archs", path],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise MeasurementError("cannot run lipo: %s" % exc)
    if result.returncode != 0:
        return []
    return [arch for arch in result.stdout.split() if arch != "unknown"]


def main_executable(app_path):
    """Resolve CFBundleExecutable with plutil and return its path."""
    info_plist = os.path.join(app_path, "Contents", "Info.plist")
    try:
        result = subprocess.run(
            [
                "plutil",
                "-extract",
                "CFBundleExecutable",
                "raw",
                "-o",
                "-",
                info_plist,
            ],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise MeasurementError("cannot run plutil: %s" % exc)
    if result.returncode != 0:
        raise MeasurementError(
            "cannot read CFBundleExecutable from %s: %s"
            % (info_plist, result.stderr.strip() or "plutil failed")
        )
    name = result.stdout.strip()
    if not name or name in (".", "..") or "/" in name:
        raise MeasurementError("invalid CFBundleExecutable in %s" % info_plist)
    path = os.path.join(app_path, "Contents", "MacOS", name)
    lstat_regular(path, "main executable")
    return path


def sum_regular_files(root):
    """Sum st_size for regular files under root without following symlinks."""
    total = 0
    stack = [root]
    while stack:
        current = stack.pop()
        try:
            entries = list(os.scandir(current))
        except OSError as exc:
            raise MeasurementError("cannot read directory %s: %s" % (current, exc))
        for entry in entries:
            try:
                info = entry.stat(follow_symlinks=False)
            except OSError as exc:
                raise MeasurementError("cannot stat %s: %s" % (entry.path, exc))
            mode = info.st_mode
            if stat.S_ISLNK(mode):
                continue
            if stat.S_ISDIR(mode):
                stack.append(entry.path)
            elif stat.S_ISREG(mode):
                total += info.st_size
    return total


def directory_sizes(app_path):
    contents = os.path.join(app_path, "Contents")
    try:
        entries = list(os.scandir(contents))
    except OSError as exc:
        raise MeasurementError(
            "cannot read app Contents directory %s: %s" % (contents, exc)
        )
    sizes = []
    for entry in entries:
        try:
            info = entry.stat(follow_symlinks=False)
        except OSError as exc:
            raise MeasurementError("cannot stat %s: %s" % (entry.path, exc))
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
            continue
        sizes.append(
            {
                "path": "Contents/" + entry.name,
                "bytes": sum_regular_files(entry.path),
            }
        )
    sizes.sort(key=lambda item: (-item["bytes"], item["path"]))
    return sizes


def du_allocated_kib(app_path):
    try:
        result = subprocess.run(
            ["du", "-skP", app_path],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise MeasurementError("cannot run du: %s" % exc)
    if result.returncode != 0:
        message = result.stderr.strip() or "du exited nonzero"
        raise MeasurementError("du failed for %s: %s" % (app_path, message))
    lines = result.stdout.splitlines()
    if not lines:
        raise MeasurementError("du returned no output for %s" % app_path)
    fields = lines[0].split()
    if not fields:
        raise MeasurementError("cannot parse du output: %r" % lines[0])
    try:
        return int(fields[0])
    except ValueError:
        raise MeasurementError("cannot parse du output: %r" % lines[0])


def metadata_value(value):
    if value is None:
        return UNVERIFIED
    value = str(value).strip()
    return value if value else UNVERIFIED


def metadata_match(current, baseline):
    """Return True/False for a usable match, or None if either side is unverified."""
    current_value = metadata_value(current).strip().lower()
    if not isinstance(baseline, str) or not baseline.strip():
        return None
    baseline_value = baseline.strip().lower()
    if current_value == UNVERIFIED or baseline_value == UNVERIFIED:
        return None
    return current_value == baseline_value


def positive_int(value):
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def make_metric(baseline_bytes, current_bytes):
    return {
        "baseline": baseline_bytes,
        "current": current_bytes,
        "deltaBytes": current_bytes - baseline_bytes,
        "percentOfBaseline": round(current_bytes * 100.0 / baseline_bytes, 2),
    }


def requested_metrics(report):
    metrics = ["appBytes"]
    if report["dmgBytes"] is not None:
        metrics.append("dmgBytes")
    return metrics


def arch_basis(label, current, baseline, reasons):
    baseline_archs = baseline if isinstance(baseline, list) else []
    match = (
        bool(current)
        and bool(baseline_archs)
        and sorted(str(item) for item in current)
        == sorted(str(item) for item in baseline_archs)
    )
    if not current:
        reasons.append("current %s architecture is unverified" % label)
    elif not baseline_archs:
        reasons.append("baseline %s architecture is unverified" % label)
    elif not match:
        reasons.append("%s architecture differs" % label)
    return match, {
        "current": current,
        "baseline": baseline,
        "match": match,
    }


def compare_with_baseline(report, baseline, baseline_path):
    comparison = {
        "baselinePath": baseline_path,
        "status": "not-comparable",
        "basis": {},
        "metrics": {},
        "notCompared": [],
        "reasons": [],
    }
    reasons = comparison["reasons"]
    basis_ok = True

    baseline_core = baseline.get("coreSha256")
    current_core = report["coreSha256"]
    core_match = (
        isinstance(baseline_core, str)
        and bool(baseline_core)
        and baseline_core == current_core
    )
    comparison["basis"]["core"] = {
        "current": current_core,
        "baseline": baseline_core,
        "match": core_match,
    }
    if not isinstance(baseline_core, str) or not baseline_core:
        reasons.append("baseline coreSha256 is unverified")
        basis_ok = False
    elif not core_match:
        reasons.append("core SHA-256 differs")
        basis_ok = False

    arch_match, comparison["basis"]["arch"] = arch_basis(
        "core", report["coreArchs"], baseline.get("coreArchs"), reasons
    )
    if not arch_match:
        basis_ok = False

    main_arch_match, comparison["basis"]["mainExecutableArch"] = arch_basis(
        "main executable",
        report["mainExecutableArchs"],
        baseline.get("mainExecutableArchs"),
        reasons,
    )
    if not main_arch_match:
        basis_ok = False

    signing_match = metadata_match(
        report["signingStage"], baseline.get("signingStage")
    )
    comparison["basis"]["signingStage"] = {
        "current": report["signingStage"],
        "baseline": baseline.get("signingStage"),
        "match": signing_match,
    }
    if signing_match is None:
        reasons.append("signing stage is unverified")
        basis_ok = False
    elif not signing_match:
        reasons.append("signing stage differs")
        basis_ok = False

    if not basis_ok:
        comparison["notCompared"] = requested_metrics(report)
        return comparison

    baseline_app = baseline.get("appBytes")
    if not positive_int(baseline_app):
        reasons.append("baseline appBytes is missing or not positive")
        comparison["notCompared"] = ["appBytes"]
        return comparison

    comparison["metrics"]["appBytes"] = make_metric(
        baseline_app, report["appBytes"]
    )

    if report["dmgBytes"] is None:
        comparison["status"] = "compared"
        return comparison

    baseline_dmg = baseline.get("dmgBytes")
    if not positive_int(baseline_dmg):
        reasons.append(
            "baseline dmgBytes is missing or not positive; DMG size not compared"
        )
        comparison["notCompared"].append("dmgBytes")
        comparison["status"] = "partial"
        return comparison

    compression_match = metadata_match(
        report["compression"], baseline.get("compression")
    )
    comparison["basis"]["compression"] = {
        "current": report["compression"],
        "baseline": baseline.get("compression"),
        "match": compression_match,
    }
    if compression_match is None:
        reasons.append("DMG compression is unverified")
        comparison["notCompared"].append("dmgBytes")
        return comparison
    if not compression_match:
        reasons.append("DMG compression differs")
        comparison["notCompared"].append("dmgBytes")
        return comparison

    comparison["metrics"]["dmgBytes"] = make_metric(
        baseline_dmg, report["dmgBytes"]
    )
    comparison["status"] = "compared"
    return comparison


def measure(app_path, dmg_path, signing_stage, compression):
    app_path = os.path.abspath(app_path)
    if os.path.islink(app_path):
        raise MeasurementError(
            "app path is a symlink; refusing to follow it: %s" % app_path
        )
    if not os.path.isdir(app_path):
        raise MeasurementError(
            "app bundle not found or not a directory: %s" % app_path
        )

    contents = os.path.join(app_path, "Contents")
    if os.path.islink(contents) or not os.path.isdir(contents):
        raise MeasurementError(
            "invalid app bundle (Contents missing or symlinked): %s" % app_path
        )
    macos_dir = os.path.join(contents, "MacOS")
    if os.path.islink(macos_dir) or not os.path.isdir(macos_dir):
        raise MeasurementError(
            "invalid app bundle (Contents/MacOS missing or symlinked): %s"
            % app_path
        )

    core_path = os.path.join(app_path, CORE_RELATIVE_PATH)
    core_info = lstat_regular(core_path, "core")
    core_sha256 = sha256_file(core_path)
    core_archs = lipo_archs(core_path)

    executable_path = main_executable(app_path)
    executable_relative = os.path.relpath(executable_path, app_path).replace(
        os.sep, "/"
    )
    executable_archs = lipo_archs(executable_path)

    app_bytes = sum_regular_files(app_path)
    core_bytes = core_info.st_size
    client_bytes = app_bytes - core_bytes

    dmg_absolute = None
    dmg_bytes = None
    if dmg_path is not None:
        dmg_absolute = os.path.abspath(dmg_path)
        dmg_info = lstat_regular(dmg_absolute, "DMG")
        dmg_bytes = dmg_info.st_size

    du_kib = du_allocated_kib(app_path)

    return {
        "schemaVersion": SCHEMA_VERSION,
        "tool": "measure-bundle.py",
        "generatedAt": datetime.now(timezone.utc)
        .isoformat(timespec="seconds")
        .replace("+00:00", "Z"),
        "appPath": app_path,
        "appBytes": app_bytes,
        "corePath": CORE_RELATIVE_PATH,
        "coreBytes": core_bytes,
        "coreSha256": core_sha256,
        "coreArchs": core_archs,
        "mainExecutablePath": executable_relative,
        "mainExecutableArchs": executable_archs,
        "clientBytes": client_bytes,
        "dmgPath": dmg_absolute,
        "dmgBytes": dmg_bytes,
        "duAllocatedKiB": du_kib,
        "duAllocatedBytes": du_kib * 1024,
        "directories": directory_sizes(app_path),
        "signingStage": metadata_value(signing_stage),
        "compression": metadata_value(compression),
    }


def load_baseline(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            baseline = json.load(handle)
    except OSError as exc:
        raise UsageError("cannot read baseline %s: %s" % (path, exc))
    except json.JSONDecodeError as exc:
        raise UsageError("invalid baseline JSON %s: %s" % (path, exc))
    if not isinstance(baseline, dict):
        raise UsageError("baseline must be a JSON object: %s" % path)
    if baseline.get("schemaVersion") != SCHEMA_VERSION:
        raise UsageError(
            "unsupported baseline schemaVersion %r: %s"
            % (baseline.get("schemaVersion"), path)
        )
    return baseline


def write_report(report, out_path):
    text = json.dumps(report, indent=2, ensure_ascii=False) + "\n"
    if out_path is None:
        sys.stdout.write(text)
        return
    absolute = os.path.abspath(out_path)
    if os.path.islink(absolute):
        raise MeasurementError(
            "output path is a symlink; refusing to follow it: %s" % absolute
        )
    try:
        with open(absolute, "w", encoding="utf-8") as handle:
            handle.write(text)
    except OSError as exc:
        raise MeasurementError("cannot write report %s: %s" % (absolute, exc))


def build_parser():
    parser = argparse.ArgumentParser(
        prog="measure-bundle.py",
        description=(
            "Measure a macOS .app bundle (regular files only, symlinks are "
            "not followed) and optionally compare it with a baseline report."
        ),
        epilog=(
            "Exit codes: 0 success, 1 measurement error, 2 usage error or "
            "unusable baseline comparison."
        ),
    )
    parser.add_argument("--app", required=True, help="path to the .app bundle")
    parser.add_argument("--dmg", help="optional DMG file to report")
    parser.add_argument(
        "--out", help="write the JSON report here instead of stdout"
    )
    parser.add_argument(
        "--baseline", help="previous measure-bundle.py report to compare against"
    )
    parser.add_argument(
        "--signing-stage",
        default=UNVERIFIED,
        help=(
            "signing stage label for baseline matching, for example unsigned, "
            "adhoc or developer-id (default: unverified)"
        ),
    )
    parser.add_argument(
        "--compression",
        default=UNVERIFIED,
        help=(
            "DMG compression label for baseline matching, for example UDZO "
            "(default: unverified)"
        ),
    )
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        report = measure(
            args.app, args.dmg, args.signing_stage, args.compression
        )
        if args.baseline is None:
            report["baselineComparison"] = {"status": "not-requested"}
            exit_code = 0
        else:
            baseline_path = os.path.abspath(args.baseline)
            baseline = load_baseline(baseline_path)
            comparison = compare_with_baseline(
                report, baseline, baseline_path
            )
            report["baselineComparison"] = comparison
            exit_code = 2 if comparison["status"] == "not-comparable" else 0
        write_report(report, args.out)
        return exit_code
    except MeasurementError as exc:
        sys.stderr.write("measure-bundle.py: error: %s\n" % exc)
        return 1
    except UsageError as exc:
        sys.stderr.write("measure-bundle.py: error: %s\n" % exc)
        return 2


if __name__ == "__main__":
    sys.exit(main())
