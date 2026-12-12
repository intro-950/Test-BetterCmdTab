#!/usr/bin/env python3
"""Prepare the BetterCmdTab executable with a local SwiftPM manifest."""

import json
import plistlib
from pathlib import Path
import re
import shutil


DEPENDENCIES = ("BetterPermissions", "BetterSettings", "BetterShortcuts", "BetterUpdater")
EXECUTABLE = "BetterCmdTab"
BUNDLE_IDENTIFIER = "pro.bettercmdtab.BetterCmdTab"
UPDATER_BUNDLE = "BetterCmdTabLocalBuild_BetterUpdater.bundle"
NON_SWIFT_APP_FILES = (
    "AppIcon.icon", "Assets.xcassets", "Info.plist", "BetterCmdTab.entitlements",
    "CmdTabDocument.icns", "Localizable.xcstrings", "InfoPlist.xcstrings",
)

PACKAGE_MANIFEST = """// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BetterCmdTabLocalBuild",
    defaultLocalization: "en",
    platforms: [.macOS("@MINIMUM_MACOS@")],
    products: [.executable(name: "BetterCmdTab", targets: ["BetterCmdTab"])],
    targets: [
        .target(name: "BetterPermissions", path: "Dependencies/BetterPermissions/Sources/BetterPermissions"),
        .target(name: "BetterSettings", path: "Dependencies/BetterSettings/Sources/BetterSettings"),
        .target(name: "BetterShortcuts", path: "Dependencies/BetterShortcuts/Sources/BetterShortcuts"),
        .target(name: "BetterUpdaterManifest", path: "Dependencies/BetterUpdater/Sources/BetterUpdaterManifest"),
        .target(name: "BetterUpdater", dependencies: ["BetterUpdaterManifest"],
                path: "Dependencies/BetterUpdater/Sources/BetterUpdater",
                exclude: ["Resources/Updater.xcstrings"], resources: [.process("Resources")]),
        .executableTarget(name: "BetterCmdTab", dependencies: [
            "BetterPermissions", "BetterSettings", "BetterShortcuts", "BetterUpdater"
        ], path: "BetterCmdTab", exclude: @EXCLUDED_APP_FILES@, swiftSettings: [
            .swiftLanguageMode(.v5),
            .enableUpcomingFeature("MemberImportVisibility")
        ])
    ]
)
"""


def project_setting(project, name):
    values = re.findall(rf"\b{re.escape(name)} = \"?([^;\"]+)\"?;", project)
    if not values:
        raise ValueError(f"В проекте отсутствует {name}.")
    return values[0]


def convert_catalog(source, resources):
    catalog = json.loads(source.read_text(encoding="utf-8"))
    translations = {}
    source_language = catalog["sourceLanguage"]
    for key, entry in catalog["strings"].items():
        translations.setdefault(source_language, {})[key] = key
        for language, data in entry.get("localizations", {}).items():
            if "variations" in data or "substitutions" in data:
                raise ValueError(f"Требуется обработка вариантов перевода в {source.name}: {key}")
            if "stringUnit" in data:
                translations.setdefault(language, {})[key] = data["stringUnit"]["value"]
    for language, values in translations.items():
        localization = resources / (language + ".lproj")
        localization.mkdir(parents=True, exist_ok=True)
        (localization / (source.stem + ".strings")).write_bytes(
            plistlib.dumps(values, fmt=plistlib.FMT_BINARY)
        )


def use_state_property_wrapper(source):
    """Use SwiftUI's property wrapper when CLT lacks the Xcode State macro plugin."""
    if not source.is_file():
        return
    content = source.read_text(encoding="utf-8")
    marker = "private struct GlobalKeyboardShortcutViewModifier: ViewModifier {"
    if marker not in content:
        return
    copy = content
    for variable in ("isRecorderActive", "triggerRefresh"):
        copy = copy.replace(
            f"@State private var {variable} = false",
            f"@CLTState private var {variable} = false",
        )
    if copy != content:
        declaration = "private typealias CLTState<Value> = SwiftUI.State<Value>\n\n"
        source.write_text(copy.replace(marker, declaration + marker, 1), encoding="utf-8")


def prepare(repo, build, dependencies, *, swipe_defaults=True):
    project = (repo / "BetterCmdTab.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
    minimum_macos = project_setting(project, "MACOSX_DEPLOYMENT_TARGET")
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", minimum_macos):
        raise ValueError(f"Неизвестный формат минимальной версии macOS: {minimum_macos}")
    app = build / "BetterCmdTab"
    shutil.copytree(repo / "BetterCmdTab", app)
    for name in DEPENDENCIES:
        shutil.copytree(
            dependencies / name / "Sources",
            build / "Dependencies" / name / "Sources",
            symlinks=True,
        )

    use_state_property_wrapper(
        build / "Dependencies/BetterShortcuts/Sources/BetterShortcuts/ViewModifiers.swift"
    )
    app_resources = build / "AppResources"
    for name in ("Localizable.xcstrings", "InfoPlist.xcstrings"):
        convert_catalog(app / name, app_resources)
    updater_resources = build / "Dependencies/BetterUpdater/Sources/BetterUpdater/Resources"
    convert_catalog(updater_resources / "Updater.xcstrings", updater_resources)

    if swipe_defaults:
        # Set the patched defaults before the app starts its config watcher.
        delegate = app / "App/AppDelegate.swift"
        delegate_source = delegate.read_text(encoding="utf-8")
        entry = "    static func main() {\n"
        if delegate_source.count(entry) != 1:
            raise ValueError("Не удалось найти точку входа локальной сборки.")
        local_defaults = (
            '        UserDefaults.standard.register(defaults: [\n'
            '            "GitHubUpdater.checkInterval": "manual",\n'
            '            "Switcher.experimentalSwipeTrigger": true,\n'
            '            "Switcher.swipeMode": "openSwitcherDown",\n'
            '        ])\n'
        )
        delegate.write_text(delegate_source.replace(entry, entry + local_defaults), encoding="utf-8")

    manifest = PACKAGE_MANIFEST.replace("@MINIMUM_MACOS@", minimum_macos)
    manifest = manifest.replace(
        "@EXCLUDED_APP_FILES@",
        json.dumps([name for name in NON_SWIFT_APP_FILES if (app / name).exists()]),
    )
    (build / "Package.swift").write_text(manifest, encoding="utf-8")
