#!/usr/bin/env python3
"""Point an appcast at a release that already exists.

The appcast is the surface that actually delivers an update, so it is written
LAST and it is written by a script rather than by hand:

  * `json.dump` escapes the release notes. Hand-edited JSON has broken on a
    control character in a notes file before, and the failure lands on users'
    updaters rather than on the person editing.
  * The four fields move together. A `version` bumped without its `url` serves
    the new number from the old zip, which the updater reports as "not a valid
    update package" — an error that also means 404 and means sign-in page, so
    it tells you nothing about which of the three went wrong.

Usage:
    scripts/bump_appcast.py appcast-beta.json 1.6.0b7 v1.6.0b7 \\
        AlphaSub-1.6.0b7.zip notes.md
"""

import io
import json
import sys


def main() -> int:
    if len(sys.argv) != 6:
        print(__doc__)
        return 2

    path, version, tag, asset, notes_path = sys.argv[1:]

    with io.open(notes_path, encoding="utf-8") as handle:
        notes = handle.read().rstrip()

    with io.open(path, encoding="utf-8") as handle:
        appcast = json.load(handle)

    before = (appcast.get("version"), appcast.get("url"))

    appcast["version"] = version
    appcast["build"] = version
    appcast["notes"] = notes
    appcast["url"] = (
        "https://github.com/cobaltfilms/AlphaSub/releases/download/"
        f"{tag}/{asset}"
    )

    # Written with a trailing newline and stable key order so the diff shows the
    # release rather than a reformatting of the whole file.
    with io.open(path, "w", encoding="utf-8") as handle:
        json.dump(appcast, handle, ensure_ascii=False, indent=2)
        handle.write("\n")

    print(f"{path}")
    print(f"  version: {before[0]} -> {appcast['version']}")
    print(f"  url:     {before[1]}")
    print(f"        -> {appcast['url']}")
    print(f"  notes:   {len(notes)} chars")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
