import AppKit

// Ruler, lane headers and lane tracks of the console timeline (`.k-rul`,
// `.k-lh`, `.k-lt`, `.k-ghost` in the prototype's mock). Flipped coordinates,
// points: see TimelineStyle.swift.

// MARK: - Ruler

enum TimelineRuler {
    /// How far a label starts after its tick, and from the ruler's top.
    static let labelOffset = CGPoint(x: 4, y: 4)
    /// The height of a minor tick, standing on the ruler's bottom edge.
    static let minorTickHeight: CGFloat = 5
    /// The least room between two labels; a label that would come closer to
    /// the one before it is left out (its tick stays).
    static let labelGap: CGFloat = 6

    struct Tick: Equatable {
        let time: Double
        let x: CGFloat
        let isMajor: Bool
        let label: String?
    }

    struct Interval: Equatable {
        let major: Double
        let divisions: Int
        init(major: Double, divisions: Int) {
            self.major = major
            self.divisions = max(1, divisions)
        }
    }

    /// A readable interval for a zoom level: the smallest step of the ladder
    /// (1, 2, 5, 10 frames; 1, 2, 4, 10, 20, 30 s; 1, 2, 5, 10, 20, 30 min;
    /// hours) whose labelled ticks are at least `minimumSpacing` points apart.
    /// The spacing is wider than a label, so labels never meet.
    static func interval(secondsPerPoint: Double, minimumSpacing: CGFloat = 110,
                         framesPerSecond: Double = 24) -> Interval {
        guard secondsPerPoint > 0, secondsPerPoint.isFinite else { return Interval(major: 1, divisions: 4) }
        let fps = max(1, framesPerSecond.rounded())
        var ladder: [Interval] = [1, 2, 5, 10].compactMap { frames in
            Double(frames) < fps ? Interval(major: Double(frames) / fps, divisions: frames >= 10 ? 5 : 1) : nil
        }
        ladder += [
            Interval(major: 1, divisions: 4), Interval(major: 2, divisions: 4), Interval(major: 4, divisions: 4),
            Interval(major: 10, divisions: 5), Interval(major: 20, divisions: 4), Interval(major: 30, divisions: 3),
            Interval(major: 60, divisions: 4), Interval(major: 120, divisions: 4), Interval(major: 300, divisions: 5),
            Interval(major: 600, divisions: 5), Interval(major: 1200, divisions: 4),
            Interval(major: 1800, divisions: 3), Interval(major: 3600, divisions: 4),
        ]
        let needed = Double(minimumSpacing) * secondsPerPoint
        if let fit = ladder.first(where: { $0.major >= needed }) { return fit }
        var hours = 2.0
        while hours * 3600 < needed { hours *= 2 }
        return Interval(major: hours * 3600, divisions: 4)
    }

    /// The ticks of the window `visibleStart ..< visibleEnd` laid across
    /// `rect`, on whole multiples of the interval so they do not swim as the
    /// window scrolls. The major tick before the window is included: its
    /// label may still reach into view.
    static func ticks(visibleStart: Double, visibleEnd: Double, in rect: CGRect, interval: Interval,
                      label: (Double) -> String) -> [Tick] {
        let span = visibleEnd - visibleStart
        guard span > 0, span.isFinite, interval.major > 0, rect.width > 0 else { return [] }
        let minor = interval.major / Double(interval.divisions)
        let step = rect.width * CGFloat(minor / span) >= 2 ? 1 : interval.divisions
        guard rect.width * CGFloat(interval.major / span) >= 2 else { return [] }
        var index = Int((visibleStart / interval.major).rounded(.down)) * interval.divisions
        let last = Int((visibleEnd / minor).rounded(.up))
        var result: [Tick] = []
        while index <= last {
            let time = Double(index) * minor
            let isMajor = index % interval.divisions == 0
            let x = rect.minX + rect.width * CGFloat((time - visibleStart) / span)
            if time >= 0 {
                result.append(Tick(time: time, x: x, isMajor: isMajor, label: isMajor ? label(time) : nil))
            }
            index += step
        }
        return result
    }

    static func labelFrame(for tick: Tick, in rect: CGRect, style: TimelineStyle) -> CGRect? {
        guard tick.isMajor, let label = tick.label, !label.isEmpty else { return nil }
        let size = TimelineDrawing.size(of: label, font: style.rulerFont)
        return CGRect(x: tick.x.rounded() + labelOffset.x, y: rect.minY + labelOffset.y,
                      width: size.width, height: size.height)
    }

    /// The labels `draw` shows: left to right, each at least `labelGap`
    /// after the one before, none under `hiding` (the playhead's flag).
    static func visibleLabels(_ ticks: [Tick], in rect: CGRect, hiding: CGRect?,
                              style: TimelineStyle) -> [(String, CGRect)] {
        var result: [(String, CGRect)] = []
        var lastEnd = -CGFloat.infinity
        for tick in ticks {
            guard let frame = labelFrame(for: tick, in: rect, style: style), let label = tick.label else { continue }
            guard frame.minX >= lastEnd + labelGap else { continue }
            lastEnd = frame.maxX
            if let hiding, isHidden(label: frame, by: hiding) { continue }
            result.append((label, frame))
        }
        return result
    }

    /// Whether a label at `frame` is one the playhead's flag at `flag` hides:
    /// the same test `visibleLabels(_:in:hiding:style:)` leaves it out by.
    static func isHidden(label frame: CGRect, by flag: CGRect) -> Bool {
        frame.insetBy(dx: -3, dy: -2).intersects(flag)
    }

    /// Background, minor ticks on the bottom edge, major ticks full height
    /// with their labels, and the hairline along the bottom.
    static func draw(in context: CGContext, rect: CGRect, ticks: [Tick], hiding: CGRect? = nil,
                     style: TimelineStyle) {
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(style.rulerBackground.cgColor)
        context.fill(rect)
        context.setFillColor(style.rulerMinorTick.cgColor)
        for tick in ticks where !tick.isMajor {
            context.fill(CGRect(x: TimelineDrawing.snap(tick.x, in: context), y: rect.maxY - 1 - minorTickHeight,
                                width: 1, height: minorTickHeight))
        }
        context.setFillColor(style.rulerMajorTick.cgColor)
        for tick in ticks where tick.isMajor {
            context.fill(CGRect(x: TimelineDrawing.snap(tick.x, in: context), y: rect.minY,
                                width: 1, height: rect.height - 1))
        }
        for (label, frame) in visibleLabels(ticks, in: rect, hiding: hiding, style: style) {
            TimelineDrawing.draw(label, at: frame.origin, font: style.rulerFont, color: style.rulerText, in: context)
        }
        context.setFillColor(style.hairline.cgColor)
        context.fill(CGRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1))
        context.restoreGState()
    }
}

// MARK: - Lane header

/// The header cell at the leading edge of a lane: a 3 pt stripe in the
/// lane's colour and its name in tracked capitals.
enum TimelineLaneHeader {
    static let stripeWidth: CGFloat = 3
    static let padding: CGFloat = 9

    static func drawBackground(in context: CGContext, rect: CGRect, stripe: NSColor, style: TimelineStyle) {
        context.setFillColor(style.laneHeaderBackground.cgColor)
        context.fill(rect)
        context.setFillColor(stripe.cgColor)
        context.fill(CGRect(x: rect.minX, y: rect.minY, width: stripeWidth, height: rect.height))
        context.setFillColor(style.hairline.cgColor)
        context.fill(CGRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height))
        context.fill(CGRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1))
    }

    /// The lane's name in `rect` (one line, centred vertically): 9.5 pt, down
    /// to 9 pt for a long translation, then cut with an ellipsis.
    static func drawName(_ name: String, in rect: CGRect, color: NSColor, style: TimelineStyle,
                         context: CGContext) {
        guard rect.width > 4 else { return }
        let text = name.localizedUppercase
        var font = style.laneNameFont
        var kern = style.laneNameKern
        if TimelineDrawing.size(of: text, font: font, kern: kern).width > rect.width {
            font = Theme.NSFonts.label(9)
            kern = 9 * 0.05
        }
        TimelineDrawing.drawTruncated(text, in: rect, font: font, color: color, kern: kern, in: context)
    }

    /// A small disclosure triangle (right when closed, down when open) in
    /// `rect`, for a lane whose header opens it.
    static func drawDisclosure(in context: CGContext, rect: CGRect, isOpen: Bool, color: NSColor) {
        let path = CGMutablePath()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        if isOpen {
            path.move(to: CGPoint(x: c.x - 3.5, y: c.y - 2))
            path.addLine(to: CGPoint(x: c.x + 3.5, y: c.y - 2))
            path.addLine(to: CGPoint(x: c.x, y: c.y + 2.5))
        } else {
            path.move(to: CGPoint(x: c.x - 2, y: c.y - 3.5))
            path.addLine(to: CGPoint(x: c.x + 2.5, y: c.y))
            path.addLine(to: CGPoint(x: c.x - 2, y: c.y + 3.5))
        }
        path.closeSubpath()
        context.addPath(path)
        context.setFillColor(color.cgColor)
        context.fillPath()
    }
}

// MARK: - Lane track

enum TimelineLaneTrack {
    /// A lane's track and the hairline under it.
    static func draw(in context: CGContext, rect: CGRect, style: TimelineStyle) {
        context.setFillColor(style.laneTrack.cgColor)
        context.fill(rect)
        context.setFillColor(style.hairline.cgColor)
        context.fill(CGRect(x: rect.minX, y: rect.maxY - 1, width: rect.width, height: 1))
    }

    /// An empty slot: dim diagonal stripes, so a missing asset reads as a
    /// hole in the package rather than as another state.
    static func drawEmpty(in context: CGContext, rect: CGRect, emphasised: Bool = false, style: TimelineStyle) {
        guard rect.width > 0, rect.height > 0 else { return }
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(style.emptySlot.cgColor)
        context.fill(rect)
        context.setFillColor((emphasised ? style.emptySlotNote : style.emptySlotStripe).cgColor)
        // `repeating-linear-gradient(135deg, #1D1D1D 0 6px, #161616 6px 12px)`
        let band: CGFloat = 6 * 2.0.squareRoot()
        var x = rect.minX - rect.height - band * 2
        while x < rect.maxX + band {
            let stripe = CGMutablePath()
            stripe.move(to: CGPoint(x: x, y: rect.maxY))
            stripe.addLine(to: CGPoint(x: x + band, y: rect.maxY))
            stripe.addLine(to: CGPoint(x: x + band + rect.height, y: rect.minY))
            stripe.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            stripe.closeSubpath()
            context.addPath(stripe)
            context.fillPath()
            x += band * 2
        }
        context.restoreGState()
    }
}
