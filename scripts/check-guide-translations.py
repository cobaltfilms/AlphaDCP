#!/usr/bin/env python3
"""Structural drift checker for the translated User Guides.

The guide ships as one HTML document per language, sharing `guide.css` and
`img/`. Seven near-identical 780-line documents drift the moment anyone edits
the English one, and the failure is silent — a reader in French simply never
sees the section that was added.

This checks the bundled AlphaDCP guide (AlphaSUB's copy of this script checks
its own): it compares every
`index.<lang>.html` against `index.html` and reports:
  - sections present in English but missing from a translation (and vice versa)
  - images referenced by one and not the other
  - nav links that point at no section in that same file
  - blocks still identical to the English source (untranslated)

Exit codes:
  0 = every translation matches the English structure.
  1 = drift detected.

Run:
  python3 scripts/check-guide-translations.py
  python3 scripts/check-guide-translations.py --quiet
"""
import argparse
import html.parser
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GUIDES = {
    "AlphaDCP": ROOT / "Sources/AlphaDCP/App/Resources/UserGuide",
}

# Text that is legitimately identical across languages: product names, format
# names, keyboard glyphs, file extensions. Untranslated-block detection skips
# anything that is only these.
SHARED = re.compile(
    r"^[\s\d.,:;/&()\[\]+—–-]*"
    r"(AlphaSub|AlphaDCP|Pro|Free|DCP|KDM|CPL|OV|VF|MXF|EDL|CSV|FCPXML|SRT|WebVTT|TTML|IMSC|"
    r"EBU|STL|SCC|ASS|AVID|ISDCF|SMPTE|InterOp|CineCanvas|ClairMeta|DeckLink|SDI|HDMI|"
    r"Ollama|LM Studio|MTPLX|DaVinci|Resolve|Premiere|Final Cut|Netflix|Amazon|iTunes|"
    r"macOS|Mac|Macs|AES|RFC|JPEG|GPU|BITC|CEA|SDH|CPS|GAP|MIN|MAX|H\.264|HEVC|ProRes|DNx|"
    r"[\s\d.,:;/&()\[\]+—–-]|mul|en|fr|de|nl|es|pt|it)*$",
    re.I,
)


def sections(text):
    """Ordered list of (level, id) for every h1/h2/h3 carrying an id."""
    return re.findall(r"<h([123]) id=\"([a-z0-9-]+)\"", text)


def images(text):
    return sorted(set(re.findall(r'<img src="([^"]+)"', text)))


def nav_links(text):
    return re.findall(r'href="#([a-z0-9-]+)"', text)


def blocks(text):
    """Visible text of each <p>/<li>/<figcaption>, tags stripped."""
    out = []
    for m in re.finditer(r"<(p|li|figcaption)\b[^>]*>(.*?)</\1>", text, re.S):
        inner = re.sub(r"<[^>]+>", "", m.group(2))
        inner = re.sub(r"&[a-z]+;|&#\d+;", " ", inner)
        inner = " ".join(inner.split())
        if inner:
            out.append(inner)
    return out


def malformed(text):
    class P(html.parser.HTMLParser):
        def __init__(self):
            super().__init__()
            self.stack, self.errs = [], []
            self.void = {"br", "img", "hr", "meta", "link", "input"}

        def handle_starttag(self, t, a):
            if t not in self.void:
                self.stack.append(t)

        def handle_endtag(self, t):
            if t in self.void:
                return
            if not self.stack:
                self.errs.append(f"stray </{t}>")
                return
            if self.stack[-1] != t:
                self.errs.append(f"</{t}> closes <{self.stack[-1]}> at line {self.getpos()[0]}")
                if t in self.stack:
                    while self.stack and self.stack.pop() != t:
                        pass
            else:
                self.stack.pop()

    p = P()
    p.feed(text)
    return p.errs + [f"unclosed <{t}>" for t in p.stack]


def check_guide(name, guide_dir, quiet):
    """Check one guide directory. Returns True when drift was detected."""
    english = guide_dir / "index.html"
    if not english.exists():
        print(f"error: {english} not found")
        return True
    src = english.read_text(encoding="utf-8")
    en_sections, en_images, en_blocks = sections(src), images(src), blocks(src)

    translations = sorted(guide_dir.glob("index.*.html"))
    if not translations:
        print(f"{name}: no translated guides yet (index.<lang>.html). "
              "Nothing to check.")
        return False

    failed = False
    print(f"{name} English: {len(en_sections)} sections, {len(en_images)} images, "
          f"{len(en_blocks)} text blocks")

    for path in translations:
        lang = path.name[len("index."):-len(".html")]
        text = path.read_text(encoding="utf-8")
        problems = []

        errs = malformed(text)
        if errs:
            problems += [f"malformed HTML: {e}" for e in errs[:5]]

        got = sections(text)
        missing = [s for s in en_sections if s not in got]
        extra = [s for s in got if s not in en_sections]
        if missing:
            problems.append("missing sections: " + ", ".join(i for _, i in missing))
        if extra:
            problems.append("sections not in English: " + ", ".join(i for _, i in extra))
        if [i for _, i in got] != [i for _, i in en_sections] and not missing and not extra:
            problems.append("sections are in a different order than English")

        img = images(text)
        if img != en_images:
            for i in set(en_images) - set(img):
                problems.append(f"image missing: {i}")
            for i in set(img) - set(en_images):
                problems.append(f"image not in English: {i}")

        ids = {i for _, i in got}
        for link in nav_links(text):
            if link not in ids:
                problems.append(f"nav link points nowhere: #{link}")

        tr_blocks = blocks(text)
        if len(tr_blocks) != len(en_blocks):
            problems.append(
                f"{len(tr_blocks)} text blocks vs {len(en_blocks)} in English")
        else:
            same = [b for a, b in zip(en_blocks, tr_blocks)
                    if a == b and len(b) > 40 and not SHARED.match(b)]
            if same:
                problems.append(f"{len(same)} block(s) still identical to English")
                if not quiet:
                    for b in same[:3]:
                        problems.append(f"    · {b[:78]}…")

        if problems:
            failed = True
            print(f"\n{name} {lang}: {len(problems)} problem(s)")
            for p in problems[:14]:
                print(f"  - {p}")
        else:
            print(f"{name} {lang}: OK — {len(got)} sections, {len(img)} images, "
                  f"{len(tr_blocks)} blocks, all translated")

    return failed


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    failed = False
    for name, guide_dir in GUIDES.items():
        if check_guide(name, guide_dir, args.quiet):
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
