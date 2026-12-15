#!/usr/bin/env python3
r"""Localization drift checker for AlphaDCP.

Compares the keys authored in scripts/gen_localizations.py against the
user-facing string literals used in this app's Sources/ and in the AlphaShared
checkout it builds against. The catalog checked is the same union the app
bundles: AlphaShared's Shared.xcstrings plus this app's own. Reports:
  - Keys in the catalog that are not used in source (dead translations).
  - String literals in source that are not in the catalog (missing translations).
  - Catalog keys or translations containing a raw Swift interpolation (a
    backslash-paren marker) — those can never match at runtime and always
    fail the check.
  - Language columns with empty values for any key (incomplete translations).

KEY FORMAT — read this before touching the extractor or the catalog.

SwiftUI does NOT look up the raw Swift source of an interpolated literal.
Text("Reel \(index + 1)") builds the LocalizedStringKey "Reel %lld": every
interpolation becomes a printf-style placeholder chosen by the interpolated
type (verified empirically against a test bundle; see gen_localizations.py):

    String / Bool / CustomStringConvertible / other objects -> %@
    Int                                                     -> %lld
    Double                                                  -> %lf

String(localized:) behaves the same way via String.LocalizationValue. The
extractor below therefore parses each literal the way the Swift compiler
would — including nested quotes and parens inside interpolations — and emits
that runtime key. Catalog keys must be authored in the SAME placeholder form;
the checker fails loudly on any catalog entry still holding a raw `\(`.

Exit codes:
  0 = no drift, all languages complete.
  1 = drift or incomplete translations detected.

Run:
  python3 scripts/check-localizations.py            # report + fail on drift
  python3 scripts/check-localizations.py --strict    # also fail on empty langs
  python3 scripts/check-localizations.py --quiet     # only print summary
"""
import argparse
import importlib.util
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# This app's sources, plus the shared package's — a string in AlphaSubUI is
# displayed by this app, so it must be checked against this app's catalog.
SHARED_CHECKOUT = ROOT / ".build" / "checkouts" / "AlphaShared"
# `swift package edit AlphaShared --path …` builds against Packages/AlphaShared
# and takes the checkout away: that clone is then what the app builds.
if (ROOT / "Packages" / "AlphaShared" / "Localization").is_dir():
    SHARED_CHECKOUT = ROOT / "Packages" / "AlphaShared"
SOURCES = [ROOT / "Sources" / "AlphaDCP", SHARED_CHECKOUT / "Sources"]
GEN_LOC = ROOT / "scripts" / "gen_localizations.py"
SHARED_GEN = SHARED_CHECKOUT / "scripts" / "gen_localizations.py"


def _load(path):
    spec = importlib.util.spec_from_file_location("gen_loc", path)
    mod = importlib.util.module_from_spec(spec)
    mod.__name__ = "gen_loc"  # suppress build() side effects
    spec.loader.exec_module(mod)
    return mod.T, mod.LANGS


def load_catalog_keys():
    """The effective catalog: the shared keys plus this app's own.

    This mirrors what scripts/build-localizations.sh compiles into the app
    bundle. Checking only the app's own catalog would report every shared
    string as missing; checking only its own sources would report every shared
    key as unused. Both halves have to be present or the report is noise.

    A missing checkout is fatal rather than a warning: without it the shared
    half of the catalog and the shared half of the sources both vanish, the
    counts still look plausible, and the run reports drift that isn't there.
    """
    if not SHARED_GEN.exists():
        sys.exit(
            f"✗ AlphaShared checkout not found at {SHARED_CHECKOUT}.\n"
            f"  Run 'swift package resolve' first — this check needs the shared\n"
            f"  catalog and the shared sources, and without them its report is\n"
            f"  meaningless rather than merely incomplete."
        )
    shared_T, langs = _load(SHARED_GEN)
    own_T, _ = _load(GEN_LOC)
    merged = dict(shared_T)
    merged.update(own_T)          # a local key of the same name wins, as in the build
    return merged, langs


# ---------------------------------------------------------------------------
# Type inference for interpolations
#
# The Swift type of an interpolated expression is not fully knowable without
# compiling, so these rules encode what was verified by reading the source
# (declarations checked 2026-08; see the migration notes). When a type cannot
# be determined we emit %@ — SwiftUI's generic String-convertible fallback.
# A wrong guess degrades to an English fallback at runtime; it cannot crash.
# ---------------------------------------------------------------------------

# Bare identifiers verified to be Int at every call site where they appear
# inside a localizing literal.
INT_BARE = {
    # AlphaShared DeckLinkAudioOffsetMenu: the offset in ms, an Int binding.
    "milliseconds",
    # AlphaShared ConformanceValidator.validatePerCue: all bare Ints.
    "minGap", "gap", "lineCount", "maxBytes",
    "segs", "offset", "unmatchedCount",
    "resolvedCount", "missingCount", "remainingCount", "totalMissingCount",
    "passedChecks", "totalChecks", "inliers", "anchored", "got", "expected",
    "fit", "over", "compressed", "count", "n", "i", "code", "c",
    "version", "supported", "open", "skipped", "changeCount", "changedCount",
    "approvedCount", "markersAtRisk", "cplCount", "plannedCPLCount",
    "rowCount", "selectedCount", "selected", "total", "trackCount",
    "maxCPL", "maxLines", "displayedIssueCount", "pct", "duration",
    "errors", "warnings", "shown", "lfocTargetOffset", "ms", "affected",
    "added", "pooled", "clamped", "compositionCount",
    # DCP authoring from video: frame counts and byte budgets are Int, so
    # Swift emits %lld for each. NOT "frames" — SubtitleLinter's is a String
    # ("3 frames"), and claiming otherwise moves a key that already ships.
    "done", "bytes", "limit", "bitDepth",
    # Output channel mapping: every one of these is a channel count.
    "channelCount", "playing", "needed", "availableSourceChannels",
    # Immersive audio: frame counts, both sides of the comparison.
    "reelDurationFrames",
    # The lock badge's tooltip: how many of a CPL's content keys are absent.
    # A bare Int, so Swift emits %lld; keyed as %@ it would never match and the
    # tooltip would be English in every language.
    "missing",
    # Fix Gaps & Timing: the sheet reads the resolved spec thresholds, so the
    # gap arrives as a bare Int rather than through `settings.gapFrames`.
    "gapFrames",
    # Credits detection: the sheet's @AppStorage minutes, and the reel number
    # in a skipped-reel note. Not bare "reel" — several shipped keys format a
    # reel given as a String.
    "tailMinutes", "headMinutes", "skippedReel",
    # Durations in frames (EditUnitDurationLabel) and the subtitle MXFs whose
    # cues an asset import read: both Ints.
    "editUnits", "cueTracks",
    # Settings ▸ Caches: the retention in days and the size limit in GB, Ints
    # from @AppStorage.
    "days", "gigabytes",
}

# Member-access suffixes verified to be Int.
INT_SUFFIXES = (
    ".components.h",
    ".count", ".offsetEditUnits", ".audioOffsetMs", ".seats", ".fileCount", ".gapFrames", ".maxLines", ".maxCPL",
    ".cueNumber", ".changed", ".errorCount", ".warningCount",
    ".unresolvedShort", ".durationEditUnits", ".deckLinkAudioOffsetMs",
    ".autoUnloadMinutes", ".keepWarmSeconds", ".systemRAMGB", ".minimumRAMGB",
    ".unresolvedGap",
    ".frameCount", ".largestFrameBytes", ".maximumFrameBytes",
    "frameRate.value", ".durationFrames",
)

# Expression-level exceptions to the rules below.
EXPR_OVERRIDES = {
    # FFmpegMuxer/FFmpegPipeSink exit status is Int32; SwiftUI has no Int32
    # interpolation overload, so the generic %@ is what the runtime emits.
    "status": "%@",
    # Int arithmetic wrapped in max()/min(): the generic arithmetic rule only
    # matches bare identifiers, and this reads as a string to it.
    "max(0, reelDuration(draftReelClamped) - 1)": "%lld",
}

# Calls verified to return TEXT, whatever their arguments look like.
#
# The Reformat tab formats every count before interpolating it —
# `SubtitleReformatView.count(_:)` is `value.formatted()`, a String grouped for
# the locale — precisely so that its keys are %@. Written `Self.count(x)` it
# matches the `.count` rule below, and `count(plan.entries.count)` matches it
# through its argument: both would be keyed %lld here while the runtime looks
# up %@, and the checker would then ask for a key that can never be used.
STRING_CALLS = ("Self.count(", "count(")

# Whole-literal exceptions, keyed by the catalog authored (raw) form.
# `\(expected)` is an Int everywhere except these two literals, where it is
# a String — the literal-level key wins over expression inference.
KEY_OVERRIDES = {
    '“\\(matched)” drifts from the Season Bible — “\\(entry.source)” is rendered “\\(expected)” in this series.':
        '“%@” drifts from the Season Bible — “%@” is rendered “%@” in this series.',
    "The downloaded file's SHA-256 (\\(actual)) does not match the expected value (\\(expected)).":
        "The downloaded file's SHA-256 (%@) does not match the expected value (%@).",
    # A literal percent sign beside an interpolation. Swift builds a FORMAT
    # string from an interpolated literal, so it writes the `%` as `%%`: the
    # runtime key of "\(to)%" is "%@%%", not "%@%" (measured 2026-11-15 with
    # String(localized:) and with LocalizedStringKey; a literal with no
    # interpolation keeps its single `%`). This checker does not know that
    # rule, so the Reformat tab's five such literals are stated here. Their
    # translations need `%%` too, or the percent sign is eaten by the format.
    '1 cue at \\(percent)%, \\(elsewhere) elsewhere':
        '1 cue at %@%%, %@ elsewhere',
    '\\(Self.count(survey.cuesOnBand)) cues at \\(percent)%, \\(elsewhere) elsewhere':
        '%@ cues at %@%%, %@ elsewhere',
    '\\(row): 1 cue moves to \\(to)%':
        '%@: 1 cue moves to %@%%',
    '\\(row): \\(count(impact.cuesMovedVertically)) cues move to \\(to)%':
        '%@: %@ cues move to %@%%',
    # The placement label, "Left 10%": an alignment and its signed offset.
    '\\(name) \\(amount)%':
        '%@ %@%%',
}


def infer_specifier(expr):
    """Map one interpolation expression to its printf specifier."""
    e = expr.strip()
    if e in EXPR_OVERRIDES:
        return EXPR_OVERRIDES[e]
    if '"' in e:
        return "%@"   # string literal inside (ternary / ?? / String(format:))
    if ", format:" in e:
        return "%@"   # Date or measurement with an explicit format
    if re.match(r"^String\s*\(", e):
        return "%@"
    if e.startswith(STRING_CALLS):
        return "%@"   # before the `.count` rule, which these would match
    if re.match(r"^(Int|UInt)\d*\s*\(", e):
        return "%lld"
    if re.match(r"^(Double|Float|CGFloat|TimeInterval)\s*\(", e):
        return "%lf"
    if e in INT_BARE:
        return "%lld"
    if re.search(r"\.count\b", e):
        return "%lld"
    if any(e.endswith(s) for s in INT_SUFFIXES):
        return "%lld"
    if re.fullmatch(r"-?\d+", e):
        return "%lld"
    if re.fullmatch(r"-?\d+\.\d+", e):
        return "%lf"
    # Pure arithmetic on identifiers / integer literals: i + 1, x / 1024.
    if re.fullmatch(r"[A-Za-z_][\w.]*(\s*[+\-*/%]\s*([A-Za-z_][\w.]*|\d+))+", e):
        return "%lld"
    return "%@"  # String-convertible — SwiftUI's generic fallback


# ---------------------------------------------------------------------------
# Ambiguous interpolations
#
# `infer_specifier` falls back to %@ for anything it cannot classify, and that
# fallback is silently wrong for an Int: Swift emits %lld, the catalog gets
# %@, the key never matches and the string ships English in every language.
# That is the 340-key incident in miniature, and it had already happened four
# times in MarkerEditor before this guard existed — `marker.offsetEditUnits`
# read as a string.
#
# It cannot be solved by guessing harder: the checker has no type information.
# What it CAN do is refuse to guess quietly when the name reads like a number.
# The remedy for a flagged expression is one of:
#
#   * it really is an Int   -> add it to INT_BARE / INT_SUFFIXES, so the key
#                              is authored as %lld and matches the runtime;
#   * it really is a String -> add it to STRING_DESPITE_NUMERIC_NAME below.
#
# Either way somebody has looked, which is the entire point.

_NUMERIC_NAME = re.compile(
    r"(?i)(num|count|total|index|idx|remaining|missing|resolved|passed"
    r"|failed|errors|warnings|seats|frames|lines|bytes|length|offset|amount"
    r"|number|quantity|millis|\bms)")

# Names that sound numeric and are not. Each is a String at its call site.
STRING_DESPITE_NUMERIC_NAME = {
    "reelNumber",    # DCPExportPlanner: "\(index + 1)" — already a String
    "frames",        # SubtitleLinter: pre-formatted "N frames"
    "offsets",       # Transcription: a joined, human-readable list
    "amountStr",
    "amount",        # SubtitleReformatView.describe: sign + percent(offset), e.g. "+5" or "7.5"
    "newFirstStr",
    "msg",           # AIModelDownloader.Error.backendUnavailable(String)
    "videoFrameSizeDisplay",   # ExportFormatPicker: "1920 × 1080", already formatted
}


AMBIGUOUS_SEEN = {}


def note_if_ambiguous(expr, where=""):
    """Record a numeric-sounding interpolation that was guessed as a string."""
    if ambiguous_numeric(expr):
        AMBIGUOUS_SEEN.setdefault(expr.strip(), set()).add(where)


def ambiguous_numeric(expr):
    """True when %@ was a guess and the name suggests it should not have been."""
    e = expr.strip()
    if e in EXPR_OVERRIDES or e in STRING_DESPITE_NUMERIC_NAME:
        return False
    if '"' in e or ", format:" in e or e.startswith("String("):
        return False
    # Only bare identifiers and dotted paths; anything richer was classified
    # by a positive rule or is a call whose type we genuinely cannot read.
    if not re.fullmatch(r"[A-Za-z_][\w]*(\.[A-Za-z_][\w]*)*", e):
        return False
    if e.lower().endswith("name") or e.lower().endswith("names"):
        return False
    return infer_specifier(e) == "%@" and bool(_NUMERIC_NAME.search(e))


def _read_interpolation(text, i):
    """Read a Swift interpolation starting just after `\\(` at index i.

    Returns (expression_source, index_after_closing_paren), or (None, i)
    when the parens never balance (a truncated literal). Nested parens and
    nested string literals inside the expression are handled.
    """
    depth, j = 1, i
    while j < len(text):
        c = text[j]
        if c == '"':
            # Nested string literal inside the interpolation.
            j += 1
            while j < len(text) and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            j += 1
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return text[i:j], j + 1
        j += 1
    return None, i


_UNESCAPES = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "'": "'", "\\": "\\", "0": "\0"}


def convert_interpolations(raw, unescape=False):
    """Convert every `\\(expr)` in `raw` to its printf placeholder.

    With unescape=True (source literals) Swift escapes are decoded as well;
    with unescape=False (catalog entries, already decoded) only the
    interpolation markers are rewritten. Returns None when an interpolation
    is unbalanced (a key truncated mid-expression by an older extractor).
    """
    out = []
    i = 0
    while i < len(raw):
        c = raw[i]
        if c == "\\" and i + 1 < len(raw):
            n = raw[i + 1]
            if n == "(":
                expr, j = _read_interpolation(raw, i + 2)
                if expr is None:
                    return None
                note_if_ambiguous(expr)
                out.append(infer_specifier(expr))
                i = j
                continue
            if unescape:
                if n == "u" and i + 2 < len(raw) and raw[i + 2] == "{":
                    end = raw.find("}", i + 3)
                    if end != -1:
                        try:
                            out.append(chr(int(raw[i + 3:end], 16)))
                            i = end + 1
                            continue
                        except ValueError:
                            pass
                out.append(_UNESCAPES.get(n, "\\" + n))
                i += 2
                continue
        out.append(c)
        i += 1
    return "".join(out)


def decode_escapes(raw):
    """Decode Swift escapes in a source literal but keep `\\(expr)` verbatim.

    Produces the catalog authored form of a literal, which is what
    KEY_OVERRIDES is keyed by.
    """
    out = []
    i = 0
    while i < len(raw):
        if raw.startswith("\\(", i):
            _, j = _read_interpolation(raw, i + 2)
            out.append(raw[i:j])
            i = j
            continue
        if raw[i] == "\\" and i + 1 < len(raw):
            n = raw[i + 1]
            if n == "u" and i + 2 < len(raw) and raw[i + 2] == "{":
                end = raw.find("}", i + 3)
                if end != -1:
                    try:
                        out.append(chr(int(raw[i + 3:end], 16)))
                        i = end + 1
                        continue
                    except ValueError:
                        pass
            out.append(_UNESCAPES.get(n, "\\" + n))
            i += 2
            continue
        out.append(raw[i])
        i += 1
    return "".join(out)


def catalog_key_to_runtime(raw):
    """Map a catalog key in authored (raw `\\(...)`) form to the runtime key."""
    if raw in KEY_OVERRIDES:
        return KEY_OVERRIDES[raw]
    return convert_interpolations(raw, unescape=False)


def catalog_value_to_runtime(key_exprs, val):
    """Map a translation value to runtime form with POSITIONAL specifiers.

    Positions are matched against the key's expression list by expression
    text (translations were authored by copying the \\(expr) fragments, so a
    reordered translation still points at the right argument). Falls back to
    source order when a value's expression text is not found in the key.
    Returns None when an interpolation is unbalanced.
    """
    specs = [infer_specifier(e) for e in key_exprs]
    out = []
    i = 0
    fallback = 0
    while i < len(val):
        if val.startswith("\\(", i):
            expr, j = _read_interpolation(val, i + 2)
            if expr is None:
                return None
            expr = expr.strip()
            if expr in key_exprs:
                pos = key_exprs.index(expr)
            else:
                pos = fallback
            fallback += 1
            spec = specs[pos] if pos < len(specs) else infer_specifier(expr)
            out.append("%%%d$%s" % (pos + 1, spec.lstrip("%")))
            i = j
        else:
            out.append(val[i])
            i += 1
    return "".join(out)


def split_expressions(raw):
    """Return the list of interpolation expressions in a raw string."""
    exprs = []
    i = 0
    while i < len(raw):
        if raw.startswith("\\(", i):
            expr, j = _read_interpolation(raw, i + 2)
            if expr is None:
                return None
            exprs.append(expr.strip())
            i = j
        else:
            i += 1
    return exprs


# ---------------------------------------------------------------------------
# Source extraction
# ---------------------------------------------------------------------------

# SwiftUI views whose first positional string-literal argument is a
# LocalizedStringKey, plus explicit LocalizedStringKey("...") used for
# ternary branches.
TRIGGER_CALLS = {
    "Text", "Button", "Toggle", "Section", "Menu", "CommandMenu",
    "GroupBox", "DisclosureGroup", "Picker", "Stepper", "ColorPicker",
    "NavigationLink", "TextField", "Window", "Label", "LocalizedStringKey",
    # LabeledContent's title is a LocalizedStringKey like any other, so SwiftUI
    # looks it up in the bundle at runtime. It was missing from this list, which
    # meant nineteen labels across both apps were silently English-only in every
    # language — the drift check reported zero because it never saw them.
    "LabeledContent",
    # Bilingual("…") — a sentence kept in the interface language and in English
    # (AlphaSubCore). It looks its literal up under the same printf key
    # String(localized:) would, so the literal is a catalog key like any other.
    "Bilingual",
}

# Labels inside a trigger call whose string argument is NOT localized.
NONLOCALIZING_LABELS = {
    "verbatim", "systemImage", "systemName", "image", "id", "tableName",
    "bundle", "comment", "namespace",
}


def _callee_name(text, paren_idx):
    """Identifier (last dotted component) immediately before a '('."""
    j = paren_idx - 1
    while j >= 0 and text[j] in " \t\r\n":
        j -= 1
    end = j + 1
    while j >= 0 and (text[j].isalnum() or text[j] in "_."):
        j -= 1
    name = text[j + 1:end]
    return name.rsplit(".", 1)[-1]


def _segment_has_nonlocalizing_label(text, start, end):
    """Scan text[start:end] at paren-depth 0 for a `label:` whose label is
    non-localizing. Nested parens/braces/brackets and string literals are
    skipped, so only the argument list of the enclosing call is seen."""
    depth = 0
    j = start
    while j < end:
        c = text[j]
        if c == '"':
            j += 1
            while j < end and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            j += 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == ":" and depth == 0:
            k = j - 1
            while k >= start and text[k] in " \t\r\n":
                k -= 1
            wend = k + 1
            while k >= start and (text[k].isalnum() or text[k] == "_"):
                k -= 1
            if text[k + 1:wend] in NONLOCALIZING_LABELS:
                return True
        j += 1
    return False


def _is_localizing_context(text, i, stack):
    """Decide whether the string literal starting at text[i] is looked up.

    True when the literal is a direct argument of a trigger call (ternary
    branches included), or follows String(localized: / PriceBlock(label: /
    tip:. Literals after a non-localizing label (verbatim:, systemImage:,
    systemName:, …) are rejected — including ternary branches of such an
    argument, caught by scanning the call's argument list up to the literal.
    """
    j = i - 1
    while j >= 0 and text[j] in " \t\r\n":
        j -= 1
    if j >= 0 and text[j] == ":":
        k = j - 1
        while k >= 0 and text[k] in " \t\r\n":
            k -= 1
        end = k + 1
        while k >= 0 and (text[k].isalnum() or text[k] == "_"):
            k -= 1
        word = text[k + 1:end]
        if word in NONLOCALIZING_LABELS:
            return False
        before = text[:k + 1]
        if word == "localized":
            return re.search(r"\bString\s*\(\s*$", before) is not None
        if word == "label":
            return re.search(r"\bPriceBlock\s*\(\s*$", before) is not None
        if word == "tip":
            return True
        # Any other label (selection:, action:, …): not the localizing
        # first argument — but a ternary `cond ? a : "b"` also ends with a
        # colon, so fall through to the enclosing-call check.
    if not (stack and stack[-1][0] == "paren" and stack[-1][1] in TRIGGER_CALLS):
        return False
    # Inside a trigger call — but a literal sitting in a non-localizing
    # labeled argument (e.g. the ternary branches of systemImage:) must not
    # be collected.
    return not _segment_has_nonlocalizing_label(text, stack[-1][2] + 1, i)


def _scan_string(text, i):
    """Scan the string literal starting at text[i] == '"'.

    Returns (raw, end, multiline): the literal's source text with escapes
    intact, the index just past the closing delimiter, and whether it was a
    multiline ("\"\"") literal. Interpolations are consumed with their nested
    parens/strings, so delimiters inside them never confuse the scan.
    """
    if text.startswith('"""', i):
        j = i + 3
        start = j
        while j < len(text):
            if text.startswith('"""', j):
                return text[start:j], j + 3, True
            if text[j] == "\\" and j + 1 < len(text) and text[j + 1] == "(":
                _, j = _read_interpolation(text, j + 2)
                continue
            j += 1
        return text[start:], len(text), True
    j = i + 1
    start = j
    while j < len(text):
        c = text[j]
        if c == "\\" and j + 1 < len(text):
            if text[j + 1] == "(":
                _, j = _read_interpolation(text, j + 2)
            else:
                j += 2
            continue
        if c == '"':
            return text[start:j], j + 1, False
        if c == "\n":
            # Unterminated single-line literal — bail out conservatively.
            return text[start:j], j, False
        j += 1
    return text[start:], len(text), False


def _multiline_key(raw):
    """Runtime key for a multiline ("\"\"") literal.

    Applies Swift's indentation stripping (closing-delimiter indent removed
    from every line), drops the leading/trailing newlines, and joins
    backslash line continuations, before converting interpolations.
    """
    indent = raw[raw.rfind("\n") + 1:] if "\n" in raw else ""
    body = raw.split("\n")[1:-1]  # drop the opening and closing lines
    stripped = []
    for line in body:
        if line.startswith(indent):
            stripped.append(line[len(indent):])
        elif not line.strip():
            stripped.append("")
        else:
            stripped.append(line)
    joined = "\n".join(stripped).replace("\\\n", "")  # line continuations
    # Remaining backslashes are literal in a multiline literal; protect them
    # from convert_interpolations' escape decoding.
    sentinel = "\x00"
    joined = joined.replace("\\(", sentinel).replace("\\", "\x01")
    joined = joined.replace(sentinel, "\\(")
    key = convert_interpolations(joined, unescape=True)
    return key.replace("\x01", "\\") if key is not None else None


def extract_keys_from_source(text):
    """Yield the runtime lookup keys of every localizing literal in a file."""
    i, n = 0, len(text)
    stack = []  # ("paren", callee, open_idx) | ("brace"|"bracket", None, None)
    while i < n:
        two = text[i:i + 2]
        if two == "//":
            j = text.find("\n", i)
            i = n if j < 0 else j + 1
            continue
        if two == "/*":
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth += 1
                    j += 2
                elif text.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            i = j
            continue
        c = text[i]
        if c == '"':
            collect = _is_localizing_context(text, i, stack)
            raw, i, multiline = _scan_string(text, i)
            if collect:
                if multiline:
                    key = _multiline_key(raw)
                else:
                    # Overrides are keyed by the catalog authored form:
                    # escapes decoded, interpolations still raw.
                    decoded = decode_escapes(raw)
                    if decoded in KEY_OVERRIDES:
                        key = KEY_OVERRIDES[decoded]
                    else:
                        key = convert_interpolations(raw, unescape=True)
                if key is not None:
                    yield key
            continue
        if c == "(":
            stack.append(("paren", _callee_name(text, i), i))
        elif c == "{":
            stack.append(("brace", None, None))
        elif c == "[":
            stack.append(("bracket", None, None))
        elif c in ")]}":
            want = {")": "paren", "]": "bracket", "}": "brace"}[c]
            while stack:
                top = stack.pop()
                if top[0] == want:
                    break
        i += 1


def collect_source_strings():
    """Walk all SOURCES trees and collect the runtime LocalizedStringKeys."""
    found = set()
    files_scanned = 0
    for source_root in SOURCES:
        for swift_file in sorted(source_root.rglob("*.swift")):
            files_scanned += 1
            text = swift_file.read_text(encoding="utf-8")
            for key in extract_keys_from_source(text):
                found.add(key)
    return found, files_scanned


# ---------------------------------------------------------------------------
# Placeholder consistency
# ---------------------------------------------------------------------------

_PLACEHOLDER_RE = re.compile(r"%(?:(\d+)\$)?(@|lld|lf|ld|d|f)")


def _placeholder_specs(s):
    """Base specifiers of every printf placeholder in s, in order."""
    specs = []
    i = 0
    for m in _PLACEHOLDER_RE.finditer(s):
        # Skip %% escapes (a literal percent).
        if m.start() > 0 and s[m.start() - 1] == "%":
            continue
        specs.append(m.group(2))
    return specs


# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--strict", action="store_true",
                    help="fail if any language column has empty values")
    ap.add_argument("--quiet", action="store_true",
                    help="only print summary, not per-key details")
    args = ap.parse_args()

    T, langs = load_catalog_keys()
    catalog_keys = set(T.keys())
    source_strings, files_scanned = collect_source_strings()

    # Self-check: a raw Swift interpolation in the catalog can never match
    # the placeholder key SwiftUI looks up. Fail loudly — this is the bug
    # class that once left 340 keys silently English-only.
    raw_keys = sorted(k for k in catalog_keys if "\\(" in k)
    raw_values = sorted(k for k, v in T.items()
                        for val in v.values() if "\\(" in val)

    # Self-check: a translation whose placeholders disagree with its key
    # would format wrongly (or crash) at runtime.
    mismatched = []
    for key, translations in T.items():
        key_specs = _placeholder_specs(key)
        for lang, val in translations.items():
            if not val:
                continue
            val_specs = _placeholder_specs(val)
            if len(val_specs) > len(key_specs) or sorted(val_specs) != sorted(key_specs):
                mismatched.append((key, lang))

    missing_from_catalog = source_strings - catalog_keys
    unused_in_source = catalog_keys - source_strings

    # Keys with incomplete translations. An empty source string (used by
    # shortcut-only invisible buttons) needs no translation — skip it.
    incomplete = {}
    if args.strict:
        for key, translations in T.items():
            if key == "":
                continue
            for lang in langs:
                if translations.get(lang, "") == "":
                    incomplete.setdefault(lang, []).append(key)

    drift = (bool(AMBIGUOUS_SEEN) or bool(missing_from_catalog) or bool(unused_in_source)
             or bool(raw_keys) or bool(raw_values) or bool(mismatched))
    incomplete_failure = args.strict and bool(incomplete)

    if not args.quiet:
        if raw_keys:
            print(f"RAW INTERPOLATION IN CATALOG KEYS ({len(raw_keys)}) — must be placeholder form:")
            for key in raw_keys:
                print(f"  ! {key!r}")
            print()
        if raw_values:
            print(f"RAW INTERPOLATION IN TRANSLATIONS ({len(raw_values)}) — must be placeholder form:")
            for key in raw_values:
                print(f"  ! {key!r}")
            print()
        if mismatched:
            print(f"PLACEHOLDER MISMATCH ({len(mismatched)}) — translation specifiers differ from key:")
            for key, lang in mismatched:
                print(f"  ! [{lang}] {key!r}")
            print()
        if missing_from_catalog:
            print(f"MISSING FROM CATALOG ({len(missing_from_catalog)}):")
            for key in sorted(missing_from_catalog):
                print(f"  + {key!r}")
            print()
        if unused_in_source:
            print(f"UNUSED IN SOURCE ({len(unused_in_source)}):")
            for key in sorted(unused_in_source):
                print(f"  - {key!r}")
            print()
        if incomplete:
            for lang in sorted(incomplete):
                keys = incomplete[lang]
                print(f"INCOMPLETE {lang} ({len(keys)} empty):")
                for key in sorted(keys):
                    print(f"  ? {key!r}")
                print()

    if AMBIGUOUS_SEEN:
        print(f"AMBIGUOUS INTERPOLATIONS ({len(AMBIGUOUS_SEEN)}):")
        print("  These read like numbers but were keyed as %@. If Swift emits")
        print("  %lld for one, its key never matches and the string ships")
        print("  English in every language. Classify each in INT_BARE /")
        print("  INT_SUFFIXES, or in STRING_DESPITE_NUMERIC_NAME.")
        for expr in sorted(AMBIGUOUS_SEEN):
            print(f"  ? \\({expr})")
        print()

    # Summary
    print(f"Catalog: {len(catalog_keys)} keys, {len(langs)} languages")
    print(f"Source:  {len(source_strings)} string literals found in {files_scanned} files")
    print(f"Drift:   {len(missing_from_catalog)} missing, {len(unused_in_source)} unused, "
          f"{len(raw_keys)} raw keys, {len(raw_values)} raw values, {len(mismatched)} mismatched")
    if args.strict:
        total_empty = sum(len(v) for v in incomplete.values())
        print(f"Strict:  {total_empty} empty translation slots across {len(incomplete)} languages")

    if drift or incomplete_failure:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
