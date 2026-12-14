import SwiftUI
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - Mini timeline (player windows)
//
// A pocket version of ReelTimelineView for the fullscreen and floating player
// windows: the same reel identity colours (DCPPalette.reel) the main timeline
// gives each reel, the same green picture / blue sound lines, and a TALLER
// subtitle band that draws the cue bars themselves — the user wants to see
// the cues under the playhead, not a token saying "subtitles exist".
//
// Pure presentation. Everything arrives as an input and seeking goes through
// a closure; the view never touches the store or the model, so the same
// instance works in any host (fullscreen, second display, floating window).

struct MiniTimeline: View {

    /// The CPL being played — supplies reel count, durations and edit rate.
    var composition: DCPComposition?
    /// Cue spans in composition seconds — the same values the main timeline's
    /// subtitle lane draws (SubtitleTimebase.spans), handed in by the host.
    var cueSpans: [(start: Double, end: Double)] = []
    var currentTime: Double
    var duration: Double
    var frameRate: FrameRate = .fps24
    var onSeek: (Double) -> Void = { _ in }

    // MARK: Derived data

    /// Reel segments in composition seconds, with essence presence for the
    /// picture/sound lines.
    private var reels: [(index: Int, start: Double, end: Double,
                         hasPicture: Bool, hasSound: Bool)] {
        guard let composition else { return [] }
        let rate = max(composition.editRate, 1)
        let offsets = composition.reelOffsets
        return composition.reels.enumerated().map { i, reel in
            let start = Double(offsets[i]) / rate
            return (i, start, start + Double(reel.durationEditUnits) / rate,
                    reel.picture != nil, reel.sound != nil)
        }
    }

    /// The strip maps composition time, so the composition's own total wins;
    /// the transport's duration is the fallback when no CPL is attached.
    private var total: Double {
        if let last = reels.last, last.end > 0 { return last.end }
        return max(duration, 0.001)
    }

    // MARK: Layout

    private let stripHeight: CGFloat = 10
    private let lineHeight: CGFloat = 3
    private let bandHeight: CGFloat = 16

    var body: some View {
        VStack(spacing: 4) {
            // No timecodes here. Composition time and reel time both live
            // under the progress bar now, stacked at the same size — three
            // readouts of two facts is something to reconcile, not read.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    lanes
                    playhead(in: geo.size)
                }
                .contentShape(Rectangle())   // clicks anywhere in the lanes seek
                .gesture(
                    DragGesture(minimumDistance: 0)   // 0 ⇒ plain clicks seek too
                        .onChanged { value in
                            onSeek(PlayerMath.time(atX: value.location.x,
                                                   width: geo.size.width,
                                                   duration: total))
                        }
                )
            }
            .frame(height: stripHeight + 2 + lineHeight + 2 + lineHeight + 2 + bandHeight)
        }
    }

    // MARK: Lanes

    private var lanes: some View {
        VStack(spacing: 2) {
            reelStrip
            essenceLine(present: \.hasPicture, colour: DCPPalette.picture)
            essenceLine(present: \.hasSound, colour: DCPPalette.sound)
            subtitleBand
        }
    }

    /// One segment per reel, in the reel's identity colour — the SAME hue the
    /// main timeline gives that reel, so "the magenta block" means the same
    /// reel on both strips.
    private var reelStrip: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                if reels.isEmpty {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.white.opacity(0.12))
                } else {
                    ForEach(reels, id: \.index) { reel in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(DCPPalette.reel(reel.index))
                            .frame(width: max(2, width(for: reel.start, to: reel.end, in: geo.size.width) - 1))
                    }
                }
            }
        }
        .frame(height: stripHeight)
    }

    /// A thin presence line per essence kind, per reel — green for picture,
    /// blue for sound, faded where the reel has no such essence (absence must
    /// read as absence, not as another colour).
    private func essenceLine(present: KeyPath<(index: Int, start: Double, end: Double,
                                               hasPicture: Bool, hasSound: Bool), Bool>,
                             colour: Color) -> some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                if reels.isEmpty {
                    Rectangle().fill(DCPPalette.slot(colour, present: false))
                } else {
                    ForEach(reels, id: \.index) { reel in
                        Rectangle()
                            .fill(DCPPalette.slot(colour, present: reel[keyPath: present]))
                            .frame(width: max(2, width(for: reel.start, to: reel.end, in: geo.size.width) - 1))
                    }
                }
            }
        }
        .frame(height: lineHeight)
    }

    /// The subtitle lane, drawn like the main timeline's (ReelTimelineView
    /// drawSubtitleLane): one small dark bar per cue at its real position,
    /// with a hairline in the lane's essence colour so it stays legible.
    /// Taller than the other lanes because reading cue DENSITY is the point.
    private var subtitleBand: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(DCPPalette.wash(DCPPalette.subtitle))
                ForEach(cueSpans.indices, id: \.self) { i in
                    let cue = cueSpans[i]
                    if cue.end > cue.start {
                        let x0 = x(for: cue.start, in: geo.size.width)
                        let x1 = x(for: cue.end, in: geo.size.width)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.black.opacity(0.75))
                            .overlay(
                                RoundedRectangle(cornerRadius: 1)
                                    .stroke(DCPPalette.subtitle, lineWidth: 0.5)
                            )
                            // A cue shorter than a pixel still gets a visible
                            // sliver — the band previews presence and position,
                            // it is not a measuring tool.
                            .frame(width: max(1.5, x1 - x0), height: 9)
                            .offset(x: x0)
                    }
                }
            }
        }
        .frame(height: bandHeight)
    }

    private func playhead(in size: CGSize) -> some View {
        let x = x(for: currentTime, in: size.width)
        return Rectangle()
            .fill(Color.white.opacity(0.9))
            .frame(width: 1.5, height: size.height)
            .offset(x: x - 0.75)
    }

    // MARK: Time ↔ x mapping

    private func x(for time: Double, in width: Double) -> CGFloat {
        width * CGFloat(PlayerMath.fraction(time: time, duration: total))
    }

    private func width(for start: Double, to end: Double, in width: Double) -> CGFloat {
        x(for: end, in: width) - x(for: start, in: width)
    }
}
