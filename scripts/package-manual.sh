#!/bin/bash
set -euo pipefail
INVOCATION_DIR="$PWD"
cd "$(dirname "$0")/.."

# package-manual.sh — assemble, sign, notarize and package a release build of
# EITHER product in this package:
#
#   scripts/package-manual.sh                        # AlphaDCP (default)
#   scripts/package-manual.sh --product alphadcp     # same as above
#   scripts/package-manual.sh --product alphadcp --dry-run
#
# --product selects the app to package; this repository builds AlphaDCP only
# (`alphasub` explains where AlphaSUB is packaged now). --dry-run prints the
# resolved values and exits 0 BEFORE anything is built, signed, notarized or
# uploaded.
#
# IMPORTANT: this script does NOT compile anything. It packages whatever
# binary is already in .build — a stale build once shipped as a release.
# Build BOTH arches of the selected product from the same source state first:
#   swift build -c release --arch arm64  --product AlphaDCP
#   swift build -c release --arch x86_64 --product AlphaDCP
# The script refuses to run if the expected binary is missing or older than
# the sources (override a proven false positive with ALLOW_STALE=1).
#
# RELEASE GATE. By default this script produces only RELEASES, and a release is
# a Developer ID signed, notarized, STAPLED app. The apps' updater requires the
# `notarized` code requirement (AlphaShared: UpdateSignatureVerifier), and that
# requirement fails offline for an app whose ticket was not stapled: one
# unstapled release would be refused by every client already installed. So the
# script exits non-zero, and leaves nothing in dist/, unless
#   - the app is signed with a Developer ID Application identity (no Mac App
#     Store or ad hoc fallback), and notarization ran (NOTARIZE=0 is refused);
#   - the .app passes verify_release_app below (codesign --verify, the
#     updater's own requirement, `xcrun stapler validate`, and
#     `spctl -a -vv -t exec`), checked BEFORE any DMG or zip is made, and
#     again on the .app extracted from the finished zip;
#   - the DMG passes `xcrun stapler validate`.
# Artifacts are built in .build/pending-artifacts and moved into dist/ only
# after every check passed. Nothing in these checks is `|| true`.
#
# LOCAL_BUILD=1 is the opt-out for a local test build: no Developer ID needed,
# nothing is notarized unless NOTARIZE=1 is also given, no release checks run,
# and the artifacts are written to dist/local/ as LOCAL-NOT-FOR-RELEASE-<name>
# so they cannot be taken for (or promoted to) a release.
#
#   scripts/package-manual.sh --verify-app <App.app>
#
# runs only the release check on an existing app (a downloaded release, or one
# made by an earlier run) and exits 0 or 1. It signs and uploads nothing.

usage() {
    cat >&2 <<'EOF'
usage: scripts/package-manual.sh [--product alphasub|alphadcp] [--dry-run]
       scripts/package-manual.sh --verify-app <App.app>

  --product   which app to package (default: alphadcp)
  --dry-run   print resolved values and exit before building/signing/notarizing
  --verify-app <App.app>
              run only the release check (Developer ID, notarized, stapled,
              Gatekeeper) on an existing app and exit 0 or 1

A release is the default: the script exits non-zero, and writes nothing to
dist/, unless the app is Developer ID signed, notarized, stapled and verified.

Environment: VERSION, SHORT_VERSION, CHANNEL=stable|beta, NOTARY_PROFILE,
             ALLOW_STALE=1, TEAM_ID, DECKLINK_INCLUDE
             LOCAL_BUILD=1  local test build: no Developer ID or notarization
                            required, nothing is checked, artifacts go to
                            dist/local/ as LOCAL-NOT-FOR-RELEASE-*
             NOTARIZE=0     skip notarization (only together with LOCAL_BUILD=1)
EOF
}

# ---- Release gate: the check ---------------------------------------------
# verify_release_app <path/to/App.app>
# Returns 0 only for a Developer ID signed, notarized, stapled app that
# Gatekeeper accepts as such, and that satisfies the requirement the updater
# will build for it. Reports EVERY failed check on stderr, not just the first.
#
# It runs inside `if !` (so `set -e` is off in here): every check records its
# own failure, there is no reliance on errexit and no `|| true` anywhere.
verify_release_app() {
    local app="${1%/}" failures=0 info out bundle_id team requirement
    if [ ! -d "${app}/Contents" ]; then
        echo "✗ not an app bundle: ${app}" >&2
        return 1
    fi
    echo "==> Release check: ${app}"

    # 1. The seal: every nested file is what was signed (strict, all slices).
    if out="$(codesign --verify --deep --strict --all-architectures --verbose=2 "${app}" 2>&1)"; then
        echo "    ok: code signature is intact (--deep --strict --all-architectures)"
    else
        echo "✗ codesign --verify --deep --strict failed:" >&2
        sed 's/^/    /' <<<"${out}" >&2
        failures=$((failures + 1))
    fi

    # 2. Who signed it, and how.
    if ! info="$(codesign -dvv "${app}" 2>&1)"; then
        echo "✗ no readable code signature:" >&2
        sed 's/^/    /' <<<"${info}" >&2
        failures=$((failures + 1))
    fi
    if grep -q '^Authority=Developer ID Application: ' <<<"${info}"; then
        echo "    ok: signed with a Developer ID Application certificate"
    else
        echo "✗ not signed with a 'Developer ID Application' certificate (ad hoc, development or Mac App Store signature?)" >&2
        failures=$((failures + 1))
    fi
    if grep -Eq 'flags=0x[0-9a-f]+\([^)]*runtime' <<<"${info}"; then
        echo "    ok: hardened runtime"
    else
        echo "✗ hardened runtime is not enabled on the main executable" >&2
        failures=$((failures + 1))
    fi
    team="$(sed -n 's/^TeamIdentifier=//p' <<<"${info}")"
    if [ "${team}" = "${TEAM_ID}" ]; then
        echo "    ok: Team ID ${team}"
    else
        echo "✗ Team ID is '${team:-none}', expected ${TEAM_ID}: an installed app only accepts updates from its own team" >&2
        failures=$((failures + 1))
    fi

    # 3. The ticket is stapled to the app itself (offline: no network involved).
    if out="$(xcrun stapler validate "${app}" 2>&1)"; then
        echo "    ok: notarization ticket is stapled (stapler validate)"
    else
        echo "✗ xcrun stapler validate failed (unstapled or not notarized):" >&2
        sed 's/^/    /' <<<"${out}" >&2
        failures=$((failures + 1))
    fi

    # 4. Gatekeeper's verdict, and that it rests on notarization.
    if out="$(spctl -a -vv -t exec "${app}" 2>&1)"; then
        if grep -q '^source=Notarized Developer ID' <<<"${out}"; then
            echo "    ok: Gatekeeper accepts it (spctl -a -vv -t exec: Notarized Developer ID)"
        else
            echo "✗ spctl accepted the app, but not as 'Notarized Developer ID':" >&2
            sed 's/^/    /' <<<"${out}" >&2
            failures=$((failures + 1))
        fi
    else
        echo "✗ spctl -a -vv -t exec rejected the app:" >&2
        sed 's/^/    /' <<<"${out}" >&2
        failures=$((failures + 1))
    fi

    # 5. The updater's own requirement, built the way UpdateSignatureVerifier
    #    builds it from the installed app (its bundle id and its Team ID),
    #    ending in `notarized`. This is what every client will ask of the zip.
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app}/Contents/Info.plist" 2>/dev/null)" || bundle_id=""
    if [[ "${bundle_id}" =~ ^[A-Za-z0-9.-]+$ ]] && [[ "${team}" =~ ^[A-Z0-9]{10}$ ]]; then
        requirement="anchor apple generic and identifier \"${bundle_id}\""
        requirement+=" and certificate leaf[subject.OU] = \"${team}\""
        requirement+=" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        requirement+=" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        requirement+=" and notarized"
        if out="$(codesign --verify --deep --strict --all-architectures -R "=${requirement}" "${app}" 2>&1)"; then
            echo "    ok: satisfies the updater's code requirement (… and notarized)"
        else
            echo "✗ does not satisfy the updater's code requirement:" >&2
            sed 's/^/    /' <<<"${out}" >&2
            failures=$((failures + 1))
        fi
    else
        echo "✗ cannot build the updater's requirement (bundle id '${bundle_id}', Team ID '${team:-none}')" >&2
        failures=$((failures + 1))
    fi

    if [ "${failures}" -ne 0 ]; then
        echo "✗ ${failures} release check(s) failed for ${app}" >&2
        return 1
    fi
    echo "    release check passed: ${app}"
    return 0
}

# Release or local test build (see RELEASE GATE above). A release is the
# default; the opt-out has to be spelled out.
TEAM_ID="${TEAM_ID:-58NDAKGRPT}"
LOCAL_BUILD="${LOCAL_BUILD:-0}"
case "${LOCAL_BUILD}" in
    0|1) ;;
    *) echo "✗ LOCAL_BUILD must be 0 or 1 (got '${LOCAL_BUILD}')" >&2; exit 2 ;;
esac
if [ "${LOCAL_BUILD}" = "1" ]; then
    NOTARIZE="${NOTARIZE:-0}"
else
    NOTARIZE="${NOTARIZE:-1}"
fi

PRODUCT="alphadcp"
DRY_RUN=0
VERIFY_APP=""
while [ $# -gt 0 ]; do
    case "$1" in
        --product)      PRODUCT="${2:?--product requires alphasub or alphadcp}"; shift 2 ;;
        --product=*)    PRODUCT="${1#--product=}"; shift ;;
        --dry-run)      DRY_RUN=1; shift ;;
        --verify-app)   VERIFY_APP="${2:?--verify-app requires the path of an .app}"; shift 2 ;;
        --verify-app=*) VERIFY_APP="${1#--verify-app=}"; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "✗ unknown argument: $1" >&2; usage; exit 2 ;;
    esac
done

# Check-only mode: nothing is built, signed, notarized or written.
if [ -n "${VERIFY_APP}" ]; then
    case "${VERIFY_APP}" in
        /*) ;;
        *) VERIFY_APP="${INVOCATION_DIR}/${VERIFY_APP}" ;;
    esac
    if verify_release_app "${VERIFY_APP}"; then exit 0; else exit 1; fi
fi

# Resolve everything product-specific in one place. Notarization credentials
# are deliberately NOT per-product: one Apple account, one team, one shared
# keychain profile used by both apps (see the notarization section below).
case "${PRODUCT}" in
    alphasub)
        # The mirror of the note in the AlphaSUB repository: that app ships
        # from its own tree now, and its plist, entitlements and appcasts went
        # with it. Fail here with a reason rather than four steps later with a
        # missing file.
        cat >&2 <<'EOM'
✗ AlphaSUB is no longer built from this repository.

  It lives at https://github.com/cobaltfilms/AlphaSub and packages itself:

      git clone https://github.com/cobaltfilms/AlphaSub.git
      cd AlphaSub
      swift build -c release --arch arm64  --product AlphaSub
      swift build -c release --arch x86_64 --product AlphaSub
      scripts/package-manual.sh
EOM
        exit 2
        ;;
    alphadcp)
        APP_NAME="AlphaDCP"
        SPM_PRODUCT="AlphaDCP"
        INFO_PLIST="Resources/AlphaDCP-Info.plist"
        ENTITLEMENTS="Resources/AlphaDCP.entitlements"
        ;;
    *)
        echo "✗ --product must be 'alphasub' or 'alphadcp' (got '${PRODUCT}')" >&2
        exit 2
        ;;
esac

# Marketing version. Override per release: VERSION=1.5.8 ./scripts/package-manual.sh
#
# The default now comes from the SELECTED PRODUCT'S Info.plist rather than a
# constant baked into this script. Two reasons:
#   1. The old default was 0.7.1 — many releases stale. Forgetting to pass
#      VERSION silently produced an artifact named after a years-old release.
#   2. The two products version independently (AlphaSub 1.5.x, AlphaDCP 1.0.x),
#      so a single shared default is wrong for at least one of them by
#      construction.
# The plist is authoritative, is already per-product, and is the same value
# that gets stamped into the bundle further down.
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${INFO_PLIST}" 2>/dev/null || true)}"
if [ -z "${VERSION}" ]; then
    echo "✗ Could not read CFBundleVersion from ${INFO_PLIST}, and VERSION was not set." >&2
    echo "  Pass one explicitly:  VERSION=1.5.8 $0 --product ${PRODUCT}" >&2
    exit 2
fi
SHORT_VERSION="${SHORT_VERSION:-${VERSION%%-*}}"
VOL_NAME="${APP_NAME} ${VERSION}"
# CHANNEL=beta stamps AlphaSubBuildChannel=beta in the packaged Info.plist
# (BuildChannel.betaFeaturesEnabled — collaboration and any other
# beta-tester-first feature) and suffixes the artifacts, so a beta build never
# overwrites the stable one of the same version.
CHANNEL="${CHANNEL:-stable}"
ARTIFACT_SUFFIX=""
if [ "${CHANNEL}" = "beta" ]; then
    ARTIFACT_SUFFIX="-beta"
    VOL_NAME="${APP_NAME} ${VERSION} beta"
fi
BUILD_DIR=".build"
# A release lands in dist/ under its release name. A local test build lands in
# dist/local/ under a name that no release step globs for, copies or uploads
# (release tooling promotes dist/<name>-beta.* to dist/<name>.* by name).
if [ "${LOCAL_BUILD}" = "1" ]; then
    DIST_DIR="dist/local"
    ARTIFACT_PREFIX="LOCAL-NOT-FOR-RELEASE-"
    VOL_NAME="${VOL_NAME} (LOCAL TEST BUILD)"
else
    DIST_DIR="dist"
    ARTIFACT_PREFIX=""
fi
DMG_PATH="${DIST_DIR}/${ARTIFACT_PREFIX}${APP_NAME}-${VERSION}${ARTIFACT_SUFFIX}.dmg"
ZIP_PATH="${DIST_DIR}/${ARTIFACT_PREFIX}${APP_NAME}-${VERSION}${ARTIFACT_SUFFIX}.zip"
# Artifacts are assembled here and moved to DIST_DIR only once every check has
# passed, so a failed run cannot leave a half-verified DMG or zip in dist/.
PENDING_DIR="${BUILD_DIR}/pending-artifacts"
ZIP_CHECK_DIR="${BUILD_DIR}/zip-check"
DMG_BUILD="${PENDING_DIR}/$(basename "${DMG_PATH}")"
ZIP_BUILD="${PENDING_DIR}/$(basename "${ZIP_PATH}")"
# Single-arch build outputs. The dual-arch `swift build --arch arm64 --arch
# x86_64` fat build is broken by SwiftPM workspace bugs in the ML deps, so we
# build each arch separately and lipo them here. IMPORTANT: run BOTH builds
# from the same source state before packaging:
#   swift build --build-system native -c release --arch arm64  --product "${SPM_PRODUCT}" -Xcc -I"${DECKLINK_INCLUDE}"
#   swift build --build-system native -c release --arch x86_64 --product "${SPM_PRODUCT}" -Xcc -I"${DECKLINK_INCLUDE}"
# DECKLINK_INCLUDE: the Blackmagic SDK Mac/include folder (see the SDI guard).
ARM_BIN="${BUILD_DIR}/arm64-apple-macosx/release/${APP_NAME}"
X86_BIN="${BUILD_DIR}/x86_64-apple-macosx/release/${APP_NAME}"

# A lookup of the keychain's identities; it signs nothing and asks for nothing.
DEVID_IDENTITY="$(security find-identity -v -p codesigning | grep -o 'Developer ID Application: [^"]*' | head -1 || true)"

if [ "${DRY_RUN}" = "1" ]; then
    if [ "${LOCAL_BUILD}" = "1" ]; then
        DRY_MODE="LOCAL TEST BUILD (LOCAL_BUILD=1) — not a release, nothing is verified"
    else
        DRY_MODE="RELEASE — Developer ID, notarization, staple and Gatekeeper checks are enforced"
    fi
    cat <<EOF
==> Dry run — resolved values (nothing built, signed, notarized or uploaded):
    product:        ${PRODUCT}
    APP_NAME:       ${APP_NAME}
    SPM product:    ${SPM_PRODUCT}   (build: swift build --build-system native -c release --arch <arch> --product ${SPM_PRODUCT} -Xcc -I<Blackmagic SDK Mac/include>)
    Info.plist:     ${INFO_PLIST}
    entitlements:   ${ENTITLEMENTS}
    VERSION:        ${VERSION} (short: ${SHORT_VERSION}, channel: ${CHANNEL})
    VOL_NAME:       ${VOL_NAME}
    mode:           ${DRY_MODE}
    NOTARIZE:       ${NOTARIZE}
    Developer ID:   ${DEVID_IDENTITY:-none found in the keychain}
    DMG:            ${DMG_PATH}
    ZIP:            ${ZIP_PATH}
    expected binaries:
      arm64:        ${ARM_BIN}
      x86_64:       ${X86_BIN}
EOF
    exit 0
fi

# Nothing below may leave a half-checked artifact behind.
cleanup_artifacts() { rm -rf "${PENDING_DIR}" "${ZIP_CHECK_DIR}"; }
trap cleanup_artifacts EXIT

if [ "${LOCAL_BUILD}" = "1" ]; then
    cat >&2 <<EOM
==> LOCAL_BUILD=1: this is a TEST build, not a release.
    No release check will run (Developer ID, notarization, staple, Gatekeeper),
    the result is written to ${DIST_DIR}/ as ${ARTIFACT_PREFIX}*, and the apps'
    updater would refuse it. NOTARIZE=${NOTARIZE}.
EOM
else
    # Release gate, part 1: refuse BEFORE the long steps (ffmpeg, signing,
    # uploading) when a release cannot possibly pass. An artifact of this
    # version left by an earlier run (possibly one made before this gate
    # existed) is removed first, so a refusal never leaves a stale, unchecked
    # zip lying where the release tooling looks.
    rm -f "${DMG_PATH}" "${ZIP_PATH}"
    gate_failed=0
    if [ "${NOTARIZE}" != "1" ]; then
        echo "✗ NOTARIZE=${NOTARIZE}: a release must be notarized." >&2
        gate_failed=1
    fi
    if [ -z "${DEVID_IDENTITY}" ]; then
        echo "✗ no 'Developer ID Application' signing identity in the keychain." >&2
        echo "  (A Mac App Store or ad hoc signature cannot be notarized, and the updater" >&2
        echo "  refuses anything that is not Developer ID signed and notarized.)" >&2
        gate_failed=1
    fi
    if [ "${gate_failed}" != "0" ]; then
        echo "  This script makes releases. For a local test build:" >&2
        echo "    LOCAL_BUILD=1 $0 --product ${PRODUCT}" >&2
        exit 1
    fi
fi

# ffmpeg/ffprobe are not built here: the LGPL builds come with AlphaShared's
# tool-binaries bundle, copied below with every other resource bundle.

# HARD GUARD (past incident: this script does NOT compile — it packages
# whatever binary is already in .build, and a stale build once shipped as a
# release). Fail loudly if the expected binary for the SELECTED product is
# missing, and refuse to package when any source file is newer than the
# binary. Override a proven false positive with ALLOW_STALE=1.
for f in "${INFO_PLIST}" "${ENTITLEMENTS}"; do
    if [ ! -f "${f}" ]; then
        echo "✗ required file for product '${PRODUCT}' not found: ${f}" >&2
        exit 1
    fi
done
if [ ! -f "${ARM_BIN}" ]; then
    echo "✗ expected binary not found: ${ARM_BIN}" >&2
    echo "  package-manual.sh does NOT compile. Build the selected product first:" >&2
    echo "    swift build --build-system native -c release --arch arm64  --product ${SPM_PRODUCT} -Xcc -I<Blackmagic SDK Mac/include>" >&2
    echo "    swift build --build-system native -c release --arch x86_64 --product ${SPM_PRODUCT} -Xcc -I<Blackmagic SDK Mac/include>" >&2
    exit 1
fi
if [ "${ALLOW_STALE:-0}" != "1" ]; then
    STALE_CHECK_BINS=("${ARM_BIN}")
    [ -f "${X86_BIN}" ] && STALE_CHECK_BINS+=("${X86_BIN}")
    # Every Swift source in this repository is AlphaDCP's.
    for bin in "${STALE_CHECK_BINS[@]}"; do
        newer="$(find Sources -type f -name '*.swift' -newer "${bin}" -print -quit)"
        if [ -n "${newer}" ] || [ Package.swift -nt "${bin}" ]; then
            echo "✗ ${bin} is older than the sources (e.g. ${newer:-Package.swift})." >&2
            echo "  This script packages whatever is in .build — rebuild first:" >&2
            echo "    swift build --build-system native -c release --arch arm64  --product ${SPM_PRODUCT} -Xcc -I<Blackmagic SDK Mac/include>" >&2
            echo "    swift build --build-system native -c release --arch x86_64 --product ${SPM_PRODUCT} -Xcc -I<Blackmagic SDK Mac/include>" >&2
            echo "  Override with ALLOW_STALE=1 only if you are sure the build is current." >&2
            exit 1
        fi
    done
fi

# HARD GUARD: SDI output. DeckLinkBridge (AlphaShared) compiles its real code
# only when it can see the Blackmagic SDK headers
# (`#if __has_include(<DeckLinkAPI.h>)`), and without them it compiles a stub
# SILENTLY: the app builds, launches, and says no Blackmagic device is there on
# a Mac whose card works in Desktop Video Setup. AlphaShared stopped carrying
# the headers when it went public (1.7.0: they are Blackmagic's, not ours to
# redistribute), so every build against 1.7.x needs them passed in, and
# AlphaSUB 1.8.6 and AlphaDCP 1.6.6 shipped without SDI output because nothing
# here checked. The stub announces itself in the binary, so check the binary.
DECKLINK_STUB_MARKER="Built without the Blackmagic Desktop Video SDK"
# Default: an AlphaShared clone beside this repository, with the SDK headers
# copied into its Vendor/DeckLinkSDK/include (ignored by git there).
DECKLINK_INCLUDE="${DECKLINK_INCLUDE:-${PWD}/../AlphaShared/Vendor/DeckLinkSDK/include}"
for bin in "${ARM_BIN}" "${X86_BIN}"; do
    [ -f "${bin}" ] || continue
    if strings "${bin}" | grep -q "${DECKLINK_STUB_MARKER}"; then
        echo "✗ ${bin} was built WITHOUT the Blackmagic SDK headers: no SDI output." >&2
        echo "  Rebuild both architectures with the headers (DeckLinkAPI.h must be in that folder):" >&2
        echo "    swift build --build-system native -c release --arch arm64  --product ${SPM_PRODUCT} -Xcc -I${DECKLINK_INCLUDE}" >&2
        echo "    swift build --build-system native -c release --arch x86_64 --product ${SPM_PRODUCT} -Xcc -I${DECKLINK_INCLUDE}" >&2
        if [ "${LOCAL_BUILD}" = "1" ] && [ "${ALLOW_NO_SDI:-0}" = "1" ]; then
            echo "  LOCAL_BUILD=1 ALLOW_NO_SDI=1: packaging it anyway; this build cannot ship." >&2
        else
            echo "  A local test build without SDI: LOCAL_BUILD=1 ALLOW_NO_SDI=1." >&2
            exit 1
        fi
    fi
done

RELEASE_BIN="${ARM_BIN}"
if [ -f "${ARM_BIN}" ] && [ -f "${X86_BIN}" ]; then
    echo "==> Creating universal binary (arm64 + x86_64)..."
    echo "    arm64:  $(date -r "${ARM_BIN}" '+%F %T')"
    echo "    x86_64: $(date -r "${X86_BIN}" '+%F %T')  (must be from the same source!)"
    lipo -create "${ARM_BIN}" "${X86_BIN}" -output "${BUILD_DIR}/${APP_NAME}-universal"
    RELEASE_BIN="${BUILD_DIR}/${APP_NAME}-universal"
else
    echo "==> x86_64 build missing — packaging arm64-only."
fi

# Strip symbol tables like Xcode does for app executables — halves the binary
# (and keeps the update zip under the release host's ~100 MB upload limit). Debug
# builds and dSYMs are unaffected; this only touches the packaged copy.
echo "==> Stripping symbols..."
STRIPPED="${BUILD_DIR}/${APP_NAME}-stripped"
cp "${RELEASE_BIN}" "${STRIPPED}"
strip -rSTx "${STRIPPED}"
RELEASE_BIN="${STRIPPED}"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
RESOURCES_DIR="Resources"
STAGING="${BUILD_DIR}/dmg-staging"

echo "==> Assembling ${APP_NAME}.app..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"
cp "${RELEASE_BIN}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

# Embed the Swift back-deployment libraries the binary links through @rpath.
# Xcode copies these into Contents/Frameworks for an app; SwiftPM does not.
# Since the Swift 6.2 toolchain every build links libswiftCompatibilitySpan,
# which macOS 26 carries in /usr/lib/swift and macOS 14 does not, so both apps
# died in dyld before main on macOS 14 ("Library not loaded:
# @rpath/libswiftCompatibilitySpan.dylib") while every Mac we tested on ran
# macOS 26. The binary's rpaths already list @executable_path/../Frameworks
# after /usr/lib/swift, so the system copy still wins where there is one.
SWIFT_BACKDEPLOY_DIR="$(dirname "$(xcrun --find swift)")/../lib"
for lib in $(otool -L "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" \
             | awk '$1 ~ /^@rpath\/libswift.*\.dylib$/ { sub("@rpath/", "", $1); print $1 }' \
             | sort -u); do
    src="$(ls "${SWIFT_BACKDEPLOY_DIR}"/swift-*/macosx/"${lib}" 2>/dev/null | tail -1)"
    if [ -z "${src}" ]; then
        echo "✗ ${APP_NAME} links @rpath/${lib}, and no swift-*/macosx directory" >&2
        echo "  in ${SWIFT_BACKDEPLOY_DIR} provides it." >&2
        exit 1
    fi
    mkdir -p "${APP_BUNDLE}/Contents/Frameworks"
    cp "${src}" "${APP_BUNDLE}/Contents/Frameworks/"
    echo "    embedded ${lib} from $(basename "$(dirname "$(dirname "${src}")")")"
done
cp "${INFO_PLIST}" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${SHORT_VERSION}" \
    "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || true
# CFBundleVersion too, not just the short string: stamping only the short one
# ships builds labelled "1.5.6b1 (1.5.5)" — the About box and the updater's
# build comparison then disagree with the marketing version.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${VERSION}" \
    "${APP_BUNDLE}/Contents/Info.plist"
echo "    bundled CFBundleVersion = ${VERSION}"
echo "    bundled CFBundleShortVersionString = ${SHORT_VERSION}"
/usr/libexec/PlistBuddy -c "Set :AlphaSubBuildChannel ${CHANNEL}" \
    "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || \
/usr/libexec/PlistBuddy -c "Add :AlphaSubBuildChannel string ${CHANNEL}" \
    "${APP_BUNDLE}/Contents/Info.plist"
echo "    bundled AlphaSubBuildChannel = ${CHANNEL}"
# The app icon the Info.plist names (CFBundleIconFile AlphaDCP).
ICON_SRC="${RESOURCES_DIR}/AlphaDCP.icns"
ICON_DST="AlphaDCP.icns"
if [ -f "${ICON_SRC}" ]; then
    cp "${ICON_SRC}" "${APP_BUNDLE}/Contents/Resources/${ICON_DST}"
    echo "    bundled icon ${ICON_DST}"
else
    echo "    WARNING: ${ICON_SRC} missing — the app will have no icon" >&2
fi

# Document icon, so a .alphadcp file in the Finder shows which app owns it. A
# CFBundleTypeIconFile naming a file that is not in Resources silently falls
# back to the generic page — which looks exactly like having no document icon
# at all. (The .alphasub type AlphaDCP also opens has no icon in this
# repository: AlphaSUB ships it.)
for DOC_ICON in AlphaDCPDocument.icns; do
    if [ -f "${RESOURCES_DIR}/${DOC_ICON}" ]; then
        cp "${RESOURCES_DIR}/${DOC_ICON}" "${APP_BUNDLE}/Contents/Resources/${DOC_ICON}"
        echo "    bundled document icon ${DOC_ICON}"
    else
        echo "    WARNING: ${RESOURCES_DIR}/${DOC_ICON} missing — documents will show the generic icon" >&2
    fi
done

# The licences travel with the binary: GPL-3.0-only, the DeckLink additional
# permission, and the third-party notices (ffmpeg, Grok, asdcplib, OpenSSL, the
# ClairMeta runtime…). A release without them is not one we may distribute.
for LEGAL in LICENSE LICENSE-DeckLink-exception.md THIRD-PARTY.md; do
    if [ ! -f "${LEGAL}" ]; then
        echo "✗ ${LEGAL} not found at the repository root — refusing to package." >&2
        exit 1
    fi
    cp "${LEGAL}" "${APP_BUNDLE}/Contents/Resources/${LEGAL}"
    echo "    bundled ${LEGAL}"
done

# Copy resource bundles from arm64 build (arch-neutral).
#
# The prefix is the SPM PACKAGE name, not the app name — SPM names every
# target's resource bundle "<Package>_<Target>.bundle" regardless of which
# executable product consumes it. NOT a bug: do not "fix" it to
# "${APP_NAME}_*.bundle", which would silently copy nothing for AlphaDCP.
#
# EVERY bundle, not a list of prefixes. This has now been wrong twice for the
# same reason: the glob was AlphaSub_* only, which dropped AlphaShared's naming
# tables and tool binaries; then AlphaSub_* plus AlphaShared_*, which dropped
# AlphaDCP's OWN bundle — AlphaDCP_AlphaDCPApp.bundle, holding every one of
# that app's localizations. Every AlphaDCP build up to and including 1.0.7 and
# 1.1.0b3 therefore shipped with no AlphaDCP-specific translations at all and
# ran in English whatever the system language, while the checker reported zero
# drift because the CATALOG was complete and only the bundle was not.
#
# SwiftPM puts resource bundles here and nothing else, so the correct glob is
# all of them. A prefix list is a list somebody has to remember to extend, and
# the failure is silent both times.
for bundle in .build/arm64-apple-macosx/release/*.bundle; do
    if [ -d "$bundle" ]; then
        cp -R "$bundle" "${APP_BUNDLE}/Contents/Resources/"
        # Lift compiled localizations up to Contents/Resources so SwiftUI Text()
        # (which localizes via Bundle.main) finds them, not just the sub-bundle.
        cp -R "$bundle"/*.lproj "${APP_BUNDLE}/Contents/Resources/" 2>/dev/null || true
        # The newer SwiftPM build system nests a bundle's resources under
        # Contents/Resources. The glob above then matches nothing and says so to
        # /dev/null: the app launched with every string of its own in English
        # (found on 2026-11-10, when a French session came up English).
        cp -R "$bundle"/Contents/Resources/*.lproj "${APP_BUNDLE}/Contents/Resources/" 2>/dev/null || true
        echo "    copied $(basename "$bundle")"
        COPIED_BUNDLES=$((${COPIED_BUNDLES:-0} + 1))
    fi
done
# A silently empty copy is how a packaged app loses its resources, so refuse to
# continue rather than produce an artifact that looks fine and misbehaves.
if [ "${COPIED_BUNDLES:-0}" -eq 0 ]; then
    echo "✗ no resource bundles copied — expected *.bundle in" >&2
    echo "  .build/arm64-apple-macosx/release. Build the release first." >&2
    exit 1
fi

# ---- ClairMeta runtime (AlphaDCP only) ------------------------------------
# QC runs ClairMeta, which is a Python package. The app used to look for a
# Python on the machine that had it and offer an installer when none did; on
# a suite nobody had run that installer on, QC said "ClairMeta not found".
# The interpreter now ships in the bundle, where `DCPValidator.bundledPython`
# looks first. It is copied BEFORE signing: `nested_mach_o` below finds its
# executables like any other bundled tool.
#
# Rebuilt when its pins moved, never silently skipped: a package without it
# looks fine and fails at the first QC, on somebody else's Mac.
if [ "${PRODUCT}" = "alphadcp" ]; then
    CM_RUNTIME="vendor/clairmeta-runtime"
    if [ ! -x "${CM_RUNTIME}/bin/python3" ] || [ ! -f "${CM_RUNTIME}/BUILD-INFO.txt" ] \
       || [ scripts/clairmeta-requirements.txt -nt "${CM_RUNTIME}/BUILD-INFO.txt" ] \
       || [ scripts/build-clairmeta-runtime.sh -nt "${CM_RUNTIME}/BUILD-INFO.txt" ]; then
        bash "$(dirname "$0")/build-clairmeta-runtime.sh"
    fi
    if [ ! -x "${CM_RUNTIME}/bin/python3" ]; then
        echo "✗ ${CM_RUNTIME} is missing — run scripts/build-clairmeta-runtime.sh" >&2
        exit 1
    fi
    cp -R "${CM_RUNTIME}" "${APP_BUNDLE}/Contents/Resources/clairmeta-runtime"
    echo "    bundled ClairMeta runtime ($(du -sh "${CM_RUNTIME}" | awk '{print $1}'),$(sed -n 's/^  clairmeta==/ ClairMeta /p' "${CM_RUNTIME}/BUILD-INFO.txt"))"
fi

# Prefer a Developer ID Application cert (the only kind that passes Gatekeeper
# for direct distribution + notarization). Fall back to whatever Apple cert is
# present, else ad-hoc. ENTITLEMENTS was resolved above: AlphaDCP's disables
# library validation so the hardened-runtime app can dlopen the Blackmagic
# DeckLinkAPI.framework (SDI output).
# Every Mach-O file under Resources, NUL-separated. `file` is the authority:
# a bundled tool has no extension to go by, and the previous name list missed
# grk_compress the day it was added.
nested_mach_o() {
    local bundle="$1"
    find "${bundle}/Contents/Resources" "${bundle}/Contents/Frameworks" -type f -print0 2>/dev/null \
    | while IFS= read -r -d '' f; do
        case "$(file -b "$f" 2>/dev/null)" in
            *Mach-O*) printf '%s\0' "$f" ;;
        esac
    done
}

# DEVID_IDENTITY was looked up above, and a release has already been refused if
# it is empty. Only a LOCAL_BUILD may fall back to the Mac App Store identity or
# to an ad hoc signature: neither can be notarized, neither can ship.
MAS_IDENTITY="$(security find-identity -v -p codesigning | grep -o '3rd Party Mac Developer Application: [^"]*' | head -1 || true)"
if [ -n "${DEVID_IDENTITY}" ]; then
    SIGNING_IDENTITY="${DEVID_IDENTITY}"
elif [ "${LOCAL_BUILD}" = "1" ] && [ -n "${MAS_IDENTITY}" ]; then
    SIGNING_IDENTITY="${MAS_IDENTITY}"
else
    SIGNING_IDENTITY=""
fi
if [ "${LOCAL_BUILD}" != "1" ]; then
    case "${SIGNING_IDENTITY}" in
        "Developer ID Application"*) ;;
        *)
            echo "✗ a release must be signed with a Developer ID Application identity (got '${SIGNING_IDENTITY:-none}')." >&2
            exit 1
            ;;
    esac
fi
if [ -n "${SIGNING_IDENTITY}" ]; then
    echo "==> Code signing with: ${SIGNING_IDENTITY}..."
    # Remove extended attributes / Finder detritus that codesign rejects.
    xattr -cr "${APP_BUNDLE}"
    # Sign nested helper executables (bundled ffmpeg/ffprobe live inside a
    # RESOURCE .bundle) FIRST, inside-out. `--deep` does NOT reliably apply a
    # secure timestamp / hardened runtime to Mach-O binaries buried in resource
    # dirs, so Apple rejects them ("not signed with a valid Developer ID /
    # no secure timestamp / hardened runtime not enabled"). Sign them explicitly.
    #
    # Found by NAME, not by a list. The list was ffmpeg, ffprobe,
    # grk_decompress, asdcp-unwrap, asdcp-info and *.dylib — and bundling
    # grk_compress for 1.1.0 added a binary nobody remembered to add to it.
    # Notarization failed on that one file, three errors deep, after a full
    # build and upload. A list that has to be maintained in step with the
    # bundle is a list that will be forgotten again, so this asks the FILES
    # what they are.
    while IFS= read -r -d '' nested; do
        echo "    signing nested: ${nested#${APP_BUNDLE}/}"
        codesign --force --sign "${SIGNING_IDENTITY}" --timestamp \
                 --options runtime "${nested}"
    done < <(nested_mach_o "${APP_BUNDLE}")
    codesign --force --deep --sign "${SIGNING_IDENTITY}" --timestamp \
             --options runtime --entitlements "${ENTITLEMENTS}" "${APP_BUNDLE}"
else
    echo "   WARNING: no Apple signing identity found. Falling back to ad-hoc signing."
    while IFS= read -r -d '' nested; do
        codesign --force --sign - --options runtime "${nested}"
    done < <(nested_mach_o "${APP_BUNDLE}")
    codesign --force --deep --sign - \
             --options runtime --entitlements "${ENTITLEMENTS}" "${APP_BUNDLE}"
fi
# The signed interpreter has to load its signed extension modules under the
# hardened runtime — lxml, cryptography's Rust core, freetype through ctypes.
# Asked of the bundle that is about to be notarized, with the flags the app
# passes, because a refusal here is otherwise found by an operator.
if [ "${PRODUCT}" = "alphadcp" ]; then
    CM_PY="${APP_BUNDLE}/Contents/Resources/clairmeta-runtime/bin/python3"
    if ! CM_VERSION="$("${CM_PY}" -B -s -W ignore -c \
            'import clairmeta, lxml.etree, cryptography, freetype; from clairmeta.dcp import DCP; print(clairmeta.__version__)' 2>/dev/null)"; then
        echo "✗ the bundled ClairMeta does not import once signed:" >&2
        "${CM_PY}" -B -s -c 'import clairmeta, lxml.etree, cryptography, freetype' 2>&1 | tail -5 >&2 || true
        exit 1
    fi
    if find "${APP_BUNDLE}/Contents/Resources/clairmeta-runtime" -newer "${APP_BUNDLE}/Contents/_CodeSignature/CodeResources" -type f | grep -q .; then
        echo "✗ running the bundled ClairMeta wrote into the signed bundle." >&2
        exit 1
    fi
    echo "==> bundled ClairMeta ${CM_VERSION} imports under the hardened runtime, and writes nothing"
fi
echo "==> Signature / entitlements:"
codesign -dv --entitlements - "${APP_BUNDLE}" 2>&1 | grep -iE "Authority=|disable-library-validation|runtime" | head -5 || true

# ---- Notarization --------------------------------------------------------
# SHARED by both products: one Apple account, one team, one keychain profile.
# Do NOT create a per-product profile — the comments below record releases
# lost to profile flakiness; doubling the profiles doubles that failure mode.
#
# Gatekeeper only clears a direct download silently if it is signed with a
# Developer ID cert AND notarized by Apple. Notarization is impossible for
# MAS/ad-hoc signatures, so we only attempt it when the Developer ID identity
# was actually used above. Credentials come from a one-time keychain profile:
#   xcrun notarytool store-credentials "AlphaSub-notary" \
#       --apple-id <your Apple ID> --team-id <your Team ID>
# (use an app-specific password from appleid.apple.com ▸ Sign-In & Security).
# Override the profile name with NOTARY_PROFILE=...; NOTARIZE=0 skips it, but
# only with LOCAL_BUILD=1 (a release without notarization is refused at the
# top of the script). NOTARIZE and TEAM_ID are resolved near the top.
NOTARY_PROFILE="${NOTARY_PROFILE:-AlphaSub-notary}"
# The Apple ID for the fallback below; there is no default.
APPLE_ID="${APPLE_ID:-}"
# Keychain service holding the app-specific password, used as the fallback
# credential when the notarytool profile can't be read (see below).
NOTARY_PW_SERVICE="${NOTARY_PW_SERVICE:-AlphaSub-notary-app-password}"
DID_NOTARIZE=0

# Resolve notarization credentials into NOTARY_AUTH[].
#
# The stored profile is preferred, but it has failed on five separate releases
# with "No Keychain password item found" — and not always because the keychain
# was locked. On 1.5.6 the login keychain reported `no-timeout` (unlocked)
# throughout, `store-credentials` re-ran and validated against Apple, and the
# item still could not be read back from any keychain in the search list. The
# app-specific password sits in the keychain as its own item, though, and
# notarytool accepts credentials directly — so fall back to that instead of
# failing a release over credential plumbing.
notary_auth_resolve() {
    if probe="$(xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" 2>&1)"; then
        NOTARY_AUTH=(--keychain-profile "${NOTARY_PROFILE}")
        NOTARY_AUTH_DESC="profile: ${NOTARY_PROFILE}"
        return 0
    fi
    local pw
    pw="$(security find-generic-password -s "${NOTARY_PW_SERVICE}" -w 2>/dev/null || true)"
    if [ -n "${APPLE_ID}" ] && [ -n "${pw}" ] && xcrun notarytool history \
            --apple-id "${APPLE_ID}" --team-id "${TEAM_ID}" --password "${pw}" >/dev/null 2>&1; then
        NOTARY_AUTH=(--apple-id "${APPLE_ID}" --team-id "${TEAM_ID}" --password "${pw}")
        NOTARY_AUTH_DESC="app-specific password from keychain item '${NOTARY_PW_SERVICE}'"
        echo "==> Notary profile '${NOTARY_PROFILE}' unreadable; using ${NOTARY_AUTH_DESC}."
        return 0
    fi
    return 1
}
case "${SIGNING_IDENTITY}" in
  "Developer ID Application"*)
    if [ "${NOTARIZE}" = "1" ]; then
        # ABORT rather than skip. This probe fails for a transient reason far
        # more often than a genuinely missing profile — the login keychain
        # re-locks during a release and every notarytool call then reports
        # "No Keychain password item found". Skipping produced a fully signed,
        # correctly versioned, UNNOTARIZED build that exited 0 and looked fine;
        # it is only caught by `stapler validate` afterwards, if you remember.
        # A release must never be able to fail this quietly.
        if ! notary_auth_resolve; then
            echo "   ERROR: cannot reach the notary service." >&2
            echo "          profile '${NOTARY_PROFILE}': ${probe}" >&2
            echo "          fallback keychain item '${NOTARY_PW_SERVICE}': unreadable or rejected" >&2
            echo >&2
            echo "   If the keychain is locked, unlock it and re-run:" >&2
            echo "     security unlock-keychain ~/Library/Keychains/login.keychain-db" >&2
            echo >&2
            echo "   To recreate the profile (run in Terminal, not over SSH):" >&2
            echo "     xcrun notarytool store-credentials \"${NOTARY_PROFILE}\" \\" >&2
            echo "         --apple-id ${APPLE_ID} --team-id ${TEAM_ID}" >&2
            echo >&2
            echo "   Or store the app-specific password once so the fallback works:" >&2
            echo "     security add-generic-password -s ${NOTARY_PW_SERVICE} \\" >&2
            echo "         -a ${APPLE_ID} -w <app-specific-password>" >&2
            echo >&2
            echo "   A release cannot skip notarization. For a local test build that is" >&2
            echo "   not a release: LOCAL_BUILD=1 (and NOTARIZE=0)." >&2
            exit 1
        fi
        echo "==> Notarizing (${NOTARY_AUTH_DESC})..."
        NOTARY_ZIP="${BUILD_DIR}/${APP_NAME}-notarize.zip"
        rm -f "${NOTARY_ZIP}"
        ditto -c -k --keepParent "${APP_BUNDLE}" "${NOTARY_ZIP}"
        xcrun notarytool submit "${NOTARY_ZIP}" "${NOTARY_AUTH[@]}" --wait
        rm -f "${NOTARY_ZIP}"
        echo "==> Stapling ticket to ${APP_NAME}.app..."
        xcrun stapler staple "${APP_BUNDLE}"
        DID_NOTARIZE=1
    else
        echo "==> NOTARIZE=0 — skipping notarization (LOCAL_BUILD only)."
    fi
    ;;
  *)
    echo "==> Signed with '${SIGNING_IDENTITY:-ad-hoc}' — cannot notarize (needs Developer ID); skipping."
    ;;
esac

# Release gate, part 2: the .app must already be a stapled release BEFORE a DMG
# or a zip exists. (The gate above should make a skipped notarization
# unreachable for a release; this is the check that does not rely on it.)
if [ "${LOCAL_BUILD}" != "1" ]; then
    if [ "${DID_NOTARIZE}" != "1" ]; then
        echo "✗ this release was not notarized and stapled — refusing to package it." >&2
        exit 1
    fi
    echo "==> Verifying the stapled app (before any DMG or zip is made)..."
    if ! verify_release_app "${APP_BUNDLE}"; then
        echo "✗ ${APP_NAME}.app is not a valid release (see above) — no DMG or zip was made, nothing was written to ${DIST_DIR}/." >&2
        exit 1
    fi
fi

echo "==> Building DMG..."
rm -rf "${PENDING_DIR}" "${ZIP_CHECK_DIR}"
mkdir -p "${PENDING_DIR}"
rm -rf "${STAGING}"
mkdir -p "${STAGING}"
cp -R "${APP_BUNDLE}" "${STAGING}/"
ln -s /Applications "${STAGING}/Applications"

# ULMO (LZMA) compression — UDZO/zlib leaves the DMG ~133 MB, which trips the
# release host's ~100 MB upload cap (413). ULMO brings it to ~76 MB.
hdiutil create \
    -volname "${VOL_NAME}" \
    -srcfolder "${STAGING}" \
    -ov -format ULMO \
    "${DMG_BUILD}" >/dev/null

rm -rf "${STAGING}"

# Staple the notarization ticket onto the DMG itself so first-launch Gatekeeper
# checks pass without a network round-trip. The DMG must be submitted to
# notarytool in its OWN right first: stapling needs a ticket keyed to the DMG's
# hash, and only the .app was submitted above. Skipping this submit is the
# historical "Error 65 / Record not found" abort that blocked the update-zip
# build every release. (The .app inside was already stapled above, so the
# update zip below inherits the app ticket regardless.)
if [ "${DID_NOTARIZE}" = "1" ]; then
    # Re-resolve first: the profile has gone unreadable *between* the app and
    # DMG submissions before, which left a stapled app beside an unnotarized
    # DMG and no update zip at all. Credentials resolved once at the top are
    # not guaranteed to still work ten minutes later.
    notary_auth_resolve || {
        echo "   ERROR: notary credentials became unusable before the DMG submit." >&2
        exit 1
    }
    echo "==> Notarizing DMG (submits the DMG hash so the staple succeeds)..."
    xcrun notarytool submit "${DMG_BUILD}" "${NOTARY_AUTH[@]}" --wait
    echo "==> Stapling ticket to DMG..."
    xcrun stapler staple "${DMG_BUILD}"
    # Release gate, part 3: the DMG's own ticket. A failure here is fatal.
    if ! xcrun stapler validate "${DMG_BUILD}"; then
        echo "✗ the DMG's notarization ticket does not validate — nothing was written to ${DIST_DIR}/." >&2
        exit 1
    fi
fi

echo "==> Building update zip..."
ditto -c -k --keepParent "${APP_BUNDLE}" "${ZIP_BUILD}"

# Release gate, part 4: what a client actually unpacks. The zip is the file the
# updater downloads, so check the app that comes OUT of it, not only the one that
# went in.
if [ "${LOCAL_BUILD}" != "1" ]; then
    echo "==> Re-checking the app as it comes out of the update zip..."
    mkdir -p "${ZIP_CHECK_DIR}"
    ditto -x -k "${ZIP_BUILD}" "${ZIP_CHECK_DIR}"
    if ! verify_release_app "${ZIP_CHECK_DIR}/${APP_NAME}.app"; then
        echo "✗ the update zip does not contain a valid release app — nothing was written to ${DIST_DIR}/." >&2
        exit 1
    fi
fi

# Every check passed (or this is a LOCAL_BUILD): only now do the artifacts
# appear where they can be picked up.
mkdir -p "${DIST_DIR}"
mv -f "${DMG_BUILD}" "${DMG_PATH}"
mv -f "${ZIP_BUILD}" "${ZIP_PATH}"

echo "==> Done."
echo "    DMG: ${DMG_PATH}  ($(du -h "${DMG_PATH}" | cut -f1))"
echo "    ZIP: ${ZIP_PATH}  ($(du -h "${ZIP_PATH}" | cut -f1))"
if [ "${LOCAL_BUILD}" = "1" ]; then
    echo "    LOCAL TEST BUILD — not a release, not verified. Do not upload or promote these files."
else
    echo "    Release verified: Developer ID signed, notarized, stapled (app, zip and DMG), Gatekeeper accepts it."
fi
