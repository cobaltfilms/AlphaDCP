# Edit rates in a DCP — what the standards require, and what AlphaDCP does

Written 2026-09-09 after a mismatched package exported without a warning.
Every quotation below is from the standard itself, not from recollection.

## The normative rules

**SMPTE ST 429-2 §8.7 — Track File Edit Rates**

> All essence tracks in a Composition shall have an identical Edit Rate.

A `shall`, with no exception and no tolerance. Picture, sound and timed text
in one Composition share one Edit Rate or the Composition is malformed.

**SMPTE ST 429-2 §8.2 — Edit Rate**

> The composition shall have an Edit Rate of 24/1, 25/1, 30/1, 48/1, 50/1 or
> 60/1.

An enumerated list. The fractional broadcast rates — 24000/1001 ("23.976"),
30000/1001 — are not on it.

**SMPTE ST 429-2 §8.3 — Picture Essence Encoding**

> Monoscopic picture essence tracks shall have matching frame rate and edit
> rate. Stereoscopic picture essence tracks shall be limited to the 2K formats,
> and shall have a frame rate of 48/1 and an edit rate equal to half the frame
> rate (r*e* = r*f*/2).

**SMPTE ST 429-2 §8.8 — Homogenous Essence**

> Essence tracks in a Composition shall have homogenous encoding parameter
> values throughout the Composition. Picture essence shall have constant frame
> rate and pixel array size. Sound essence shall have constant sample rate,
> language, channel count, and channel assignment parameters.

**SMPTE ST 429-7 §8.1.3 — EditRate**

> If the Asset refers to an external resource, EditRate may differ from the
> actual Edit Rate or Sample Rate of the underlying essence.

The one place a difference is contemplated, and it is about a CPL element
versus essence the CPL does not carry — a Version File's external reference.
It does not loosen §8.7, which is about the tracks of the Composition.

## The questions this was written to answer

**Can one package mix 24 and 25?** Not inside one Composition: §8.7 forbids
it outright. Two CPLs in one package may differ, because each CPL is its own
Composition — but AlphaDCP writes one package frame rate, taken from the first
composition, and already warns when a later one disagrees. Treat a 24-beside-25
Composition as a mistake, never as a rare intent.

**What about the 24/48 mixes that exist in a handful of films?** Also not
inside one Composition — §8.8 requires picture essence to have *constant* frame
rate throughout, and §8.7 requires one Edit Rate. Such a film is delivered as
separate Compositions, or at a single rate. ClairMeta enforces the same thing
from the other side: `check_cpl_reel_coherence` (which cites ST 429-2:2013 8.7)
lists `EditRate`, `FrameRate` and `HighFrameRate` among the values that must be
coherent across every reel, and reports `"<key> is not coherent for all reels"`
when they are not.

**Is it edit rate or frame rate that must agree?** Edit rate. §8.3 gives a
stereoscopic track a frame rate of 48/1 and an edit rate of 24/1, so a check
written against frame rate flags every conformant 3D package. This is the
easiest way to "improve" the rule into a false-positive generator.

**Is a sound track file's rate its sampling rate?** No — a 429-3 sound track
file is wrapped at the *picture* edit rate: 25/1 in a 25 fps package, not
48000/1. An asset still carrying 48000/1 is a loose WAV that has not been
wrapped, which AlphaDCP routes through the PCM writer rather than placing on a
reel. Comparing 48000 against 25 and calling it a mismatch would block every
routed export.

## What AlphaDCP does

`DCPExportPlanner`, `Sources/AlphaDCP/Kit/DCPExportPlanner.swift`:

| Rule | Function | Consequence |
|---|---|---|
| §8.7 — essence disagrees with its Composition | `frameRateMismatches(in:)` | **Refuses** the export |
| §8.2 — Composition rate is not on the list | `unsupportedEditRate(in:)` | **Warns** only |

§8.7 refuses because nothing downstream reconciles it: every reel `Duration` in
that CPL counts units the essence does not have, so a server plays the reel
short or long, or rejects it. No option on the export panel changes that, which
is what separates it from the confirmable blockers — a subtitle overrunning its
reel by two frames is the operator's call, and this is not.

§8.2 only warns, deliberately. AlphaSUB and AlphaDCP have supported 23.976 as a
first-class rate from the start; those packages are asked for, exist in the
wild, and play on many servers. The standard's list is still worth stating,
because a server that refuses one gives no reason.

Both export paths ask the same functions — `AlphaDCPModel.exportPackage` via the
planner, and the authoring panel, which builds its own requests. They have
diverged before, and the first version of this rule shipped asking the panel
about `request.sourceComposition`, which is the *imported* DCP and `nil` for a
package the project authored — so the rule never ran on the compositions
actually being written, and a mismatched package exported in silence. The set
to check is `exportedCompositions`.

## Verifying against a real package

ClairMeta reports both sides of this independently, and is the cross-check
worth running before trusting a change here:

- `check_cpl_reel_coherence` — the §8.7 rule, across reels.
- `check_assets_cpl_metadata` — the CPL's `EditRate` against the MXF's actual
  `EditRate`, reported as `"EditRate metadata mismatch, CPL claims X but MXF Y"`.

The second is a rule AlphaDCP does **not** yet check: it compares the CPL
against the essence on disk, where AlphaDCP compares the CPL against its own
model of the asset. A pool asset that recorded the wrong rate at import would
pass our check and fail ClairMeta's.
