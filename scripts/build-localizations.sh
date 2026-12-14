#!/usr/bin/env bash
# Compile this app's string catalog into per-language .lproj/.strings that
# SwiftPM bundles (SwiftPM does not compile .xcstrings itself).
#
# TWO CATALOGS, ONE BUNDLE
#
# Strings rendered by shared code (AlphaSubUI, AlphaSubFormats, the DCP
# readers…) live in AlphaShared. They cannot be compiled there: a
# LocalizedStringKey is resolved against Bundle.main, which is the running
# APP's bundle, so every string the app can display has to end up in the app's
# own .lproj. That is why this merges the shared catalog with AlphaDCP's own
# and compiles the union — rather than each repository owning a copy of the
# same strings, which is exactly the drift the split was meant to end.
#
# A key defined in both wins locally: an app may override a shared wording, and
# that has to be possible without editing the shared package.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OWN="$ROOT/Localization/AlphaDCP.xcstrings"
OUT="$ROOT/Sources/AlphaDCP/App/Resources"

# The shared catalog comes from the SwiftPM checkout, so it is always the
# version this app actually builds against — not whatever happens to be in a
# sibling clone.
SHARED="$ROOT/.build/checkouts/AlphaShared/Localization/Shared.xcstrings"
# `swift package edit AlphaShared --path …` builds against Packages/AlphaShared
# and takes the checkout away: that clone is then the version this app builds.
if [ -f "$ROOT/Packages/AlphaShared/Localization/Shared.xcstrings" ]; then
    SHARED="$ROOT/Packages/AlphaShared/Localization/Shared.xcstrings"
fi
if [ ! -f "$SHARED" ]; then
    echo "==> resolving packages to fetch AlphaShared…"
    ( cd "$ROOT" && swift package resolve >/dev/null )
fi
[ -f "$SHARED" ] || {
    echo "✗ shared catalog not found at $SHARED" >&2
    echo "  It comes from the AlphaShared package. 'swift package resolve' should" >&2
    echo "  fetch it; if that failed, check the dependency in Package.swift." >&2
    exit 1
}

# The compiled table takes its name from the catalog FILE, so this must stay
# Localizable.xcstrings: SwiftUI looks up the "Localizable" table, and a merged
# catalog called anything else compiles to a .strings the app never reads —
# silently, leaving the previous Localizable.strings in place and looking fine.
MERGED="$(mktemp -d)/Localizable.xcstrings"
python3 - "$SHARED" "$OWN" "$MERGED" <<'PY'
import json, sys
shared, own, out = sys.argv[1], sys.argv[2], sys.argv[3]
a = json.load(open(shared)); b = json.load(open(own))
merged = dict(a["strings"])
overrides = [k for k in b["strings"] if k in merged]
merged.update(b["strings"])
cat = {"sourceLanguage": a.get("sourceLanguage", "en"), "version": a.get("version", "1.0"),
       "strings": merged}
json.dump(cat, open(out, "w"), ensure_ascii=False, indent=2)
print(f"    shared {len(a['strings'])} + own {len(b['strings'])} "
      f"= {len(merged)} keys" + (f"  ({len(overrides)} overridden locally)" if overrides else ""))
PY

echo "==> Compiling merged catalog → $OUT/<lang>.lproj"
xcrun xcstringstool compile "$MERGED" --output-directory "$OUT"
echo "==> Generated:"; ls -d "$OUT"/*.lproj
