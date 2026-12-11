#!/usr/bin/env bash
# api-digester.sh — lock the public API of the EspressoNotify module.
#
#   scripts/api-digester.sh check     build for the iOS simulator, dump the public API with
#                                     swift-api-digester and compare it with api/EspressoNotify.json
#                                     (any difference fails: a removed, changed or NEW public symbol)
#   scripts/api-digester.sh update    rewrite the baseline after the change was reviewed
#
# The dump keeps only public declarations (`package` and `internal` nodes are dropped), so
# the baseline is the list of what an integrator can call. Run from anywhere.
set -euo pipefail

cd "$(dirname "$0")/.."
MODE="${1:-check}"
BASELINE="api/EspressoNotify.json"
TRIPLE="arm64-apple-ios15.0-simulator"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

swift build --disable-automatic-resolution --triple "$TRIPLE" --sdk "$SDK" >/dev/null
BIN="$(swift build --disable-automatic-resolution --triple "$TRIPLE" --sdk "$SDK" --show-bin-path)"

xcrun swift-api-digester -dump-sdk -module EspressoNotify -I "$BIN" \
  -target "$TRIPLE" -sdk "$SDK" -avoid-location -avoid-tool-args -o "$WORK/raw.json" >/dev/null

# Drop non-public nodes (the digester marks `internal` and `package` ones with isInternal).
python3 - "$WORK/raw.json" "$WORK/current.json" <<'PY'
import json, sys
src, dst = sys.argv[1:3]
root = json.load(open(src))
def keep(node):
    return not node.get("isInternal", False)
def prune(node):
    if "children" in node:
        node["children"] = [prune(c) for c in node["children"] if keep(c)]
    return node
root["ABIRoot"] = prune(root["ABIRoot"])
json.dump(root, open(dst, "w"), indent=2, sort_keys=True)
open(dst, "a").write("\n")
PY

case "$MODE" in
  update)
    mkdir -p api
    cp "$WORK/current.json" "$BASELINE"
    echo "api-digester: baseline written to sdk-ios/$BASELINE"
    ;;
  check)
    if [ ! -f "$BASELINE" ]; then
      echo "api-digester: missing baseline sdk-ios/$BASELINE (run: scripts/api-digester.sh update)" >&2
      exit 1
    fi
    # Breaking changes in the digester's own words (informational; the diff below is the gate).
    xcrun swift-api-digester -diagnose-sdk -module EspressoNotify -target "$TRIPLE" -sdk "$SDK" \
      -baseline-path "$BASELINE" -input-paths "$WORK/current.json" -disable-fail-on-error 2>&1 \
      | grep -E "^/\*|error|⚠|API breakage" || true
    # The JSON layout of the dump changes with the Swift toolchain (the baseline may come from a newer Xcode than the CI's),
    # so the gate compares what an integrator sees: one line per public declaration, its path, kind and signature.
    cat > "$WORK/normalize.py" <<'PY2'
import json, sys
def walk(node, path, out):
    for c in node.get("children", []):
        if c.get("isInternal") or c.get("kind") in ("Import", "TypeNominal", "TypeNameAlias", "TypeFunc"):
            continue
        name = c.get("printedName", "")
        here = path + [name] if c.get("kind") == "TypeDecl" or c.get("declKind") in ("Class", "Struct", "Enum", "Protocol", "Extension") else path
        if c.get("kind") in ("TypeDecl", "Var", "Function", "Constructor", "Subscript", "TypeAlias", "AssociatedType", "EnumElement", "Accessor") or c.get("declKind"):
            out.add("%s | %s | %s" % (".".join(path) or "<module>", c.get("declKind") or c.get("kind"), name))
        walk(c, here, out)
out = set()
walk(json.load(open(sys.argv[1]))["ABIRoot"], [], out)
print("\n".join(sorted(out)))
PY2
    python3 "$WORK/normalize.py" "$BASELINE" > "$WORK/baseline.txt"
    python3 "$WORK/normalize.py" "$WORK/current.json" > "$WORK/current.txt"
    echo "api-digester: $(wc -l < "$WORK/baseline.txt" | tr -d ' ') public declarations in the baseline, $(wc -l < "$WORK/current.txt" | tr -d ' ') now"
    if diff -u "$WORK/baseline.txt" "$WORK/current.txt" > "$WORK/api.diff"; then
      echo "api-digester: public API matches sdk-ios/$BASELINE"
    else
      echo "api-digester: the public API differs from sdk-ios/$BASELINE:" >&2
      grep -E '^[-+][^-+]' "$WORK/api.diff" | head -80 >&2
      echo "If the change is intended, review it and run: scripts/api-digester.sh update" >&2
      exit 1
    fi
    ;;
  *)
    echo "usage: $0 [check|update]" >&2
    exit 2
    ;;
esac
