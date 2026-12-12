#!/usr/bin/env python3
"""Build a reversible patch from this checkout and the approved vendor app."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

from package import make_archive
from patch_runtime import BUNDLE_ID, PLIST, EXECUTABLE as BUNDLE_EXECUTABLE, verify_signature
from prepare import DEPENDENCIES, EXECUTABLE, UPDATER_BUNDLE, prepare, project_setting


TOOLS = Path(__file__).resolve().parent
PROJECT = Path("BetterCmdTab.xcodeproj/project.pbxproj")
PINS = PROJECT.parent / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
ENTITLEMENTS = Path("BetterCmdTab/BetterCmdTab.entitlements")
COMMANDS = ("Инсталлятор.command", "Деинсталлятор.command")
GIT = "/usr/bin/git"
DITTO = "/usr/bin/ditto"
XCRUN = "/usr/bin/xcrun"
GIT_ENV = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_NO_LAZY_FETCH="1")
OFFICIAL_RELEASES = {
    ("26.8", "20261129211504"): (
        "d570e7de4a7fef3ef52da14c05f78be42c3d5b0441bafa916462a28a60bcb88f",
        "d690f6586473c0872765bb9cff784f1fd166245a77e3871c5bc10176c7b6e33e",
    ),
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def official_release(app):
    info_path = app / "Contents" / PLIST
    executable = app / "Contents" / BUNDLE_EXECUTABLE
    info = plistlib.loads(info_path.read_bytes())
    version = info.get("CFBundleShortVersionString"), info.get("CFBundleVersion")
    approved = OFFICIAL_RELEASES.get(version)
    if (app.name != "BetterCmdTab.app" or info.get("CFBundleIdentifier") != BUNDLE_ID
            or info.get("CFBundleExecutable") != EXECUTABLE
            or approved != (digest(executable), digest(info_path))):
        raise ValueError(f"Unknown or modified vendor BetterCmdTab app: {app}")
    verify_signature(app, original=True)
    return info, approved


def git(repo, *arguments, capture=False):
    return subprocess.run(
        [GIT, "-C", repo, *arguments], env=GIT_ENV, check=True,
        text=True, capture_output=capture,
    )


def fetch_dependencies(source, work, existing):
    pins = {pin["identity"]: pin for pin in json.loads((source / PINS).read_text())["pins"]}
    dependencies = work / "Dependencies"
    dependencies.mkdir()
    for name in DEPENDENCIES:
        pin = pins[name.lower()]
        revision = pin["state"]["revision"]
        url = f"https://github.com/rokartur/{name}.git"
        if pin["location"] != url or not re.fullmatch(r"[0-9a-f]{40}", revision):
            raise ValueError(f"Unrecognized dependency pin for {name}.")
        if existing:
            repository = existing / name
            if (repository / revision / ".git").exists():
                repository /= revision
        else:
            repository = work / name
            repository.mkdir()
            git(repository, "init", "--quiet")
            git(repository, "fetch", "--no-tags", "--depth=1", url, revision)
            if git(repository, "rev-parse", "FETCH_HEAD", capture=True).stdout.strip() != revision:
                raise ValueError(f"Downloaded revision does not match the pin for {name}.")
        destination = dependencies / name
        destination.mkdir()
        tar = work / "dependency.tar"
        git(repository, "archive", "--format=tar", "-o", tar, revision, "Sources")
        subprocess.run(["/usr/bin/tar", "-xf", tar, "-C", destination], check=True)
    return dependencies


def build_identifier(source, vendor_hashes):
    """Fingerprint the actual checked-out app sources, including uncommitted changes."""
    identity = hashlib.sha256()
    identity.update(git(source, "rev-parse", "--verify", "HEAD", capture=True).stdout.encode())
    for vendor_hash in vendor_hashes:
        identity.update(vendor_hash.encode())
    app_sources = [path for path in (source / "BetterCmdTab").rglob("*")
                   if path.is_file() and path.name != ".DS_Store"]
    for path in sorted([source / PROJECT, source / PINS, *app_sources]):
        identity.update(path.relative_to(source).as_posix().encode() + b"\0")
        identity.update(bytes.fromhex(digest(path)))
    for path in sorted(TOOLS.iterdir()):
        if path.suffix in {".py", ".sh", ".txt"}:
            identity.update(path.name.encode() + b"\0")
            identity.update(bytes.fromhex(digest(path)))
    return identity.hexdigest()


def build_app(source, official, info, identifier, work, dependencies):
    build = work / "SwiftBuild"
    prepare(source, build, dependencies)
    module_cache = str(work / "Modules")
    environment = dict(os.environ, SWIFTPM_MODULECACHE_OVERRIDE=module_cache, CLANG_MODULE_CACHE_PATH=module_cache)
    jobs = str(min(8, os.cpu_count() or 1))
    print("Building BetterCmdTab once from the checked-out sources.", flush=True)
    subprocess.run(
        [XCRUN, "swift", "build", "--package-path", build, "--scratch-path", build / ".build",
         "--manifest-cache", "local", "--disable-sandbox", "--jobs", jobs, "--product", EXECUTABLE],
        env=environment, check=True,
    )
    candidates = (build / ".build/out/Products/Debug", build / ".build/debug")
    products = next((path for path in candidates if (path / EXECUTABLE).is_file()), None)
    if products is None:
        raise FileNotFoundError("SwiftPM did not produce the BetterCmdTab executable.")

    app = work / official.name
    subprocess.run([DITTO, official, app], check=True)
    contents = app / "Contents"
    (contents / "CodeResources").unlink()
    executable = contents / BUNDLE_EXECUTABLE
    executable.unlink()
    shutil.copy2(products / EXECUTABLE, executable)
    resources = contents / "Resources"
    subprocess.run([DITTO, build / "AppResources", resources], check=True)
    subprocess.run([DITTO, products / UPDATER_BUNDLE, resources / UPDATER_BUNDLE], check=True)
    modified = dict(info, CFBundleName="BetterCmdTab Swipe", CFBundleDisplayName="BetterCmdTab Swipe",
                    BetterCmdTabPatcherBuildID=identifier)
    (contents / PLIST).write_bytes(plistlib.dumps(modified))
    subprocess.run(
        ["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime",
         "--entitlements", source / ENTITLEMENTS, app],
        check=True,
    )
    verify_signature(app, original=False)
    return app


def snapshot(app):
    entries = {}
    for path in app.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            value = os.readlink(path)
        elif stat.S_ISREG(mode):
            value = digest(path)
        elif stat.S_ISDIR(mode):
            value = None
        else:
            raise ValueError(f"Unexpected file in app bundle: {path}")
        entries[path.relative_to(app).as_posix()] = (mode, value)
    return entries


def verify_archive(official, archive_path, work, expected_id=None):
    before = snapshot(official)
    directory = work / "Smoke"
    directory.mkdir()
    commands = directory / "Commands"
    commands.mkdir()
    with zipfile.ZipFile(archive_path) as archive:
        if sorted(archive.namelist()) != sorted((*COMMANDS, "Readme.txt")):
            raise ValueError("The patch archive does not have the expected files.")
        if archive.testzip() is not None:
            raise ValueError("The patch archive failed its ZIP integrity check.")
        for name in COMMANDS:
            item = archive.getinfo(name)
            mode = item.external_attr >> 16
            if not stat.S_IXUSR & mode or not stat.S_ISREG(mode):
                raise ValueError(f"The patch command is not executable: {name}")
            (commands / name).write_bytes(archive.read(name))
            subprocess.run(["/bin/bash", "-n", commands / name], check=True)
    original_info = plistlib.loads((official / "Contents" / PLIST).read_bytes())
    app = directory / official.name
    subprocess.run([DITTO, official, app], check=True)
    if snapshot(app) != before:
        raise ValueError("The disposable app copy was not byte-identical.")
    for _ in range(2):
        subprocess.run(["/bin/bash", commands / COMMANDS[0], "--files-only", app], check=True)
        verify_signature(app, original=False)
        info = plistlib.loads((app / "Contents" / PLIST).read_bytes())
        identifier = info.get("BetterCmdTabPatcherBuildID")
        if (not isinstance(identifier, str) or not re.fullmatch(r"[0-9a-f]{64}", identifier)
                or (expected_id and identifier != expected_id)
                or info.get("CFBundleDisplayName") != "BetterCmdTab Swipe"
                or any(info.get(key) != original_info.get(key)
                       for key in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "GitCommit"))):
            raise ValueError("The smoke-test app has unexpected patched metadata.")
    subprocess.run(["/bin/bash", commands / COMMANDS[1], "--files-only", app], check=True)
    verify_signature(app, original=True)
    if snapshot(app) != before:
        raise ValueError("Rollback did not restore the vendor app byte for byte and mode for mode.")
    print("Patch installation, reinstallation, and exact signed rollback verified.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--official-app", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path, help="ZIP path. With --check-only, verify this existing ZIP.")
    parser.add_argument("--source", type=Path, default=TOOLS.parents[1], help="Override the source checkout.")
    parser.add_argument("--dependencies", type=Path, help="Use pinned local Git checkouts instead of fetching dependencies.")
    parser.add_argument("--check-only", action="store_true", help="Smoke-test an already built ZIP without compiling.")
    args = parser.parse_args()
    try:
        if platform.system() != "Darwin" or platform.machine() != "arm64":
            raise ValueError("Build and verification require macOS on Apple silicon.")
        official = args.official_app.absolute()
        if official.is_symlink():
            raise ValueError("Use the vendor app path, without a symlink.")
        info, hashes = official_release(official)
        output = args.output.absolute()
        with tempfile.TemporaryDirectory(prefix="bettercmdtab-swipe-") as directory:
            work = Path(directory)
            if args.check_only:
                verify_archive(official, output, work)
                return 0
            if output.exists() or output.is_symlink():
                raise FileExistsError(f"ZIP destination already exists: {output}")
            source = args.source.resolve()
            project = (source / PROJECT).read_text()
            if project_setting(project, "MARKETING_VERSION") != info["CFBundleShortVersionString"]:
                raise ValueError("The source and vendor release versions do not match.")
            identifier = build_identifier(source, hashes)
            dependencies = fetch_dependencies(source, work, args.dependencies)
            app = build_app(source, official, info, identifier, work, dependencies)
            archive = work / "BetterCmdTab-Swipe-Patch.zip"
            make_archive(official, app, source / ENTITLEMENTS, archive)
            verify_archive(official, archive, work, identifier)
            output.parent.mkdir(parents=True, exist_ok=True)
            with output.open("xb") as file, archive.open("rb") as staged:
                shutil.copyfileobj(staged, file)
        print(f"Built {output}")
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.SubprocessError) as error:
        print(f"BetterCmdTab Swipe: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
