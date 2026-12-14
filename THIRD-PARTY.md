# Third-Party Components & Source Offer

AlphaDCP's own code is licensed under the GNU General Public License, version 3
only (SPDX: `GPL-3.0-only`, `LICENSE`), with an additional permission for the
Blackmagic DeckLink SDK (`LICENSE-DeckLink-exception.md`). This file lists the
third-party components the AlphaDCP application contains, links or loads, and
is the **written source offer** the LGPL, GPL and AGPL require for the
components redistributed in the app in binary form.

## Swift package dependency: AlphaShared

AlphaDCP depends on one Swift package,
[AlphaShared](https://github.com/cobaltfilms/AlphaShared) (Cobalt Films,
GPL-3.0-only with the same DeckLink additional permission), pinned in
`Package.swift` and `Package.resolved`. AlphaShared brings the following into
the app; its own [`THIRD-PARTY.md`](https://github.com/cobaltfilms/AlphaShared/blob/main/THIRD-PARTY.md)
gives versions, licence files, exact sources and build scripts for each:

| Component | Licence | How AlphaDCP uses it |
|---|---|---|
| asdcplib (CineCert), linked as `ASDCPLib.xcframework` | BSD-3-Clause | MXF reading and writing, encryption |
| OpenSSL 3 `libcrypto` (in the XCFramework and beside the asdcp tools) | Apache-2.0 | cryptography for signing, encryption and KDMs |
| `asdcp-info`, `asdcp-unwrap` | BSD-3-Clause | MXF probing and unwrapping, as separate processes |
| ffmpeg / ffprobe (LGPL build, `--disable-gpl --disable-nonfree`) | LGPL-2.1-or-later | audio and video import and export, as separate processes |
| Grok (`grk_decompress`, `grk_compress`, its libraries and their Homebrew dependency libraries) | AGPL-3.0 (Grok); permissive (the libraries) | JPEG 2000 decode and encode, as separate processes |
| ISDCF language registry snapshot (`isdcf_languages.json`, data of 2026-03-03) | CC-BY-4.0, © InterSociety Digital Cinema Forum (ISDCF) | DCNC language codes |

These binaries are copied into the app bundle from AlphaShared's
`AlphaSubToolBinaries` resource bundle, with their licence texts beside them.
Grok is AGPL-3.0, which is why it is only ever started as a subprocess; its
complete corresponding source is the upstream tag named in AlphaShared's
`THIRD-PARTY.md`.

The ISDCF language codes are a snapshot of the ISDCF language registry
(<https://registry.isdcf.com/languages>), whose data is published in
<https://github.com/ISDCF/registries> (`src/main/data/languages.json`) under the
Creative Commons Attribution 4.0 International licence
(<https://creativecommons.org/licenses/by/4.0/>). The snapshot holds 328 of
that file's 330 entries (two have been added upstream since); one label has
since been corrected upstream, the other entries are unchanged. Copyright ©
InterSociety Digital Cinema Forum (ISDCF).

## Linked from macOS

- **libxml2** — MIT — the copy macOS provides (`-lxml2`). Its canonical XML
  (C14N) is what `Sources/AlphaDCP/XMLDSigC` uses to verify CPL and PKL
  signatures. Not redistributed.

## ClairMeta and its Python runtime (Apple Silicon)

AlphaDCP's QC runs [ClairMeta](https://github.com/Ymagis/ClairMeta) in a
Python interpreter that ships inside the app at
`Contents/Resources/clairmeta-runtime`. It is started as a separate process
for each validation and exchanges JSON with the app; nothing in it is linked
into AlphaDCP. On an Intel Mac, or when the runtime is absent, the app can
instead create a virtual environment with `pip install clairmeta` from PyPI,
at the user's request (File ▸ Install ClairMeta); nothing is redistributed in
that case.

- **Build script:** [`scripts/build-clairmeta-runtime.sh`](scripts/build-clairmeta-runtime.sh)
  pins the interpreter by SHA-256;
  [`scripts/clairmeta-requirements.txt`](scripts/clairmeta-requirements.txt)
  pins every package by hash. The runtime is built at packaging time and is not
  committed. The versions shipped are listed in the bundle at
  `clairmeta-runtime/BUILD-INFO.txt`.
- **Licence texts:** bundled unmodified — CPython's at
  `clairmeta-runtime/lib/python3.12/LICENSE.txt` (which also covers the
  libraries python-build-standalone compiles into the interpreter), each
  package's in its `*.dist-info` directory under `site-packages`, and
  FreeType's (`FREETYPE-LICENSE.TXT`, `FTL.TXT`, copied from
  [`licenses/FreeType/`](licenses/FreeType/)) beside `libfreetype.dylib` in
  `site-packages/freetype/`.
- **Source:** every component is the unmodified upstream release; the sources
  are the corresponding versions at the URLs below.

| Component | Version | Licence | Source |
|---|---|---|---|
| CPython ([python-build-standalone](https://github.com/astral-sh/python-build-standalone) 20261110 build, arm64) | 3.12.16 | PSF-2.0 (and the licences listed in its `LICENSE.txt`) | <https://www.python.org/downloads/source/>, <https://github.com/astral-sh/python-build-standalone> |
| ClairMeta | 1.6.2 | BSD-3-Clause | <https://pypi.org/project/clairmeta/> |
| dicttoxml | 1.7.16 | **GPL-2.0** | <https://pypi.org/project/dicttoxml/> |
| pycountry (databases only; its translation catalogs are not shipped) | 26.2.16 | **LGPL-2.1-only** | <https://pypi.org/project/pycountry/> |
| lxml (with libxml2 and libxslt, MIT) | 6.1.3 | BSD-3-Clause | <https://pypi.org/project/lxml/> |
| cryptography (with OpenSSL, Apache-2.0) | 50.0.2 | Apache-2.0 OR BSD-3-Clause | <https://pypi.org/project/cryptography/> |
| cffi | 2.1.1 | MIT-0 | <https://pypi.org/project/cffi/> |
| pycparser | 3.12 | BSD-3-Clause | <https://pypi.org/project/pycparser/> |
| freetype-py | 2.5.1 | BSD-3-Clause | <https://pypi.org/project/freetype-py/> |
| FreeType (the `libfreetype.dylib` inside the freetype-py wheel) | 2.13.2 | dual FTL / GPL-2.0-or-later; **used under the FTL** | <https://freetype.org/download.html> |
| python-dateutil | 4.0.0 | BSD-3-Clause (and Apache-2.0) | <https://pypi.org/project/python-dateutil/> |
| tzdata | 2026.6 | Apache-2.0 | <https://pypi.org/project/tzdata/> |
| xmltodict | 1.0.4 | MIT | <https://pypi.org/project/xmltodict/> |

Portions of this software are copyright © 2023 The FreeType Project
(<https://freetype.org>). All rights reserved.

FreeType is offered under two mutually exclusive licences, the FreeType
License (FTL) and the GNU GPL version 2 or later. AlphaDCP takes it under the
**FTL**: the library ships inside a Python runtime beside packages under other
licences and runs as a separate process, and the FTL asks only for the credit
line above, which this file and the User Guide's Credits carry. (Upstream notes
that the FTL is compatible with GPL version 3.) Both upstream texts, for
FreeType 2.13.2, are in [`licenses/FreeType/`](licenses/FreeType/).

dicttoxml and pycountry are replaceable: they are plain files under
`site-packages`, and the interpreter loads whatever version is put there.

## Loaded at run time, not distributed: Blackmagic DeckLink

SDI/HDMI output uses the Blackmagic **Desktop Video SDK** through AlphaShared's
`DeckLinkBridge`. The SDK headers are **not distributed** with AlphaDCP or
AlphaShared: without them the bridge compiles a stub that reports no devices
(see `README.md`). A build made with the headers compiles the SDK's dispatch
source, which at run time loads `DeckLinkAPI.framework` from the user's own
Desktop Video installation; the framework is never shipped. Conveying such a
build is allowed by the additional permission in
[`LICENSE-DeckLink-exception.md`](LICENSE-DeckLink-exception.md) (GPL-3.0
section 7); Blackmagic Design's own files stay under Blackmagic's terms.

## Not third-party

The app icons (`Resources/*.icns`, `Resources/AlphaDCP-1024.png`) are drawn by
`scripts/make-alphadcp-icon.py` and `scripts/make-document-icons.py` and are
part of AlphaDCP. AlphaDCP bundles no fonts: subtitle fonts are the user's own
or the macOS system fonts.

---
If you cannot access any of the URLs above, write to <issues@alpha-sub.com> and
we will provide the corresponding source on physical media at cost, for three
years after the release that shipped it.
