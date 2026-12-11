#!/usr/bin/env python3
"""check-release-version.py - the version of an EspressoNotify Swift package says the same everywhere.

SPM has no version field: the version of a release is the git tag, and the repository must agree with it. This script reads the
places where the repository states a version and fails (exit 1) when they differ, or when they differ from the tag about to be
pushed. It reads files only; it never runs git, touches the network or changes anything.

  core package (the repository whose root holds `Package.swift` with the products EspressoNotify and
  EspressoNotifyServiceExtension; run it from that root, or from `sdk-ios/` in the development repository):
    * `public static let version = "X.Y.Z"` in Sources/EspressoNotify/core/EspressoNotify.swift (sent as `X-Espresso-SDK: ios/X.Y.Z`)
    * `s.version = 'X.Y.Z'` in EspressoNotify.podspec
    * with --tag: the tag is exactly X.Y.Z (no `v` prefix: the tags of the Swift packages are bare), and CHANGELOG.md has a
      `## [X.Y.Z]` section

  Firebase package (--package fcm; the repository whose root holds the package EspressoNotifyFCM):
    * Package.swift depends on the core package with a lower bound (`from: "A.B.C"`) that is a valid, released-or-releasing
      version: A.B.C <= --core-version
    * Package.swift takes the core by its URL: a path dependency is allowed only behind the development repository opt-in
      (`ProcessInfo.processInfo.environment["ESPRESSO_MONOREPO"] == "1"`), and a manifest that asks the filesystem
      (`fileExists`) which package to use fails
    * with --tag: the tag is a bare X.Y.Z, and CHANGELOG.md has a `## [X.Y.Z]` section

Usage:
  scripts/check-release-version.py [--root DIR] [--package core|fcm] [--tag X.Y.Z] [--core-version X.Y.Z]

Exit status 0 when everything agrees, 1 with the list of differences, 2 for a usage error.
"""
import argparse
import os
import re
import sys

SEMVER = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
CORE_CONSTANT = os.path.join("Sources", "EspressoNotify", "core", "EspressoNotify.swift")
PODSPEC = "EspressoNotify.podspec"


def read(root, rel):
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def parse(version):
    m = SEMVER.match(version or "")
    return tuple(int(g) for g in m.groups()) if m else None


def tag_problems(tag, root):
    problems = []
    if parse(tag) is None:
        problems.append(f"the tag {tag!r} is not a bare X.Y.Z version (no `v` prefix, no suffix)")
        return problems
    changelog = read(root, "CHANGELOG.md")
    if changelog is None:
        problems.append("CHANGELOG.md is missing")
    elif f"## [{tag}]" not in changelog:
        problems.append(f"CHANGELOG.md has no section '## [{tag}]'")
    return problems


def check_core(root, tag):
    problems = []
    source = read(root, CORE_CONSTANT)
    podspec = read(root, PODSPEC)
    constant = re.search(r'public static let version\s*=\s*"([^"]*)"', source or "")
    spec = re.search(r"""s\.version\s*=\s*['"]([^'"]*)['"]""", podspec or "")
    found = {}
    if source is None:
        problems.append(f"{CORE_CONSTANT} is missing")
    elif not constant:
        problems.append(f"{CORE_CONSTANT} has no `public static let version = \"X.Y.Z\"`")
    else:
        found[CORE_CONSTANT] = constant.group(1)
    if podspec is None:
        problems.append(f"{PODSPEC} is missing")
    elif not spec:
        problems.append(f"{PODSPEC} has no `s.version = 'X.Y.Z'`")
    else:
        found[PODSPEC] = spec.group(1)
    for where, value in found.items():
        if parse(value) is None:
            problems.append(f"{where} says {value!r}, which is not X.Y.Z")
    if len(set(found.values())) > 1:
        problems.append("the versions differ: " + ", ".join(f"{k} = {v}" for k, v in sorted(found.items())))
    if tag is not None:
        problems += tag_problems(tag, root)
        for where, value in found.items():
            if value != tag:
                problems.append(f"the tag is {tag} but {where} says {value}")
    return problems


# The one switch a manifest may use to take the core from a sibling folder: the opt-in of the development repository's own builds.
MONOREPO_OPT_IN = re.compile(r'ProcessInfo\.processInfo\.environment\[\s*"ESPRESSO_MONOREPO"\s*\]\s*==\s*"1"')


def manifest_source_problems(manifest):
    """Where the core comes from: by URL, unless the development repository opts in. Asking the filesystem is refused, and so is a
    path dependency that nothing gates, because a consumer's checkout could hold a folder of that name."""
    problems = []
    if re.search(r"\bfileExists\s*\(|\bcontentsOfDirectory\s*\(|\bisReadableFile\s*\(", manifest):
        problems.append(
            "Package.swift chooses the core package from the filesystem (fileExists and the like); "
            "only the ESPRESSO_MONOREPO=1 opt-in may select a path dependency"
        )
    if re.search(r"\.package\(\s*path:", manifest) and not MONOREPO_OPT_IN.search(manifest):
        problems.append(
            "Package.swift has a path dependency that the ESPRESSO_MONOREPO=1 opt-in "
            "(ProcessInfo.processInfo.environment[\"ESPRESSO_MONOREPO\"] == \"1\") does not gate"
        )
    return problems


def check_fcm(root, tag, core_version):
    problems = []
    manifest = read(root, "Package.swift")
    if manifest is None:
        return ["Package.swift is missing"]
    dependency = re.search(r'\.package\(\s*url:\s*"[^"]*espresso-notify-ios(?:\.git)?"\s*,\s*(?:\.upToNextMajor\(\s*)?from:\s*"([^"]*)"', manifest)
    problems += manifest_source_problems(manifest)
    if not dependency:
        problems.append("Package.swift does not depend on espresso-notify-ios with `from: \"X.Y.Z\"` (or `.upToNextMajor(from:)`)")
    else:
        lower = dependency.group(1)
        if parse(lower) is None:
            problems.append(f"Package.swift asks the core package for {lower!r}, which is not X.Y.Z")
        elif core_version is None:
            problems.append("--core-version is needed to check the lower bound on the core package")
        elif parse(core_version) is None:
            problems.append(f"--core-version {core_version!r} is not X.Y.Z")
        elif parse(lower) > parse(core_version):
            problems.append(f"Package.swift asks for core {lower}, newer than the core version {core_version}")
    if tag is not None:
        problems += tag_problems(tag, root)
    return problems


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))), help="the package folder (default: this one)")
    ap.add_argument("--package", choices=("core", "fcm"), default="core")
    ap.add_argument("--tag", default=None, help="the tag about to be pushed")
    ap.add_argument("--core-version", default=None, help="fcm: the version of the core package the release depends on")
    args = ap.parse_args(argv)
    if not os.path.isdir(args.root):
        print(f"check-release-version: {args.root} is not a folder", file=sys.stderr)
        return 2
    if args.package == "core":
        problems = check_core(args.root, args.tag)
    else:
        problems = check_fcm(args.root, args.tag, args.core_version)
    for p in problems:
        print(f"check-release-version: {p}", file=sys.stderr)
    if problems:
        return 1
    print(f"check-release-version: {args.package} package OK" + (f" for tag {args.tag}" if args.tag else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
