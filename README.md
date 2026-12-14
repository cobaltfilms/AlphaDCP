# AlphaDCP

Digital Cinema Package authoring, packaging and QC for macOS, by Cobalt Films.

AlphaDCP **builds** DCPs: it gathers picture, sound and subtitle assets into
reels and compositions, writes SMPTE and InterOp packages (CPL, PKL,
ASSETMAP, MXF track files, signatures and encryption), issues KDMs, and checks
packages against the standards before they leave the building. Its sibling
[AlphaSUB](https://github.com/cobaltfilms/AlphaSub), the subtitling editor,
**reads** them; both are built on the shared Swift package
[AlphaShared](https://github.com/cobaltfilms/AlphaShared).

```
AlphaShared  ──┬──▶  AlphaSUB   subtitling
               └──▶  AlphaDCP   this repository
```

## Licence

AlphaDCP is free software under the **GNU General Public License, version 3
only** (SPDX: `GPL-3.0-only`, [`LICENSE`](LICENSE)), with an additional
permission for the Blackmagic DeckLink SDK
([`LICENSE-DeckLink-exception.md`](LICENSE-DeckLink-exception.md), GPL-3.0
section 7), like every app of the Alpha suite. Third-party components and
their licences are listed in [`THIRD-PARTY.md`](THIRD-PARTY.md).

Copyright © 2026 Cobalt Films. Contributions are accepted under the same terms —
GPL-3.0-only with the DeckLink additional permission — so that the permission
covers every part of the program.

## Requirements

- macOS 14 or later.
- Xcode with Swift 5.10 or later (a stock toolchain: no private package, no
  credentials).
- Network access on the first build: SwiftPM fetches AlphaShared from GitHub,
  and AlphaShared fetches its `ASDCPLib.xcframework` from a public GitHub
  release.

## Build and run

```bash
swift build
bash scripts/run-dcp.sh          # builds, wraps the binary in an .app bundle and launches it
CONFIG=release bash scripts/run-dcp.sh
```

A bare SwiftPM executable has no Info.plist, so no bundle identifier, no
document types and no Dock identity; `run-dcp.sh` assembles a minimal app
bundle around it from `Resources/AlphaDCP-Info.plist`.

### SDI output and the DeckLink SDK

SDI/HDMI output to Blackmagic cards goes through AlphaShared's
`DeckLinkBridge`, which compiles its real code only when it can see the
Blackmagic **Desktop Video SDK** headers. They are Blackmagic's and are not
distributed with AlphaDCP or AlphaShared. Without them the bridge compiles a
stub: the app builds and runs, and reports no Blackmagic device. To build with
SDI output, download the Desktop Video SDK from Blackmagic Design and pass its
`Mac/include` folder:

```bash
swift build -Xcc -I/path/to/SDK/Mac/include
DECKLINK_INCLUDE=/path/to/SDK/Mac/include bash scripts/run-dcp.sh
```

`run-dcp.sh` and `scripts/package-manual.sh` look in
`../AlphaShared/Vendor/DeckLinkSDK/include` when `DECKLINK_INCLUDE` is not
set. `package-manual.sh` refuses a binary built without the headers.
Conveying such a build is covered by the DeckLink additional permission above.

## Layout

| Target | Path | Purpose |
|---|---|---|
| `AlphaDCPKit` | `Sources/AlphaDCP/Kit` | Asset pool, reels, CPL/PKL model, project archive, key management |
| `AlphaDCPValidation` | `Sources/AlphaDCP/Validation` | Integrity rules, acceptance checks, font delivery, signature verification |
| `AlphaDCPXMLDSigC` | `Sources/AlphaDCP/XMLDSigC` | libxml2 canonical XML, for verifying CPL and PKL signatures |
| `AlphaDCPApp` | `Sources/AlphaDCP/App` | `@main`, SwiftUI windows, reel editor, export panels, the User Guide |

Everything else — the DCP readers and writers, MXF, KDM, colour, playback,
naming, UI chrome and the bundled tool binaries (ffmpeg, Grok, asdcplib tools)
— comes from AlphaShared.

### One dependency, on purpose

This package depends on AlphaShared and nothing else: no MLX, no WhisperKit,
no FluidAudio, no swift-transformers. That is what lets AlphaDCP build on a
stock toolchain, and it is a property that has to be defended in
`Package.swift` rather than assumed.

## Tests

```bash
swift test
swift test --filter AlphaDCPKitTests
swift test --filter AlphaDCPValidationTests
```

Run the suite serially. Several timing tests fail under `--parallel` from CPU
starvation rather than from any regression, and two `swift test` runs at once
do the same to each other.

A plain `swift test` on a fresh clone passes. Tests that need material not in
the repository — real cinema packages, encrypted MXFs, masters, a signer —
skip and say what they look for. Real-world material is never committed: it
belongs to its rights holders. To run them, point the variables at local
copies:

| Variable | Holds |
|---|---|
| `ALPHADCP_SAMPLES` | a samples folder: `encrypted_dcp/encrypted_sub.mxf`; `demo-dcp/film/` with the "A Quiet Sea" demo package (render tests); any DCPs for the subtitle-timing walk |
| `ALPHASUB_DCP_TEST_ROOTS` | colon-separated folders of DCPs for the subtitle-timing walk (overrides `ALPHADCP_SAMPLES` there) |
| `ALPHADCP_TEST_DCP_ROOT` | a folder of DCPs for the acceptance suite |
| `ALPHADCP_TEST_SIGNED_DCP` | signed packages, colon-separated |
| `ALPHADCP_TEST_J2C_DCP` (`_KEYS`, `_ALL`) | a package for the JPEG 2000 profile check, its `.dcpdig` |
| `ALPHADCP_TEST_MXF_DUMP` | an `asdcp-info -i -H -d` dump of a conformant picture MXF |
| `ALPHADCP_TEST_BROKEN_FONT_DCP`, `ALPHASUB_TEST_SUBKEY` | a package whose subtitle font fails, and its subtitle key |
| `ALPHADCP_MXF_MASTER_SAMPLE`, `ALPHADCP_PRO_CODEC_SAMPLE` | an OP1a MXF master, a DNxHD/DNxHR `.mov` |
| `ALPHADCP_REAL_PROJECTS` | `.alphadcp` projects saved by earlier builds |
| `CREDITS_DCP`, `QC_SAMPLE_PACKAGE` | a package for credits detection, for the QC session |
| `ALPHADCP_KDM_ROUNDTRIP=1` | uses this Mac's signer for a KDM round trip |
| `ALPHADCP_DOLBY_LIVE` | Dolby serial numbers: queries Dolby's public certificate site |

Render and benchmark tests run only when asked (`ALPHADCP_MAIN_RENDER_OUT`,
`ALPHADCP_TIMELINE_RENDER_DIR`, `ALPHADCP_RENDER_*`, `ALPHADCP_TIMELINE_BENCH=1`,
`ALPHADCP_LINKED_SPEED=1`); generators write only where told
(`ALPHADCP_FIXTURE_OUT`, `ALPHADCP_WRITE_V1_FIXTURE`).

## Localisation and the User Guide

The interface speaks English, French, German, Dutch, Spanish, Portuguese and
Italian. `Localization/AlphaDCP.xcstrings` holds the strings only AlphaDCP
renders; AlphaShared's `Localization/Shared.xcstrings` the ones shared code
renders. `scripts/gen_localizations.py` is the source of truth:

```bash
python3 scripts/gen_localizations.py      # writes Localization/AlphaDCP.xcstrings
scripts/build-localizations.sh            # merges with AlphaShared's catalog, compiles the .lproj
python3 scripts/check-localizations.py    # must not report anything MISSING
```

The offline User Guide (Help ▸ AlphaDCP User Guide) is
`Sources/AlphaDCP/App/Resources/UserGuide/`, one HTML file per language;
`python3 scripts/check-guide-translations.py` checks that every translation
has the structure of the English one.

## Releases

Signed and notarised builds are published from tags `alphadcp-v…` as releases
of [cobaltfilms/AlphaSub](https://github.com/cobaltfilms/AlphaSub/releases),
whose appcasts (`appcast-dcp.json`, `appcast-dcp-beta.json`) feed the in-app
updater; see also <https://alpha-sub.com>. `scripts/package-manual.sh` makes
the app bundle, zip and DMG. It does **not** compile: build both
architectures first, or it will package a stale binary.

```bash
swift build -c release --arch arm64  --product AlphaDCP -Xcc -I/path/to/SDK/Mac/include
swift build -c release --arch x86_64 --product AlphaDCP -Xcc -I/path/to/SDK/Mac/include
scripts/package-manual.sh                 # LOCAL_BUILD=1 for an unsigned test build
```

A release needs a Developer ID Application identity and a notarytool keychain
profile (`NOTARY_PROFILE`); the script explains what it is missing.

## Reporting issues

Report bugs and requests at <https://github.com/cobaltfilms/AlphaDCP/issues>,
or write to <issues@alpha-sub.com>. Please never attach real content keys,
KDMs, certificates or client material to a public issue.
