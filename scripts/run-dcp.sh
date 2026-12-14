#!/bin/bash
# run-dcp.sh — build and launch AlphaDCP as a real .app bundle.
#
# A bare SwiftPM executable cannot be a proper macOS app (no Info.plist, so no
# bundle identifier, no document types, no Dock identity), so we assemble a
# minimal bundle around it.
set -euo pipefail

APP_NAME="AlphaDCP"
BUILD_DIR=".build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
INFO_PLIST="Resources/AlphaDCP-Info.plist"

# CONFIG=release builds an optimised binary. The default debug build is
# fine for the UI but not for measuring an export: the colour conversion
# runs at ~4 fps unoptimised and ~77 fps optimised (2026-10-04).
CONFIG="${CONFIG:-debug}"

echo "==> Building with SPM (${CONFIG})..."
# SDI output needs the Blackmagic SDK headers, which AlphaShared does not carry
# (see its Vendor/DeckLinkSDK/README.md); without them the bridge is a silent stub.
# Default: an AlphaShared clone beside this repository, with the SDK headers
# copied into its Vendor/DeckLinkSDK/include (ignored by git there).
DECKLINK_INCLUDE="${DECKLINK_INCLUDE:-${PWD}/../AlphaShared/Vendor/DeckLinkSDK/include}"
DECKLINK_FLAGS=()
if [ -f "${DECKLINK_INCLUDE}/DeckLinkAPI.h" ]; then
    DECKLINK_FLAGS=(-Xcc "-I${DECKLINK_INCLUDE}")
else
    echo "note: no Blackmagic SDK headers in ${DECKLINK_INCLUDE}: this build has no SDI output" >&2
fi
swift build -c "${CONFIG}" --product "${APP_NAME}" --quiet ${DECKLINK_FLAGS[@]+"${DECKLINK_FLAGS[@]}"}
BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"

echo "==> Creating app bundle..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_DIR}/${APP_NAME}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${INFO_PLIST}" "${APP_BUNDLE}/Contents/Info.plist"

# CHANNEL=beta stamps AlphaSubBuildChannel=beta, which is what
# BuildChannel.betaFeaturesEnabled reads — the gate for features still in
# test. The checked-in plist says "stable", so without this a dev build could
# never exercise them, and package-manual.sh was the only way to see them at
# all. `Set` then `Add`, because the key may or may not already be there.
CHANNEL="${CHANNEL:-stable}"
/usr/libexec/PlistBuddy -c "Set :AlphaSubBuildChannel ${CHANNEL}" \
    "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || \
/usr/libexec/PlistBuddy -c "Add :AlphaSubBuildChannel string ${CHANNEL}" \
    "${APP_BUNDLE}/Contents/Info.plist"
echo "    build channel = ${CHANNEL}"
cp "Resources/AlphaDCP.icns" "${APP_BUNDLE}/Contents/Resources/AlphaDCP.icns" 2>/dev/null || true
for DOC_ICON in AlphaDCPDocument.icns; do
    cp "Resources/${DOC_ICON}" "${APP_BUNDLE}/Contents/Resources/${DOC_ICON}" 2>/dev/null || true
done

# SPM resource bundles: EVERY bundle, not a list of prefixes — the same fix
# package-manual.sh took, which this script once lacked.
#
# SwiftPM names a bundle <Package>_<Target>, so the AlphaSub_* glob that used
# to be here matched NOTHING: the naming tables and tool binaries are
# AlphaShared_*, and this app's own localizations are AlphaDCP_AlphaDCPApp.
# The symptom is a feature that renders and then does nothing — an Add
# Language menu with no languages in it — because the registry it reads was
# never copied. SwiftPM puts resource bundles here and nothing else, so the
# correct glob is *.bundle.
copied=0
for bundle in "${BIN_DIR}"/*.bundle; do
    [ -d "$bundle" ] || continue
    cp -R "$bundle" "${APP_BUNDLE}/Contents/Resources/"
    # Lift compiled localizations to Contents/Resources so SwiftUI Text()
    # (which localizes via Bundle.main) finds them, not just the sub-bundle.
    cp -R "$bundle"/*.lproj "${APP_BUNDLE}/Contents/Resources/" 2>/dev/null || true
    # The newer SwiftPM build system nests a bundle's resources under
    # Contents/Resources. The glob above then matches nothing and says so to
    # /dev/null: the app launched with every string of its own in English
    # (found on 2026-11-10, when a French session came up English).
    cp -R "$bundle"/Contents/Resources/*.lproj "${APP_BUNDLE}/Contents/Resources/" 2>/dev/null || true
    copied=$((copied + 1))
done
# Loud, because the failure this guards is silent: the app launches, looks
# right, and only the features backed by a bundled resource are dead.
if [ "$copied" -eq 0 ]; then
    echo "✗ no resource bundles copied — expected *.bundle in ${BIN_DIR}." >&2
    echo "  The ISDCF tables, the tool binaries and every localization live there." >&2
    exit 1
fi
echo "    resource bundles: ${copied}"
# The ClairMeta runtime a release ships (scripts/build-clairmeta-runtime.sh),
# when it has been built: the debug app then runs the QC the release runs.
# Without it QC falls back to a Python on this machine, as it always did here.
if [ -x "vendor/clairmeta-runtime/bin/python3" ]; then
    cp -R "vendor/clairmeta-runtime" "${APP_BUNDLE}/Contents/Resources/clairmeta-runtime"
    echo "    bundled ClairMeta runtime"
fi
# And say it when the lift found nothing, instead of launching in English.
if ! ls "${APP_BUNDLE}/Contents/Resources/"*.lproj >/dev/null 2>&1; then
    echo "✗ no .lproj reached ${APP_BUNDLE}/Contents/Resources — the app would run in English." >&2
    exit 1
fi

# Strip extended attributes that ride along with copied files and upset
# codesign later ("resource fork, Finder information, or similar detritus").
xattr -cr "${APP_BUNDLE}" 2>/dev/null || true

echo "==> Launching ${APP_NAME}..."
# Quit any running instance FIRST. `open` on a bundle whose app is already
# running re-activates the stale process instead of loading the binary that
# was just built, so a fix appears to have had no effect.
if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    echo "    (quitting running instance so the new build takes effect)"
    osascript -e "tell application \"${APP_NAME}\" to quit" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x "${APP_NAME}" >/dev/null 2>&1 || break
        sleep 0.3
    done
    pkill -x "${APP_NAME}" 2>/dev/null || true
fi
open -n "${APP_BUNDLE}"
