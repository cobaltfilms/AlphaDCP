import AppKit

// What sits ON a lane of the console timeline (`.k-reel`, `.k-clip`, `.k-cue`,
// `.k-flag`, `.k-ph` in the prototype's mock): reel bands, clips, cue blocks,
// marker flags and the playhead. Flipped coordinates, points: see
// TimelineStyle.swift.

// MARK: - Reel band

/// A reel on the reels lane: a band tinted with the reel's identity colour,
/// its index badge on a plate of that colour, and its duration.
enum TimelineReelBand {
    /// Under this width a band shows no badge.
    static let minimumBadgeWidth: CGFloat = 24

    /// The band between two x positions: 3 pt off the lane's top and bottom,
    /// `gap` off each end so neighbouring reels show a seam.
    static func frame(startX: CGFloat, endX: CGFloat, lane: CGRect, gap: CGFloat = 1) -> CGRect {
        let left = min(startX, endX) + gap
        let width = max(abs(endX - startX) - gap * 2, 1)
        return CGRect(x: left, y: lane.minY + 3, width: width, height: max(0, lane.height - 6))
    }

    /// - Parameters:
    ///   - isSelected: an accent outline inside the edge and accent corner
    ///     grips (stroke plus handles, never a fill change alone).
    ///   - emphasised: differentiate-without-colour: thicker selection and an
    ///     outlined badge.
    ///   - caption: what `text` measures, drawn dimmed before it ("DUR"). A
    ///     bare timecode beside a reel's badge reads as WHERE the reel is —
    ///     the transport shows "R2 00:00:00:00" in the same hue two rows up —
    ///     and it is how LONG the reel is (Paul, 2026-11-23: "what is this
    ///     02:36:23:11?"). Dropped before the value is, when the band is narrow.
    static func draw(in context: CGContext, frame: CGRect, badge: String, caption: String = "", text: String,
                     color: NSColor, isSelected: Bool, emphasised: Bool, style: TimelineStyle) {
        guard frame.width > 0, frame.height > 0 else { return }
        let radius = min(2, frame.width / 2)
        let shape = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(shape)
        context.clip()
        // `color-mix(in srgb, reel 22%, #171717)`
        context.setFillColor(style.laneTrack.cgColor)
        context.fill(frame)
        context.setFillColor(color.withAlphaComponent(isSelected ? 0.30 : 0.22).cgColor)
        context.fill(frame)

        var x = frame.minX + 7
        if frame.width >= minimumBadgeWidth {
            let size = TimelineDrawing.size(of: badge, font: style.reelBadgeFont)
            let plate = CGRect(x: x, y: (frame.midY - 6.5).rounded(), width: size.width + 8, height: 13)
            let platePath = CGPath(roundedRect: plate, cornerWidth: 2, cornerHeight: 2, transform: nil)
            context.addPath(platePath)
            context.setFillColor(color.cgColor)
            context.fillPath()
            if emphasised {
                context.addPath(CGPath(roundedRect: plate.insetBy(dx: -1, dy: -1), cornerWidth: 3,
                                       cornerHeight: 3, transform: nil))
                context.setStrokeColor(NSColor.white.cgColor)
                context.setLineWidth(1)
                context.strokePath()
            }
            TimelineDrawing.draw(badge, at: CGPoint(x: plate.minX + 4,
                                                    y: TimelineDrawing.textTop(centredOn: plate.midY,
                                                                               font: style.reelBadgeFont)),
                                 font: style.reelBadgeFont, color: style.reelInk, in: context)
            x = plate.maxX + 8
        }
        if !caption.isEmpty, !text.isEmpty {
            let captionWidth = TimelineDrawing.size(of: caption, font: style.reelBadgeFont).width
            let valueWidth = TimelineDrawing.size(of: text, font: style.reelFont).width
            if frame.maxX - 7 - x >= captionWidth + 6 + valueWidth {
                TimelineDrawing.draw(caption, at: CGPoint(x: x, y: TimelineDrawing.textTop(centredOn: frame.midY,
                                                                                     font: style.reelBadgeFont)),
                                     font: style.reelBadgeFont, color: color.withAlphaComponent(0.6), in: context)
                x += captionWidth + 6
            }
        }
        let room = frame.maxX - 7 - x
        if room > 24, !text.isEmpty {
            TimelineDrawing.drawTruncated(text, in: CGRect(x: x, y: frame.minY, width: room, height: frame.height),
                                          font: style.reelFont, color: color, in: context)
        }
        if isSelected {
            // Inset outline: twice the width, stroked on the clipped shape.
            context.addPath(shape)
            context.setStrokeColor(style.accent.nsColor.cgColor)
            context.setLineWidth(emphasised ? 5 : 3)
            context.strokePath()
        }
        context.restoreGState()
        if isSelected { drawGrips(in: context, frame: frame, style: style) }
    }

    /// Accent corner grips on a selected band.
    private static func drawGrips(in context: CGContext, frame: CGRect, style: TimelineStyle) {
        let length = min(6, frame.width / 2, frame.height / 2)
        guard length >= 2 else { return }
        context.setFillColor(style.accent.nsColor.cgColor)
        let t: CGFloat = 2
        for (cx, cy, dx, dy) in [(frame.minX, frame.minY, 1.0, 1.0), (frame.maxX, frame.minY, -1.0, 1.0),
                                 (frame.minX, frame.maxY, 1.0, -1.0), (frame.maxX, frame.maxY, -1.0, -1.0)] {
            let h = CGRect(x: dx > 0 ? cx : cx - length, y: dy > 0 ? cy : cy - t, width: length, height: t)
            let v = CGRect(x: dx > 0 ? cx : cx - t, y: dy > 0 ? cy : cy - length, width: t, height: length)
            context.fill([h, v])
        }
    }
}

// MARK: - Clip

/// A clip on the picture or sound lane: a rounded body, a 2 pt bar of the
/// lane's colour along its top, content under it, and a small label tag in
/// its top-left corner.
enum TimelineClip {
    static let cornerRadius: CGFloat = 3
    static let barHeight: CGFloat = 2
    static let verticalInset: CGFloat = 2

    static func frame(startX: CGFloat, endX: CGFloat, lane: CGRect, gap: CGFloat = 1) -> CGRect {
        let left = min(startX, endX) + gap
        let width = max(abs(endX - startX) - gap * 2, 1)
        return CGRect(x: left, y: lane.minY + verticalInset, width: width,
                      height: max(0, lane.height - verticalInset * 2 - 1))
    }

    /// The part of a clip under its top bar.
    static func contentRect(frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: frame.minY + barHeight, width: frame.width, height: max(0, frame.height - barHeight))
    }

    /// Fill, `content` (clipped to the body under the bar), the bar, and an
    /// optional 1 pt inner outline.
    static func draw(in context: CGContext, frame: CGRect, fill: NSColor, bar: NSColor?, outline: NSColor? = nil,
                     content: ((CGRect) -> Void)? = nil) {
        guard frame.width > 0, frame.height > 0 else { return }
        let radius = min(cornerRadius, frame.width / 2, frame.height / 2)
        let shape = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.setFillColor(fill.cgColor)
        context.fill(frame)
        let area = bar == nil ? frame : contentRect(frame: frame)
        if let content {
            context.saveGState()
            context.clip(to: area)
            content(area)
            context.restoreGState()
        }
        if let bar {
            context.setFillColor(bar.cgColor)
            context.fill(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: barHeight))
        }
        if let outline {
            context.addPath(shape)
            context.setStrokeColor(outline.cgColor)
            context.setLineWidth(2)
            context.strokePath()
        }
        context.restoreGState()
    }

    /// The label tag: monospaced text on the lane's colour in the clip's
    /// top-left corner, its bottom-right corner rounded. Left out on a clip
    /// under 24 pt wide or too short to hold it.
    static func drawLabel(in context: CGContext, frame: CGRect, text: String, background: NSColor, ink: NSColor,
                          style: TimelineStyle) {
        guard frame.width >= 24, frame.height >= 12, !text.isEmpty else { return }
        let size = TimelineDrawing.size(of: text, font: style.clipLabelFont)
        let tag = CGRect(x: frame.minX, y: frame.minY, width: min(size.width + 12, frame.width),
                         height: min(15, frame.height))
        let radius = min(cornerRadius, frame.width / 2, frame.height / 2)
        context.saveGState()
        context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.addPath(TimelineDrawing.roundedPath(tag, bottomRight: 4))
        context.setFillColor(background.cgColor)
        context.fillPath()
        TimelineDrawing.drawTruncated(text, in: tag.insetBy(dx: 6, dy: 0), font: style.clipLabelFont,
                                      color: ink, in: context)
        context.restoreGState()
    }

    /// A label already fitted and measured (`TimelineLabelFitter`): drawn
    /// without measuring or truncating anything, and cut by the clip's edge
    /// where only part of the clip is on screen.
    static func drawLabel(in context: CGContext, frame: CGRect, label: TimelineFittedLabel, background: NSColor,
                          ink: NSColor, style: TimelineStyle) {
        guard frame.width >= 24, frame.height >= 12, !label.text.isEmpty else { return }
        let tag = CGRect(x: frame.minX, y: frame.minY, width: min(label.width + 12, frame.width),
                         height: min(15, frame.height))
        let radius = min(cornerRadius, frame.width / 2, frame.height / 2)
        context.saveGState()
        context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.addPath(TimelineDrawing.roundedPath(tag, bottomRight: 4))
        context.setFillColor(background.cgColor)
        context.fillPath()
        context.clip(to: tag.insetBy(dx: 6, dy: 0))
        TimelineDrawing.draw(label.text,
                             at: CGPoint(x: tag.minX + 6,
                                         y: TimelineDrawing.textTop(centredOn: tag.midY, font: style.clipLabelFont)),
                             font: style.clipLabelFont, color: ink, in: context)
        context.restoreGState()
    }
}

// MARK: - Cue block

/// A cue on the read-only subtitle lane: from `minimumBlockWidth` wide a
/// block (the subtitle colour 34 % over the track, a 2 pt bar of it on the
/// leading edge), with its text on one line cut with an ellipsis from
/// `minimumTextWidth`; narrower, a tick of the subtitle colour.
enum TimelineCueBlock {
    static let minimumTextWidth: CGFloat = 30
    static let minimumBlockWidth: CGFloat = 8
    static let minimumWidth: CGFloat = 2
    static let barWidth: CGFloat = 2
    static let verticalInset: CGFloat = 4

    static func frame(startX: CGFloat, endX: CGFloat, lane: CGRect) -> CGRect {
        let inset = lane.height >= 20 ? verticalInset : 2
        return CGRect(x: min(startX, endX), y: lane.minY + inset, width: max(abs(endX - startX), minimumWidth),
                      height: max(0, lane.height - inset * 2 - 1))
    }

    static func draw(in context: CGContext, frame rect: CGRect, text: String?, color: NSColor,
                     style: TimelineStyle) {
        guard rect.height > 0 else { return }
        guard rect.width >= minimumBlockWidth else {
            context.addPath(CGPath(roundedRect: rect, cornerWidth: min(1, rect.width / 2), cornerHeight: 1,
                                   transform: nil))
            context.setFillColor(color.cgColor)
            context.fillPath()
            return
        }
        let tone = TimelineDrawing.token(color)
        let fill = tone.mixed(0.34, over: TimelineDrawing.token(style.laneTrack)).nsColor
        let ink = tone.mixed(0.30, over: ThemeColor(hex: 0xFFFFFF)).nsColor
        context.saveGState()
        context.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
        context.clip()
        context.setFillColor(fill.cgColor)
        context.fill(rect)
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: rect.minX, y: rect.minY, width: barWidth, height: rect.height))
        if let text, !text.isEmpty, rect.height >= 10, rect.width >= minimumTextWidth {
            let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: " ")
            TimelineDrawing.drawTruncated(line, in: rect.insetBy(dx: 6, dy: 0), font: style.cueFont, color: ink,
                                          in: context)
        }
        context.restoreGState()
    }
}

// MARK: - Marker flag

/// A named marker: a 1.5 pt line in the marker colour down the lane, a small
/// pennant at its top and the name beside it.
enum TimelineMarkerFlag {
    enum Side { case trailing, leading }

    static let pennant = CGSize(width: 7, height: 8)

    /// Trailing, unless the name would run past the lane's end.
    static func side(x: CGFloat, label: String, lane: CGRect, style: TimelineStyle) -> Side {
        let width = TimelineDrawing.size(of: label, font: style.markerFont).width
        return x + pennant.width + 4 + width > lane.maxX ? .leading : .trailing
    }

    static func draw(in context: CGContext, x: CGFloat, lane: CGRect, label: String, side: Side,
                     color: NSColor, style: TimelineStyle) {
        let top = lane.minY + 2
        let lineX = TimelineDrawing.snap(x, in: context)
        context.setFillColor(color.withAlphaComponent(0.85).cgColor)
        context.fill(CGRect(x: lineX - 0.5, y: top, width: 1.5, height: max(0, lane.maxY - 1 - top)))
        // The pennant, on the side the name is.
        let flag = CGMutablePath()
        let dir: CGFloat = side == .trailing ? 1 : -1
        let edge = side == .trailing ? lineX + 1 : lineX - 0.5
        flag.move(to: CGPoint(x: edge, y: top))
        flag.addLine(to: CGPoint(x: edge + dir * pennant.width, y: top + pennant.height / 2))
        flag.addLine(to: CGPoint(x: edge, y: top + pennant.height))
        flag.closeSubpath()
        context.addPath(flag)
        context.setFillColor(color.cgColor)
        context.fillPath()
        guard !label.isEmpty else { return }
        let size = TimelineDrawing.size(of: label, font: style.markerFont)
        let origin = CGPoint(x: side == .trailing ? edge + pennant.width + 3 : edge - pennant.width - 3 - size.width,
                             y: TimelineDrawing.textTop(centredOn: top + pennant.height / 2, font: style.markerFont))
        TimelineDrawing.draw(label, at: origin, font: style.markerFont, color: color, in: context)
    }
}

// MARK: - Playhead

/// The playhead: a plain 1 pt red line with a small triangle at its top, in
/// the ruler — as AlphaSUB draws it. No timecode flag: it hid the ruler, and
/// the transport shows the time. No glow: a shadow blur is an offscreen pass
/// on every frame of playback.
enum TimelinePlayhead {
    static let triangleSize = CGSize(width: 9, height: 6)

    /// The line over `rect` and the triangle hanging from `top`.
    static func draw(in context: CGContext, x: CGFloat, rect: CGRect, top: CGFloat, style: TimelineStyle) {
        let lineX = TimelineDrawing.snap(x, in: context)
        context.setFillColor(style.playhead.cgColor)
        context.fill(CGRect(x: lineX, y: rect.minY, width: 1, height: rect.height))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: lineX + 0.5 - triangleSize.width / 2, y: top))
        path.addLine(to: CGPoint(x: lineX + 0.5 + triangleSize.width / 2, y: top))
        path.addLine(to: CGPoint(x: lineX + 0.5, y: top + triangleSize.height))
        path.closeSubpath()
        context.addPath(path)
        context.fillPath()
    }
}
