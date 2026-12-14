import AppKit

// The console timeline's drawing primitives, ported from the Alpha Console
// prototype (ConsoleUI/TimelineStyle.swift, TimelineLanes.swift,
// TimelineBlocks.swift, TimelineOverlays.swift, TimelineWaveform.swift) by way
// of AlphaSUB's port (App/UI/Timeline/), with AlphaDCP's tokens and its cyan
// accent. Copied rather than shared, like ConsoleTheme.swift: AlphaDCP depends
// on AlphaShared alone, and only what the reel timeline draws is here.
//
// COORDINATES. Every primitive draws in points in a FLIPPED space: origin at
// the top-left, y growing downwards. ReelTimelineNSView is not flipped (its
// hit testing is y-up), so it renders its lanes into a flipped bitmap and
// flips its own context for the playhead and the ruler.
//
// Nothing here knows about reels, cues or time: callers convert to x
// positions and hand over rectangles, strings and colours.

/// The fonts and colours of the reel timeline.
struct TimelineStyle {
    var accent: ConsoleAccent

    // Fonts
    var rulerFont: NSFont
    var laneNameFont: NSFont
    var laneNameKern: CGFloat
    var laneDetailFont: NSFont
    var channelFont: NSFont
    var clipLabelFont: NSFont
    var cueFont: NSFont
    var reelFont: NSFont
    var reelBadgeFont: NSFont
    var markerFont: NSFont

    // Colours
    var background: NSColor
    var rulerBackground: NSColor
    var rulerMinorTick: NSColor
    var rulerMajorTick: NSColor
    var rulerText: NSColor
    var hairline: NSColor
    var laneHeaderBackground: NSColor
    var laneTrack: NSColor
    var laneName: NSColor
    var laneDetail: NSColor
    var reelBoundary: NSColor
    var picture: NSColor
    var pictureInk: NSColor
    var picturePlaceholder: NSColor
    var sound: NSColor
    var soundClipFill: NSColor
    var soundWaveform: WaveformAppearance
    var subtitle: NSColor
    var marker: NSColor
    var reelInk: NSColor
    var playhead: NSColor
    var emptySlot: NSColor
    var emptySlotStripe: NSColor
    var emptySlotNote: NSColor

    /// The console timeline for AlphaDCP (cyan accent). Every colour is the
    /// console's dark value: the timeline is judged on dark in every
    /// appearance.
    static func console(accent: ConsoleAccent = .dcp) -> TimelineStyle {
        TimelineStyle(
            accent: accent,
            rulerFont: Theme.NSFonts.mono(9.5),
            laneNameFont: Theme.NSFonts.label(9.5),
            laneNameKern: 9.5 * 0.08,
            laneDetailFont: Theme.NSFonts.mono(9.5),
            channelFont: Theme.NSFonts.mono(9),
            clipLabelFont: Theme.NSFonts.mono(9.5, weight: .medium),
            cueFont: Theme.NSFonts.ui(10, weight: .medium),
            reelFont: Theme.NSFonts.mono(10, weight: .medium),
            reelBadgeFont: Theme.NSFonts.mono(9, weight: .bold),
            markerFont: Theme.NSFonts.mono(9, weight: .semibold),
            background: Theme.Tokens.panel.darkOnly.nsColor,
            rulerBackground: Theme.Tokens.ruler.nsColor,
            rulerMinorTick: Theme.Tokens.rulerMinorTick.darkOnly.nsColor,
            rulerMajorTick: Theme.Tokens.rulerMajorTick.darkOnly.nsColor,
            rulerText: Theme.Tokens.text3.darkOnly.nsColor,
            hairline: Theme.Tokens.hairline.darkOnly.nsColor,
            laneHeaderBackground: Theme.Tokens.laneHeader.nsColor,
            laneTrack: Theme.Tokens.laneTrack.nsColor,
            laneName: Theme.Tokens.text2.darkOnly.nsColor,
            laneDetail: Theme.Tokens.text3.darkOnly.nsColor,
            reelBoundary: ThemeColor(hex: 0xFFFFFF, alpha: 0.10).nsColor,
            picture: Theme.Tokens.picture.nsColor,
            pictureInk: Theme.Tokens.pictureInk.nsColor,
            picturePlaceholder: ThemeColor(hex: 0x0D0F0D).nsColor,
            sound: Theme.Tokens.sound.nsColor,
            soundClipFill: Theme.Tokens.soundClipFill.nsColor,
            soundWaveform: .sound,
            subtitle: Theme.Tokens.subtitle.nsColor,
            marker: Theme.Tokens.marker.nsColor,
            reelInk: Theme.Tokens.reelInk.nsColor,
            playhead: Theme.Tokens.playhead.nsColor,
            emptySlot: ThemeColor(hex: 0x161616).nsColor,
            emptySlotStripe: ThemeColor(hex: 0x1D1D1D).nsColor,
            emptySlotNote: ThemeColor(hex: 0x5A5A5A).nsColor)
    }
}

// MARK: - Drawing support

enum TimelineDrawing {

    /// Renders `draw` into a bitmap of `size` points at `scale` pixels per
    /// point, in `colorSpace` (sRGB when nil). The context is flipped (origin
    /// top-left).
    static func image(size: CGSize, scale: CGFloat, colorSpace: CGColorSpace? = nil,
                      _ draw: (CGContext) -> Void) -> CGImage? {
        guard let bitmap = TimelineBitmap(size: size, scale: scale, colorSpace: colorSpace) else { return nil }
        bitmap.draw(draw)
        return bitmap.image
    }

    /// The colour space to build a cache in for drawing into `context`: the
    /// destination's own, so blitting the cache is a copy and not a colour
    /// match on every frame. sRGB when the destination has none a bitmap can
    /// use.
    static func cacheColorSpace(for context: CGContext) -> CGColorSpace? {
        guard let space = context.colorSpace, space.model == .rgb, space.numberOfComponents == 3 else {
            return CGColorSpace(name: CGColorSpace.sRGB)
        }
        return space
    }

    /// `x` moved onto the device pixel grid of `context`.
    static func snap(_ x: CGFloat, in context: CGContext) -> CGFloat {
        let device = context.convertToDeviceSpace(CGPoint(x: x, y: 0))
        let back = context.convertToUserSpace(CGPoint(x: device.x.rounded(), y: device.y))
        return back.x.isFinite ? back.x : x
    }

    /// Device pixels per point of `context`: 1 on a standard screen, 2 on Retina.
    static func backingScale(of context: CGContext) -> CGFloat {
        let transform = context.userSpaceToDeviceSpaceTransform
        let scale = hypot(transform.a, transform.b)
        return scale > 0 && scale.isFinite ? scale : 1
    }

    /// The size of one line of text.
    static func size(of text: String, font: NSFont, kern: CGFloat = 0) -> CGSize {
        let attributes: [NSAttributedString.Key: Any] = kern == 0 ? [.font: font] : [.font: font, .kern: kern]
        let size = (text as NSString).size(withAttributes: attributes)
        return CGSize(width: ceil(size.width - kern), height: ceil(size.height))
    }

    static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// One line of text with its top-left corner at `origin` (flipped).
    static func draw(_ text: String, at origin: CGPoint, font: NSFont, color: NSColor, kern: CGFloat = 0,
                     in context: CGContext) {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if kern != 0 { attributes[.kern] = kern }
        withGraphicsContext(context) {
            (text as NSString).draw(at: origin, withAttributes: attributes)
        }
    }

    /// One line centred vertically in `rect`, cut with an ellipsis at its
    /// trailing edge when it does not fit (flipped).
    static func drawTruncated(_ text: String, in rect: CGRect, font: NSFont, color: NSColor, kern: CGFloat = 0,
                              alignment: NSTextAlignment = .left, in context: CGContext) {
        guard rect.width > 1, rect.height > 1 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = alignment
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color,
                                                         .paragraphStyle: paragraph]
        if kern != 0 { attributes[.kern] = kern }
        let height = lineHeight(font)
        let box = CGRect(x: rect.minX, y: (rect.midY - height / 2).rounded(.down), width: rect.width, height: height)
        withGraphicsContext(context) {
            (text as NSString).draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: attributes)
        }
    }

    /// The top of one line of `font` centred on `midY`, on a whole point.
    static func textTop(centredOn midY: CGFloat, font: NSFont) -> CGFloat {
        (midY - lineHeight(font) / 2).rounded(.down)
    }

    /// Runs AppKit drawing against a flipped CGContext.
    static func withGraphicsContext(_ context: CGContext, _ body: () -> Void) {
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        body()
        NSGraphicsContext.current = previous
    }

    /// A rectangle with only some corners rounded.
    static func roundedPath(_ rect: CGRect, topLeft: CGFloat = 0, topRight: CGFloat = 0,
                            bottomRight: CGFloat = 0, bottomLeft: CGFloat = 0) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + topLeft, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRight, y: rect.minY))
        if topRight > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.maxX, y: rect.minY + topRight), radius: topRight)
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRight))
        if bottomRight > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                        tangent2End: CGPoint(x: rect.maxX - bottomRight, y: rect.maxY), radius: bottomRight)
        }
        path.addLine(to: CGPoint(x: rect.minX + bottomLeft, y: rect.maxY))
        if bottomLeft > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                        tangent2End: CGPoint(x: rect.minX, y: rect.maxY - bottomLeft), radius: bottomLeft)
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topLeft))
        if topLeft > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.minX + topLeft, y: rect.minY), radius: topLeft)
        }
        path.closeSubpath()
        return path
    }

    /// An NSColor as an sRGB ThemeColor, for mixing.
    static func token(_ color: NSColor) -> ThemeColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return ThemeColor(hex: 0x808080) }
        return ThemeColor(red: Double(rgb.redComponent), green: Double(rgb.greenComponent),
                          blue: Double(rgb.blueComponent), alpha: Double(rgb.alphaComponent))
    }
}

// MARK: - Cache bitmap

/// A bitmap the timeline keeps its cached layers in: flipped (origin
/// top-left), in points, at a pixel density, in a colour space. Kept rather
/// than rebuilt, so part of it can be redrawn (a thumbnail landing) without
/// redrawing the rest.
///
/// BGRA with premultiplied alpha — the byte order of a window's backing
/// store, so a blit is a copy; with alpha, so text is drawn exactly as it was
/// into the RGBA cache it replaces.
final class TimelineBitmap {
    let context: CGContext
    /// Size in points.
    let size: CGSize
    let scale: CGFloat
    let colorSpace: CGColorSpace
    /// The bitmap as it stands after the last `draw`.
    private(set) var image: CGImage?

    init?(size: CGSize, scale: CGFloat, colorSpace: CGColorSpace? = nil) {
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width > 0, height > 0,
              let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let made = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                             space: space, bitmapInfo: info)
            ?? CGColorSpace(name: CGColorSpace.sRGB).flatMap {
                CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                          space: $0, bitmapInfo: info)
            }
        guard let context = made, let used = context.colorSpace else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        self.context = context
        self.size = size
        self.scale = scale
        self.colorSpace = used
    }

    /// Draws into the bitmap: everywhere, or only inside `region` (points,
    /// flipped). The region is cleared first unless `opaqueBody` says the
    /// body paints every pixel of it anyway.
    func draw(in region: CGRect? = nil, opaqueBody: Bool = false, _ body: (CGContext) -> Void) {
        // Let go of the last image before drawing, so the context does not
        // copy its whole buffer to keep that image intact.
        image = nil
        context.saveGState()
        let area = region ?? CGRect(origin: .zero, size: size)
        context.clip(to: area)
        if !opaqueBody { context.clear(area) }
        body(context)
        context.restoreGState()
        image = context.makeImage()
    }
}
