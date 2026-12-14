import XCTest
import CoreGraphics
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// A whole detection run over a film drawn frame by frame: a scene, two
/// cards, a roll that cuts in, black. No decoder and no Vision — the text
/// finder sees bright lines on black, which is all a credit is to it.
final class CreditsAnalyzerTests: XCTestCase {

    func testFindsEveryEndCreditEdgeOnItsFrame() async throws {
        let film = SyntheticFilm()
        let analyzer = CreditsAnalyzer(source: film, textFinder: BrightLineTextFinder(),
                                       reelDurations: SyntheticFilm.reels, fps: 24)
        let result = try await analyzer.run(CreditsDetectionRequest(options: [.endCreditStarts, .endCreditEnds]))
        let byLabel = Dictionary(uniqueKeysWithValues: result.proposals.map { ($0.label, $0) })

        XCTAssertEqual(try XCTUnwrap(byLabel[.ffec]).compositionFrame, SyntheticFilm.cardA.lowerBound, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(byLabel[.ffmc]).compositionFrame, SyntheticFilm.roll.lowerBound, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(byLabel[.lfec]).compositionFrame, SyntheticFilm.cardB.upperBound - 1, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(byLabel[.lfmc]).compositionFrame, SyntheticFilm.roll.upperBound - 1, accuracy: 1)

        // Reel and offset agree with the composition frame.
        for proposal in result.proposals {
            XCTAssertEqual(CreditsTimebase.compositionFrame(reel: proposal.reel, offset: proposal.offset,
                                                            reelDurations: SyntheticFilm.reels),
                           proposal.compositionFrame)
            XCTAssertNotNil(proposal.thumbnail)
        }
        XCTAssertEqual(byLabel[.ffec]?.reel, 1)
        XCTAssertFalse(result.usedSound)
        XCTAssertTrue(result.notes.isEmpty, "\(result.notes)")
    }

    func testTheSoundTakesPartWhenThereIsSome() async throws {
        let analyzer = CreditsAnalyzer(
            source: SyntheticFilm(), textFinder: BrightLineTextFinder(),
            sound: { range in
                CreditsSoundProfile(windows: stride(from: Double(range.lowerBound) / 24,
                                                    to: Double(range.upperBound) / 24, by: 0.75).map {
                    CreditsSoundProfile.Window(start: $0, end: $0 + 1.5, speech: 0.02, music: 0.9)
                })
            },
            reelDurations: SyntheticFilm.reels, fps: 24)
        let result = try await analyzer.run(CreditsDetectionRequest(options: .endCreditStarts))
        XCTAssertTrue(result.usedSound)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(result.proposals.first { $0.label == .ffec }).confidence,
                                    CreditsTuning.default.preselectConfidence)
    }

    func testSoundThatFailsLeavesThePictureToDecide() async throws {
        struct Deaf: Error {}
        let analyzer = CreditsAnalyzer(source: SyntheticFilm(), textFinder: BrightLineTextFinder(),
                                       sound: { _ in throw Deaf() },
                                       reelDurations: SyntheticFilm.reels, fps: 24)
        let result = try await analyzer.run(CreditsDetectionRequest(options: .endCreditStarts))
        XCTAssertEqual(result.proposals.count, 2)
        XCTAssertTrue(result.notes.contains { if case .soundUnavailable = $0 { return true }; return false })
    }

    func testOnlyTheOptionsAskedForComeBack() async throws {
        let analyzer = CreditsAnalyzer(source: SyntheticFilm(), textFinder: BrightLineTextFinder(),
                                       reelDurations: SyntheticFilm.reels, fps: 24)
        let result = try await analyzer.run(CreditsDetectionRequest(options: .endCreditEnds))
        XCTAssertEqual(Set(result.proposals.map(\.label)), [.lfec, .lfmc])
    }

    func testCancellingStopsTheRun() async {
        let analyzer = CreditsAnalyzer(source: SyntheticFilm(), textFinder: BrightLineTextFinder(),
                                       reelDurations: SyntheticFilm.reels, fps: 24)
        do {
            _ = try await analyzer.run(CreditsDetectionRequest(options: .endCreditStarts), isCancelled: { true })
            XCTFail("a cancelled run must not return proposals")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAFilmWithoutCreditsSaysSo() async throws {
        let analyzer = CreditsAnalyzer(source: SyntheticFilm(creditless: true), textFinder: BrightLineTextFinder(),
                                       reelDurations: SyntheticFilm.reels, fps: 24)
        let result = try await analyzer.run(CreditsDetectionRequest(options: .endCreditStarts))
        XCTAssertTrue(result.proposals.isEmpty)
        XCTAssertEqual(result.notes, [.noEndCredits])
    }
}

private func XCTAssertEqual(_ a: Int, _ b: Int, accuracy: Int, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertLessThanOrEqual(abs(a - b), accuracy, "\(a) is not within \(accuracy) of \(b)", file: file, line: line)
}

// MARK: - The drawn film

/// 512×214 at 24 fps, two reels:
///
///     0 …1444   a scene (noise that changes every frame)
///     1445…1552 card A          1553…1564 black
///     1565…1689 card B          1690…2169 a roll, cut in, 1 px per frame up
///     2170…2239 black
final class SyntheticFilm: CreditsFrameSource, @unchecked Sendable {
    static let width = 512, height = 214
    static let cardA = 1445..<1553
    static let cardB = 1565..<1690
    static let roll = 1690..<2170
    static let total = 2240
    static let reels = [1200, 1040]

    let notes: [CreditsNote] = []
    private let creditless: Bool
    private static let scene: [LumaPlane] = (0..<8).map { i in
        var rng = SeededGenerator(seed: UInt64(i) &+ 1)
        return LumaPlane(width: width, height: height, pixels: (0..<(width * height)).map { _ in
            0.05 + 0.4 * Float.random(in: 0...1, using: &rng)
        })
    }
    /// The roll's sheet: text lines as (first row, height, x range).
    private let sheet: [(row: Int, height: Int, xs: Range<Int>)]

    init(creditless: Bool = false) {
        self.creditless = creditless
        var rng = SeededGenerator(seed: 7)
        var lines: [(Int, Int, Range<Int>)] = []
        var row = 200
        while row < Self.height + Self.roll.count + 20 {
            let width = Int.random(in: 60...300, using: &rng)
            let centre = Self.width / 2 + Int.random(in: -40...40, using: &rng)
            lines.append((row, 6, (centre - width / 2)..<(centre + width / 2)))
            row += 6 + Int.random(in: 12...30, using: &rng)
        }
        sheet = lines
    }

    func planes(at frames: [Int], isCancelled: @escaping @Sendable () -> Bool) async throws -> [Int: LumaPlane] {
        var result: [Int: LumaPlane] = [:]
        for frame in frames where frame >= 0 && frame < Self.total {
            if isCancelled() { throw CancellationError() }
            result[frame] = plane(frame)
        }
        return result
    }

    func plane(_ frame: Int) -> LumaPlane {
        var plane = LumaPlane(width: Self.width, height: Self.height)
        func bar(_ rows: Range<Int>, _ xs: Range<Int>) {
            for y in rows where y >= 0 && y < Self.height {
                for x in xs where x >= 0 && x < Self.width { plane[x, y] = 0.8 }
            }
        }
        if creditless || frame < Self.cardA.lowerBound {
            // Eight pictures in turn: every frame differs from the last, and
            // the film costs eight pictures to draw rather than two thousand.
            return Self.scene[frame % Self.scene.count]
        } else if Self.cardA.contains(frame) {
            bar(90..<96, 156..<356); bar(104..<110, 181..<331); bar(118..<124, 206..<306)
        } else if Self.cardB.contains(frame) {
            bar(80..<86, 100..<412); bar(100..<106, 170..<342)
        } else if Self.roll.contains(frame) {
            let r = frame - Self.roll.lowerBound
            for line in sheet { bar((line.row - r)..<(line.row - r + line.height), line.xs) }
        }
        return plane
    }
}

/// Bright horizontal lines on a dark frame, reported as text — what Vision
/// would say of a credit, without Vision.
struct BrightLineTextFinder: CreditsTextFinder {
    func textBoxes(in plane: LumaPlane) -> [CGRect] {
        let dark = plane.pixels.reduce(0) { $0 + ($1 < 0.01 ? 1 : 0) }
        guard Double(dark) >= 0.5 * Double(plane.pixels.count) else { return [] }
        var boxes: [CGRect] = []
        var bandStart: Int?
        var minX = Int.max, maxX = -1
        for y in 0...plane.height {
            var rowMin = Int.max, rowMax = -1
            if y < plane.height {
                for x in 0..<plane.width where plane[x, y] > 0.2 {
                    rowMin = min(rowMin, x); rowMax = max(rowMax, x)
                }
            }
            if rowMax >= 0 {
                if bandStart == nil { bandStart = y }
                minX = min(minX, rowMin); maxX = max(maxX, rowMax)
            } else if let start = bandStart {
                boxes.append(CGRect(x: CGFloat(minX) / CGFloat(plane.width),
                                    y: CGFloat(start) / CGFloat(plane.height),
                                    width: CGFloat(maxX - minX + 1) / CGFloat(plane.width),
                                    height: CGFloat(y - start) / CGFloat(plane.height)))
                bandStart = nil
                minX = .max; maxX = -1
            }
        }
        return boxes
    }

    func recognizedText(in plane: LumaPlane) -> [String] { [] }
}

/// SplitMix64: the same film every run.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
