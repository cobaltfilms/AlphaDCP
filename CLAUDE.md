# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

AlphaDCP is a macOS-native Digital Cinema Package authoring, packaging and QC
tool (macOS 14+) built with Swift Package Manager.

**AlphaDCP builds DCPs; AlphaSUB reads them.** That line is the product
boundary. Picture playback is deliberately on both sides — do not "clean up"
DCP playback out of AlphaSUB.

| Repository | Holds |
|---|---|
| `AlphaDCP` (here) | The AlphaDCP app: asset pool, reels, CPL/PKL, validation, export |
| `AlphaShared` | Model, formats, DCP read/write, MXF, KDM, colour, UI chrome, video, tool binaries |
| `AlphaSub` | The AlphaSUB app: subtitling editor |

### Most of the DCP machinery is not in this repository

The readers, writers, MXF wrapping, KDM, naming and playback are all
`AlphaShared` products (github.com/cobaltfilms/AlphaShared). SwiftPM checks it
out at `.build/checkouts/AlphaShared`, which is **read-only build output** —
editing there is discarded on the next resolve. To change shared code: edit a
clone of AlphaShared, commit, tag, then raise the version in this repository's
`Package.swift`. For a change still in progress,
`swift package edit AlphaShared --path ../AlphaShared` works, but `unedit`
before committing, and never commit the `Packages/` symlink it creates.

What both apps need is written once in AlphaShared, never copied per app.

## One line: everything is on `main`

There is no beta branch. All work lands on `main`.

- **AlphaShared is a version range:** `.upToNextMinor(from: "1.7.7")` on the
  public GitHub URL, so moving to a new minor is always an explicit bump here.
- **Project format:** before touching `DCPProject.formatVersion` or
  `DCPProjectArchive`, read how old `.alphadcp` files are upgraded
  (`DCPProjectMigrator`, `ProjectUpgradeTests`): a project saved by any
  released build must still open.

## One dependency, on purpose

This package depends on `AlphaShared` and nothing else — no MLX, no WhisperKit,
no FluidAudio. That is what lets AlphaDCP build on a stock toolchain without
credentials of any kind, and it has to be defended in `Package.swift` rather
than assumed.

## Commands

```bash
# Build and launch
bash scripts/run-dcp.sh

swift build
swift test
swift test --filter AlphaDCPKitTests
swift test --filter AlphaDCPValidationTests
```

Run the suite serially; several timing tests fail under `--parallel` from CPU
starvation rather than any regression. Verify a failure in isolation before
believing it, and never run two `swift test` at once.

Tests needing real cinema media that is in no repository (encrypted MXFs, full
packages) skip by default and say so. Point them at a local copy:

```bash
ALPHADCP_SAMPLES=/path/to/samples swift test
```

README.md lists every variable. Real-world material is never committed: it
belongs to its rights holders. Never put a real film title, company, person,
cinema, projector or server serial, content key, KDM, certificate or absolute
path to your machine in a test, a comment or a fixture — use the demo film
"A Quiet Sea" (`AQuietSea`), `ExampleFilm`, distributor `XYZ`, invented cinema
names, serials like `Barco-ICMP.0000000001`, addresses in 192.0.2.0/24.

### DeckLink

AlphaShared carries no Blackmagic SDK headers. Without `-Xcc -I<SDK>/Mac/include`
its `DeckLinkBridge` compiles a stub **silently** — the app builds, runs, and
sees no card. `run-dcp.sh` and `package-manual.sh` read `DECKLINK_INCLUDE`
(default `../AlphaShared/Vendor/DeckLinkSDK/include`); `package-manual.sh`
refuses a stub binary. Never commit the headers.

## Architecture

| Target | Path | Purpose |
|--------|------|---------|
| `AlphaDCPKit` | `Sources/AlphaDCP/Kit/` | Asset pool, reels, composition model, project archive |
| `AlphaDCPValidation` | `Sources/AlphaDCP/Validation/` | Integrity rules, acceptance checks, font delivery |
| `AlphaDCPXMLDSigC` | `Sources/AlphaDCP/XMLDSigC/` | libxml2 C14N for XML signature verification |
| `AlphaDCPApp` | `Sources/AlphaDCP/App/` | `@main`, SwiftUI windows, reel editor, export panels |

`AlphaDCPModel` owns the `PlaybackEngine` but does not republish it. A view that
observes the model and not the engine renders a frozen everything — the tell is
a moving timecode with static subtitles, markers and inspector. This has caused
three separate "feature broken" reports.

Panels must not cache the store: a pane holding its own copy of the CPL array
and writing it back wholesale silently reverts edits made anywhere else.

## Open source

AlphaDCP, AlphaShared and every app of the Alpha suite are **open source under
GPL-3.0-only** (with the DeckLink additional permission in
`LICENSE-DeckLink-exception.md`); the public home of each repository is
`github.com/cobaltfilms/<Repo>`. The only contact address is
issues@alpha-sub.com.

- **Nothing secret or private may live in the sources**: no token, key,
  certificate, host name, LAN address or client material.
- The shared updater reads a public, anonymous feed and carries no credential.
  AlphaDCP's feed is `UpdateFeed.alphaDCP`, chosen by bundle identifier
  (`be.cobaltfilms.alphadcp`) when `UpdateManager()` is built;
  `UpdateFeedTests` fails if the two ever stop matching.
- Third-party obligations are in `THIRD-PARTY.md`: grok stays AGPL and a
  subprocess, ffmpeg LGPL, asdcplib BSD-3, OpenSSL Apache-2.0, and the bundled
  ClairMeta runtime (CPython and its packages, among them dicttoxml GPL-2.0 and
  pycountry LGPL-2.1) runs as a separate process.

## Releasing

AlphaDCP ships from tags prefixed `alphadcp-v…`, with
`Resources/AlphaDCP-Info.plist` and its own appcasts (`appcast-dcp.json`,
`appcast-dcp-beta.json`, kept in the AlphaSub repository, where the release
assets are published). Every release must be Developer ID signed, notarised
and stapled: installed copies refuse anything else.

`scripts/package-manual.sh` does **not** compile. Build both arches first, with
the DeckLink headers, or it will happily package a stale binary:

```bash
swift build -c release --arch arm64  --product AlphaDCP -Xcc -I"$DECKLINK_INCLUDE"
swift build -c release --arch x86_64 --product AlphaDCP -Xcc -I"$DECKLINK_INCLUDE"
scripts/package-manual.sh
```

## Localization

Two catalogs, one bundle:

- `Localization/AlphaDCP.xcstrings` — strings only AlphaDCP renders.
- AlphaShared's `Localization/Shared.xcstrings` — strings shared code renders.
  Both apps carry these, because `LocalizedStringKey` resolves against
  `Bundle.main`, which is the running app's bundle.

```bash
python3 scripts/gen_localizations.py      # T in this file is the source of truth
scripts/build-localizations.sh            # merge + compile .lproj
python3 scripts/check-localizations.py    # must not report anything MISSING
```

**Re-run `build-localizations.sh` whenever you add a string.** Skipping it is
silent — the catalog has the translation, the bundle does not, and the app ships
English. It already happened: the asset-rename and MXF frame-rate strings
shipped untranslated in 1.0.6.

### The User Guide

`Sources/AlphaDCP/App/Resources/UserGuide/` holds `index.html` and one
`index.<lang>.html` per interface language, sharing `guide.css` and `img/`.
Help ▸ AlphaDCP User Guide loads it through `DCPGuideResources`, which probes
`AlphaDCP_AlphaDCPApp.bundle` — the bundle is named after the *package*, and
the pre-split name `AlphaSub_…` left every release up to 1.2.5 saying "User
Guide not available" while shipping the whole guide. `DCPGuideResourcesTests`
fails if the name and the build ever disagree again.

```bash
python3 scripts/check-guide-translations.py   # every translation must match index.html's structure
```

Edit the English guide, then make the same structural change in all six
translations; the checker refuses a section, image or paragraph that exists in
one and not the other.

A new or replaced screenshot is taken on the "A Quiet Sea" demo package, of
the app window alone (no menu bar, no desktop), on the current version: never
on a client's film, its titles, frames, subtitles or asset UUIDs.

## DCP gotchas worth knowing before editing

- The CPL mirrors the track file. Colour ULs, MCA sub-descriptors and Language
  have each been reported by validators as a "value mismatch" when the real
  fault was the CPL not carrying what the MXF says.
- `IssueDate` must be UTC written as `+00:00` — never `Z`, never fractional,
  exactly 25 characters. A lab rejected `+02:00` and a server rejected `Z`.
- DCP hex colour is `AARRGGBB` (alpha first); use `DCPColor`, not
  `TextColor(hex:)`.
- Hposition is centre-relative, not left-origin.
- `MainMarkers` element order is normative, and it is not a track file.
- Reel binding is the authority for reel-local timing, not the `dcp_reel_local`
  stamp.
