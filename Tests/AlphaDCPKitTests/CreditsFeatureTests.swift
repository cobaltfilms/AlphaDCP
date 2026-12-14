import XCTest
import CoreGraphics
@testable import AlphaDCPKit

/// The measurements credits detection makes on one picture: black, lit,
/// uniform, where the matte is, and how far the content moved.
final class CreditsFeatureTests: XCTestCase {

    private typealias X = CreditsFeatureExtractor

    /// A row profile with bumps at irregular places, like lines of text,
    /// with its content moved UP by `shift` rows: row i shows what row
    /// i + shift showed before.
    private func profile(_ n: Int, shiftedBy shift: Double) -> [Float] {
        let bumps: [(at: Double, width: Double)] = [(20, 3), (47, 2), (61, 4), (95, 2.5), (130, 3), (152, 2), (170, 3.5)]
        return (0..<n).map { i in
            let y = Double(i) + shift
            return Float(bumps.reduce(0) { $0 + exp(-pow((y - $1.at) / $1.width, 2)) })
        }
    }

    // MARK: Motion

    func testShiftFindsWholeAndFractionalMotion() {
        for s in [0.0, 1, 2.3, 4.7, -3.4, 12.25] {
            let r = X.shift(from: profile(200, shiftedBy: 0), to: profile(200, shiftedBy: s), maxShift: 24)
            XCTAssertEqual(Double(r.shift), s, accuracy: 0.15, "shift \(s)")
            XCTAssertGreaterThan(r.ncc, 0.95, "shift \(s)")
        }
    }

    /// Black must never pass for a roll: a flat profile correlates with nothing.
    func testAFlatProfileMatchesNothing() {
        let flat = [Float](repeating: 0, count: 200)
        XCTAssertEqual(X.shift(from: flat, to: flat, maxShift: 24).ncc, 0)
    }

    func testUnrelatedPicturesDoNotCorrelate() {
        var rng = SystemRandomNumberGenerator()
        let a = (0..<200).map { _ in Float.random(in: 0...1, using: &rng) }
        let b = (0..<200).map { _ in Float.random(in: 0...1, using: &rng) }
        XCTAssertLessThan(X.shift(from: a, to: b, maxShift: 24).ncc, 0.5)
    }

    // MARK: Levels

    func testDarkAndLitFractions() {
        var plane = LumaPlane(width: 100, height: 100)
        for y in 40..<50 { for x in 40..<50 { plane[x, y] = 0.8 } }
        let f = X.features(of: plane, textBoxes: [])
        XCTAssertEqual(f.darkFraction, 0.99, accuracy: 1e-6)
        XCTAssertEqual(f.litFraction, 0.01, accuracy: 1e-6)
        XCTAssertGreaterThan(f.dominantBinShare, 0.98, "a card on black is a uniform background")
    }

    func testPhotographedPictureIsNotUniform() {
        var rng = SystemRandomNumberGenerator()
        let plane = LumaPlane(width: 100, height: 100,
                              pixels: (0..<10_000).map { _ in Float.random(in: 0.02...0.6, using: &rng) })
        let f = X.features(of: plane, textBoxes: [])
        XCTAssertLessThan(f.darkFraction, 0.05)
        XCTAssertLessThan(f.dominantBinShare, 0.5)
    }

    /// Both sources are compared in linear light: black is 0 in both, and
    /// reference white is 1 in both.
    func testTransfersAgreeOnBlackAndWhite() {
        let dcdm = LumaTransfer.dcdm.table(levels: 4096)
        let video = LumaTransfer.video.table(levels: 256)
        XCTAssertEqual(dcdm[0], 0)
        XCTAssertEqual(video[0], 0)
        XCTAssertEqual(video[255], 1, accuracy: 1e-6)
        // 48 cd/m² is DCDM code (48/52.37)^(1/2.6) · 4095 ≈ 3960.
        XCTAssertEqual(dcdm[3960], 1, accuracy: 0.01)
        XCTAssertEqual(dcdm[4095], 52.37 / 48, accuracy: 1e-4)
    }

    func testPlanar16ReadsTheLuminanceComponent() {
        let w = 4, h = 2
        var samples = [UInt16](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { samples[w * h + i] = 4095 }        // Y' = peak, X' and Z' = 0
        let data = samples.withUnsafeBytes { Data($0) }
        let plane = LumaPlane.fromPlanar16(data, width: w, height: h, component: 1, precision: 12, transfer: .dcdm)
        XCTAssertEqual(plane?.pixels.first ?? 0, 52.37 / 48, accuracy: 1e-4)
        XCTAssertEqual(LumaPlane.fromPlanar16(data, width: w, height: h, component: 0, precision: 12,
                                              transfer: .dcdm)?.pixels.first, 0)
    }

    func testDownsamplingAverages() {
        let plane = LumaPlane(width: 4, height: 2, pixels: [0, 1, 1, 1,
                                                            0, 0, 1, 1])
        let half = plane.downsampled(by: 2)
        XCTAssertEqual(half.width, 2)
        XCTAssertEqual(half.height, 1)
        XCTAssertEqual(half.pixels, [0.25, 1])
    }

    // MARK: Text

    /// A line or two at the bottom of the frame is a burned-in subtitle, and
    /// a subtitle is not a credit.
    func testSubtitleOnlyTextIsDropped() {
        let plane = LumaPlane(width: 100, height: 100)
        let subtitle = [CGRect(x: 0.3, y: 0.85, width: 0.4, height: 0.05),
                        CGRect(x: 0.3, y: 0.91, width: 0.4, height: 0.05)]
        XCTAssertTrue(X.features(of: plane, textBoxes: subtitle).textBoxes.isEmpty)

        let card = subtitle + [CGRect(x: 0.3, y: 0.4, width: 0.4, height: 0.05)]
        XCTAssertEqual(X.features(of: plane, textBoxes: card).textBoxes.count, 3,
                       "text higher up makes the bottom lines part of the card")
    }

    /// …but a roll entering from the bottom is also a line in the bottom
    /// fifth. It moves, so the caller keeps it.
    func testLowTextIsKeptWhenThePictureRises() {
        let plane = LumaPlane(width: 100, height: 100)
        let entering = [CGRect(x: 0.3, y: 0.92, width: 0.4, height: 0.05)]
        XCTAssertEqual(X.features(of: plane, textBoxes: entering, keepLowText: true).textBoxes.count, 1)
    }

    func testTextCoverageIsMeasuredInsideTheActivePicture() {
        let plane = LumaPlane(width: 100, height: 100)
        let box = CGRect(x: 0.25, y: 0.4, width: 0.5, height: 0.1)
        let f = X.features(of: plane, active: CGRect(x: 0, y: 0.25, width: 1, height: 0.5), textBoxes: [box])
        XCTAssertEqual(f.textCoverage, 0.1, accuracy: 1e-5)
    }

    // MARK: Matte

    func testActiveAreaTakesOffLetterboxBars() {
        var rng = SystemRandomNumberGenerator()
        let planes = (0..<5).map { _ -> LumaPlane in
            var p = LumaPlane(width: 200, height: 100)
            for y in 12..<88 { for x in 0..<200 { p[x, y] = Float.random(in: 0.05...0.5, using: &rng) } }
            return p
        }
        let area = X.activeArea(of: planes)
        XCTAssertEqual(area.minY, 0.12, accuracy: 0.011)
        XCTAssertEqual(area.maxY, 0.88, accuracy: 0.011)
        XCTAssertEqual(area.minX, 0, accuracy: 1e-9)
        XCTAssertEqual(area.width, 1, accuracy: 1e-9)
    }

    /// On a roll most of each frame is black; measured over the window the
    /// text has crossed every row, so nothing is taken as matte.
    func testARollOverBlackIsNotAMatte() {
        let planes = stride(from: 0, to: 100, by: 10).map { row -> LumaPlane in
            var p = LumaPlane(width: 100, height: 100)
            for y in row..<min(100, row + 6) { for x in 30..<70 { p[x, y] = 0.8 } }
            return p
        }
        let area = X.activeArea(of: planes)
        XCTAssertEqual(area.height, 1, accuracy: 0.05)
    }

    func testHistogramDistanceOfACut() {
        var rng = SystemRandomNumberGenerator()
        let black = X.features(of: LumaPlane(width: 50, height: 50), textBoxes: [])
        let picture = X.features(of: LumaPlane(width: 50, height: 50, pixels: (0..<2500).map { _ in
            Float.random(in: 0.05...0.5, using: &rng)
        }), textBoxes: [])
        XCTAssertGreaterThan(X.histogramDistance(black.histogram, picture.histogram), 0.9)
        XCTAssertEqual(X.histogramDistance(picture.histogram, picture.histogram), 0)
    }
}
