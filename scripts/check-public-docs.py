#!/usr/bin/env python3
"""check-public-docs.py - every public symbol of the SDK has a documentation comment.

DocC builds the reference from the `///` comments above each public declaration; a
symbol without one shows up empty in the archive. This script reads the Swift sources of the
core package and prints every `public` declaration (type, function, property, initializer,
subscript, typealias) and every case of a public enum that has no `///` (or `/** */`) comment
directly above it (attributes and `#if` lines in between are skipped).

Usage: scripts/check-public-docs.py [--sources DIR]   (default: Sources/EspressoNotify)
Exit status 0 when nothing is missing, 1 with the list otherwise.
"""
import argparse
import os
import re
import sys

DECL = re.compile(r"^\s*(?:@[A-Za-z_]+(?:\([^)]*\))?\s+)*(?:nonisolated\s+)?public\s+(?!import\b)(.*)$")
PUBLIC_ENUM = re.compile(r"\bpublic\s+(?:indirect\s+)?enum\b")
CASE = re.compile(r"^\s*(?:indirect\s+)?case\s+\w")


def documented(lines, index):
    """Whether the declaration at lines[index] has a doc comment above it."""
    j = index - 1
    while j >= 0:
        text = lines[j].strip()
        if text.startswith("@") or text.startswith("#if") or text.startswith("#else") or text.startswith("#elseif"):
            j -= 1
            continue
        return text.startswith("///") or text.endswith("*/")
    return False


def scan(path):
    missing = []
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().split("\n")
    depth = 0
    enum_depths = []          # brace depth at which the body of each open public enum sits
    for i, line in enumerate(lines):
        code = line.split("//")[0] if not line.strip().startswith("///") else ""
        stripped = line.strip()
        if not stripped.startswith("//"):
            if DECL.match(line) and not documented(lines, i):
                missing.append((path, i + 1, stripped[:100]))
            elif enum_depths and depth == enum_depths[-1] and CASE.match(line) and not documented(lines, i):
                missing.append((path, i + 1, stripped[:100]))
        if PUBLIC_ENUM.search(code):
            enum_depths.append(depth + 1)
        depth += code.count("{") - code.count("}")
        while enum_depths and depth < enum_depths[-1]:
            enum_depths.pop()
    return missing


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    default = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "Sources/EspressoNotify")
    parser.add_argument("--sources", default=default)
    args = parser.parse_args(argv)
    missing = []
    for root, _, files in os.walk(args.sources):
        for name in sorted(files):
            if name.endswith(".swift"):
                missing += scan(os.path.join(root, name))
    for path, line, text in missing:
        print(f"{os.path.relpath(path, args.sources)}:{line}: public symbol without documentation: {text}", file=sys.stderr)
    if not missing:
        print("every public symbol is documented")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
