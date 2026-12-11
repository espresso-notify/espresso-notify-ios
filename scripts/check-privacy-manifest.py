#!/usr/bin/env python3
"""check-privacy-manifest.py - the privacy manifest of an SDK target declares exactly what the code uses.

Apple asks every package that ships code to carry a PrivacyInfo.xcprivacy that
names the "required reason" APIs the code calls (NSPrivacyAccessedAPITypes) and the data it
collects. A missing entry is rejected by App Store Connect (ITMS-91053); a declared API the code
never calls is a false statement to users and reviewers. This script compares the two:

  * it strips comments and string literals from every .swift file of the target, greps the rest
    for the symbols of each required-reason category (Apple's list, "Describing use of required
    reason API"), and requires the categories found to equal the categories declared;
  * every declared reason must be a valid reason code of its category, and not empty;
  * NSPrivacyTracking must be false, NSPrivacyTrackingDomains empty, and no collected data type
    may be marked as used for tracking;
  * every collected data type must be one the SDK is allowed to collect (see ALLOWED_DATA_TYPES).

Usage:
  scripts/check-privacy-manifest.py                      # the two targets of this package, and the Firebase package's when it sits next to it
  scripts/check-privacy-manifest.py --sources DIR --manifest FILE   # one target (the tests use it)

Exit status 0 when they match, 1 with a list of the differences, 2 for a usage error.
"""
import argparse
import os
import plistlib
import re
import sys

# Apple's required-reason API categories: the reason codes each accepts, and the Swift symbols that
# count as a use of the category. A symbol matches as a whole word.
CATEGORIES = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {
        "reasons": {"DDA9.1", "C617.1", "3B52.1", "0A2A.1"},
        "symbols": [
            r"creationDate", r"modificationDate", r"fileModificationDate", r"fileCreationDate",
            r"contentModificationDateKey", r"creationDateKey", r"contentAccessDateKey",
            r"attributeModificationDateKey", r"NSFileCreationDate", r"NSFileModificationDate",
            r"getattrlist", r"getattrlistbulk", r"fgetattrlist", r"getattrlistat",
            r"f?l?stat", r"fstatat",
        ],
        "calls": {"f?l?stat", "fstatat"},   # bare C function names only count when called
    },
    "NSPrivacyAccessedAPICategorySystemBootTime": {
        "reasons": {"35F9.1", "8FFB.1", "3D61.1"},
        "symbols": [r"systemUptime", r"mach_absolute_time", r"mach_approximate_time"],
        "calls": set(),
    },
    "NSPrivacyAccessedAPICategoryDiskSpace": {
        "reasons": {"85F4.1", "E174.1", "7D9E.1", "B728.1"},
        "symbols": [
            r"volumeAvailableCapacityKey", r"volumeAvailableCapacityForImportantUsageKey",
            r"volumeAvailableCapacityForOpportunisticUsageKey", r"volumeTotalCapacityKey",
            r"volumeAvailableCapacity", r"volumeTotalCapacity", r"systemFreeSize", r"systemSize",
            r"NSFileSystemFreeSize", r"NSFileSystemSize", r"attributesOfFileSystem",
            r"statfs", r"statvfs", r"fstatfs", r"fstatvfs",
        ],
        "calls": {"statfs", "statvfs", "fstatfs", "fstatvfs"},
    },
    "NSPrivacyAccessedAPICategoryActiveKeyboards": {
        "reasons": {"3EC4.1", "54BD.1"},
        "symbols": [r"activeInputModes"],
        "calls": set(),
    },
    "NSPrivacyAccessedAPICategoryUserDefaults": {
        "reasons": {"CA92.1", "1C8F.1", "C56D.1", "AC6B.1"},
        "symbols": [r"UserDefaults", r"NSUserDefaults", r"AppStorage"],
        "calls": set(),
    },
}

# The data an Espresso Notify SDK may send to its backend. Anything else needs a decision.
ALLOWED_DATA_TYPES = {
    "NSPrivacyCollectedDataTypeDeviceID",           # device_id (IDFV) and the push token
    "NSPrivacyCollectedDataTypeUserID",             # external_id given by the app
    "NSPrivacyCollectedDataTypeName",               # the optional user name given by the app
    "NSPrivacyCollectedDataTypeProductInteraction",  # opened, clicked, dismissed, received, app_opened
    "NSPrivacyCollectedDataTypeOtherDataTypes",     # locale, time zone, OS and app version, app metadata
}


def strip_swift(source: str) -> str:
    """The source without comments and without the contents of string literals."""
    out = []
    i, n = 0, len(source)
    depth = 0          # block comment nesting
    while i < n:
        two = source[i:i + 2]
        if depth:
            if two == "/*":
                depth += 1; i += 2
            elif two == "*/":
                depth -= 1; i += 2
            else:
                i += 1
            continue
        if two == "//":
            while i < n and source[i] != "\n":
                i += 1
            continue
        if two == "/*":
            depth = 1; i += 2
            continue
        if source.startswith('"""', i):
            end = source.find('"""', i + 3)
            i = n if end < 0 else end + 3
            out.append('""')
            continue
        if source[i] == '"':
            i += 1
            while i < n and source[i] != '"':
                i += 2 if source[i] == "\\" else 1
            i += 1
            out.append('""')
            continue
        out.append(source[i])
        i += 1
    return "".join(out)


def used_categories(sources_dir: str) -> dict:
    """category -> sorted list of 'file: symbol' evidence found in the .swift files under sources_dir."""
    found = {}
    for root, _, files in os.walk(sources_dir):
        for name in sorted(files):
            if not name.endswith(".swift"):
                continue
            path = os.path.join(root, name)
            with open(path, encoding="utf-8") as handle:
                code = strip_swift(handle.read())
            for category, spec in CATEGORIES.items():
                for symbol in spec["symbols"]:
                    pattern = r"(?<![A-Za-z0-9_])" + symbol + r"(?![A-Za-z0-9_])"
                    if symbol in spec["calls"]:
                        pattern += r"\s*\("
                    match = re.search(pattern, code)
                    if match:
                        found.setdefault(category, []).append(f"{os.path.relpath(path, sources_dir)}: {match.group(0).strip()}")
    return {k: sorted(set(v)) for k, v in found.items()}


def check(sources_dir: str, manifest_path: str) -> list:
    problems = []
    with open(manifest_path, "rb") as handle:
        manifest = plistlib.load(handle)

    if manifest.get("NSPrivacyTracking") is not False:
        problems.append("NSPrivacyTracking must be false")
    if manifest.get("NSPrivacyTrackingDomains", []) != []:
        problems.append("NSPrivacyTrackingDomains must be empty")

    declared = {}
    for entry in manifest.get("NSPrivacyAccessedAPITypes", []):
        category = entry.get("NSPrivacyAccessedAPIType")
        reasons = entry.get("NSPrivacyAccessedAPITypeReasons", [])
        if category in declared:
            problems.append(f"{category} is declared twice")
        declared[category] = reasons
        if category not in CATEGORIES:
            problems.append(f"{category} is not a required-reason API category")
            continue
        if not reasons:
            problems.append(f"{category} is declared without a reason")
        for reason in reasons:
            if reason not in CATEGORIES[category]["reasons"]:
                problems.append(f"{category}: {reason} is not a valid reason code")

    used = used_categories(sources_dir)
    for category, evidence in sorted(used.items()):
        if category not in declared:
            problems.append(f"{category} is used ({'; '.join(evidence)}) but not declared")
    for category in sorted(declared):
        if category in CATEGORIES and category not in used:
            problems.append(f"{category} is declared but no source calls it")

    for entry in manifest.get("NSPrivacyCollectedDataTypes", []):
        kind = entry.get("NSPrivacyCollectedDataType")
        if kind not in ALLOWED_DATA_TYPES:
            problems.append(f"{kind} is not a data type the SDK may collect")
        if entry.get("NSPrivacyCollectedDataTypeTracking") is not False:
            problems.append(f"{kind} must not be used for tracking")
        if not entry.get("NSPrivacyCollectedDataTypePurposes"):
            problems.append(f"{kind} is declared without a purpose")
    return problems


def main(argv) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--sources", help="directory of the .swift files of one target")
    parser.add_argument("--manifest", help="the PrivacyInfo.xcprivacy of that target")
    args = parser.parse_args(argv)
    if bool(args.sources) != bool(args.manifest):
        parser.error("--sources and --manifest go together")

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    targets = [(args.sources, args.manifest)] if args.sources else [
        (os.path.join(root, "Sources/EspressoNotify"), os.path.join(root, "Sources/EspressoNotify/resources/PrivacyInfo.xcprivacy")),
        (os.path.join(root, "Sources/EspressoNotifyServiceExtension"), os.path.join(root, "Sources/EspressoNotifyServiceExtension/PrivacyInfo.xcprivacy")),
    ]
    if not args.sources:
        # The Firebase package sits next to this one in the development repository (not in this package's mirror).
        fcm = os.path.join(os.path.dirname(root), "sdk-ios-fcm", "Sources", "EspressoNotifyFCM")
        if os.path.isdir(fcm):
            targets.append((fcm, os.path.join(fcm, "PrivacyInfo.xcprivacy")))
    failed = False
    for sources, manifest in targets:
        problems = check(sources, manifest)
        label = os.path.relpath(manifest, root) if not args.sources else manifest
        label = label.removeprefix('../')
        if problems:
            failed = True
            print(f"privacy manifest {label} does not match its sources:", file=sys.stderr)
            for problem in problems:
                print(f"  - {problem}", file=sys.stderr)
        else:
            print(f"privacy manifest {label}: ok")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
