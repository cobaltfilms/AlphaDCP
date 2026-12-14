import XCTest
import CoreGraphics
import CoreText
@testable import AlphaDCPKit

/// Finding text in a frame: strokes on flat backgrounds, Vision elsewhere.
final class CreditsTextFinderTests: XCTestCase {

    /// Text drawn with CoreText on a flat background, as a linear-light plane.
    private func card(_ lines: [String], size: CGFloat = 14, text: CGFloat = 1, background: CGFloat = 0,
                      width: Int = 1024, height: Int = 429, top: CGFloat = 0.3) -> LumaPlane {
        let space = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: background, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Times New Roman" as CFString, size, nil)
        for (i, string) in lines.enumerated() {
            let attributed = NSAttributedString(string: string, attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: text, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
            // CoreGraphics' origin is the bottom left.
            ctx.textPosition = CGPoint(x: (CGFloat(width) - lineWidth) / 2,
                                       y: CGFloat(height) * (1 - top) - CGFloat(i) * size * 1.6)
            CTLineDraw(line, ctx)
        }
        let table = LumaTransfer.video.table(levels: 256)
        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return LumaPlane(width: width, height: height,
                         pixels: (0..<(width * height)).map { table[Int(bytes[$0])] })
    }

    func testStrokesFindCreditLinesOnBlack() {
        let plane = card(["Sound Editor    SÉVERINE DUPRÉ", "Sound Mixer    JEAN-FRANÇOIS MARTIN",
                          "Music and Arrangements by    MARC DUPONT"])
        let boxes = StrokeTextFinder().textBoxes(in: plane)
        XCTAssertEqual(boxes.count, 3, "\(boxes)")
        XCTAssertTrue(boxes.allSatisfy { $0.midY > 0.25 && $0.midY < 0.5 })
    }

    /// A director card in dark grey — Vision read nothing on the real one.
    func testStrokesFindDimGreyText() {
        let plane = card(["Written and Directed by", "Jane Doe"], size: 22, text: 0.27)
        XCTAssertEqual(StrokeTextFinder().textBoxes(in: plane).count, 2)
    }

    func testStrokesFindDarkTextOnAWhiteCard() {
        let plane = card(["A FILM BY JEANNE DUPONT"], size: 18, text: 0.05, background: 0.95)
        XCTAssertEqual(StrokeTextFinder().textBoxes(in: plane).count, 1)
    }

    func testStrokesFindNothingInBlackOrInPicture() {
        XCTAssertTrue(StrokeTextFinder().textBoxes(in: LumaPlane(width: 512, height: 214)).isEmpty)
        var rng = SeededGenerator(seed: 3)
        let picture = LumaPlane(width: 512, height: 214, pixels: (0..<(512 * 214)).map { _ in
            Float.random(in: 0.05...0.5, using: &rng)
        })
        XCTAssertTrue(StrokeTextFinder().textBoxes(in: picture).isEmpty,
                      "photographed picture is Vision's, not the stroke finder's")
    }

    /// A row of lights in a night scene: bright, sharp, on black — and not
    /// text, because letters make edges every few pixels and lights do not.
    func testStreetLightsAreNotText() {
        var plane = LumaPlane(width: 1024, height: 429)
        for light in 0..<8 {
            let x0 = 100 + light * 110
            for y in 200..<208 { for x in x0..<(x0 + 8) { plane[x, y] = 0.9 } }
        }
        XCTAssertTrue(StrokeTextFinder().textBoxes(in: plane).isEmpty)
    }

    /// Grain in black is not text.
    func testGrainInBlackIsNotText() {
        var rng = SeededGenerator(seed: 5)
        let grain = LumaPlane(width: 512, height: 214, pixels: (0..<(512 * 214)).map { _ in
            Float.random(in: 0...0.003, using: &rng)
        })
        XCTAssertTrue(StrokeTextFinder().textBoxes(in: grain).isEmpty)
    }

    /// Vision, for text over picture: it reads a credit drawn large enough.
    func testVisionFindsATitleOverPicture() {
        let plane = card(["Directed by Jane Doe"], size: 40, text: 1, background: 0.3)
        XCTAssertFalse(VisionCreditsTextFinder().textBoxes(in: plane).isEmpty)
    }
}
