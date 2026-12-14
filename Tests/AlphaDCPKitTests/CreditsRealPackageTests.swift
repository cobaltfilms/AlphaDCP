import XCTest
import ImageIO
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Credits detection on a real package, for measuring rather than asserting.
///
///     CREDITS_DCP=/path/to/package  CREDITS_OUT=/tmp/credits \
///       swift test --filter CreditsRealPackageTests
///
/// Runs the whole detector — Grok, Vision, the sound — prints every proposal
/// beside the markers the CPL already carries (a hand-placed FFEC is the
/// ground truth), and with CREDITS_OUT writes each proposed frame and its two
/// neighbours as PNGs to look at. Skipped without CREDITS_DCP: no repository
/// holds a feature.
final class CreditsRealPackageTests: XCTestCase {

    func testDetectCreditsInARealPackage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CREDITS_DCP"] else {
            throw XCTSkip("set CREDITS_DCP to a DCP folder to run credits detection on it")
        }
        let imported = try DCPPackageReader.read(packageURL: URL(fileURLWithPath: path))
        let composition = imported.composition
        let durations = composition.reels.map(\.durationEditUnits)
        let fps = composition.editRate
        let keys = imported.contentKeys

        let reader = CompositionPictureReader(composition: composition, pictureSources: [], contentKeys: keys)
        let analyzer = CreditsAnalyzer(
            source: reader,
            sound: { range in
                try CreditsSoundAnalyzer.profile(of: composition, frames: range, contentKeys: keys,
                                                 isCancelled: { false })
            },
            reelDurations: durations, fps: fps)
        var request = CreditsDetectionRequest(options: [.endCreditStarts, .endCreditEnds, .titleCredits])
        if let tail = env["CREDITS_TAIL_MINUTES"].flatMap(Double.init) { request.tailMinutes = tail }

        let started = Date()
        let result = try await analyzer.run(request)
        let elapsed = Date().timeIntervalSince(started)

        let rate = FrameRate.closest(to: fps)
        func tc(_ frame: Int) -> String { Timecode(totalFrames: Int64(frame), frameRate: rate).smpteString }
        print("CREDITS \(composition.title) — \(durations.reduce(0, +)) frames at \(fps) fps, \(durations.count) reel(s)")
        print(String(format: "CREDITS ran in %.1f s, sound: %@", elapsed, result.usedSound ? "yes" : "no"))
        for note in result.notes { print("CREDITS note: \(note)") }
        for (reel, set) in composition.reels.enumerated() {
            for marker in set.markers ?? [] {
                let frame = CreditsTimebase.compositionFrame(reel: reel, offset: marker.offsetEditUnits,
                                                             reelDurations: durations)
                print("CREDITS cpl      \(marker.label.rawValue) \(tc(frame)) (frame \(frame))")
            }
        }
        for p in result.proposals {
            print(String(format: "CREDITS proposed %@ %@ (frame %d, reel %d offset %d) %.2f %@",
                         p.label.rawValue, tc(p.compositionFrame), p.compositionFrame, p.reel + 1, p.offset,
                         p.confidence, String(describing: p.reason)))
        }

        try await writeFrames(result.proposals.flatMap { [$0.compositionFrame - 1, $0.compositionFrame,
                                                          $0.compositionFrame + 1] },
                              from: reader, named: { frame in
            result.proposals.first { abs($0.compositionFrame - frame) <= 1 }.map { "\($0.label.rawValue)_\(frame)" }
                ?? "\(frame)"
        })
    }

    /// What the detector saw, sample by sample, over part of a package:
    ///
    ///     CREDITS_DCP=… CREDITS_DUMP_FROM=17000 [CREDITS_DUMP_TO=…]
    ///     [CREDITS_DUMP_STEP=1 (seconds)] [CREDITS_FRAMES=18600,22215 CREDITS_OUT=…]
    ///       swift test --filter CreditsRealPackageTests/testDumpCreditsSamples
    ///
    /// For finding out why a real film's credits were or were not found.
    func testDumpCreditsSamples() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CREDITS_DCP"], let from = env["CREDITS_DUMP_FROM"].flatMap(Int.init) else {
            throw XCTSkip("set CREDITS_DCP and CREDITS_DUMP_FROM to dump what the detector sees")
        }
        let imported = try DCPPackageReader.read(packageURL: URL(fileURLWithPath: path))
        let composition = imported.composition
        let durations = composition.reels.map(\.durationEditUnits)
        let fps = composition.editRate
        let to = env["CREDITS_DUMP_TO"].flatMap(Int.init) ?? durations.reduce(0, +)
        let reader = CompositionPictureReader(composition: composition, pictureSources: [],
                                              contentKeys: imported.contentKeys)
        let analyzer = CreditsAnalyzer(source: reader, reelDurations: durations, fps: fps)
        var request = CreditsDetectionRequest(options: .endCreditStarts)
        request.sampleInterval = env["CREDITS_DUMP_STEP"].flatMap(Double.init) ?? 1
        let range = from..<to
        let rate = FrameRate.closest(to: fps)
        func tc(_ frame: Int) -> String { Timecode(totalFrames: Int64(frame), frameRate: rate).smpteString }

        let active = try await analyzer.activeArea(range, isCancelled: { false })
        print("DUMP active area \(active)")
        let started = Date()
        let samples = try await analyzer.measure(range, active: active,
                                                 stride: max(1, Int((request.sampleInterval * fps).rounded())),
                                                 request: request, isCancelled: { false }) { _ in }
        print(String(format: "DUMP %d samples in %.1f s", samples.count, Date().timeIntervalSince(started)))
        let kinds = CreditsDetector.classify(samples, fps: fps)
        for (s, k) in zip(samples, kinds) {
            let f = s.features
            print(String(format: "DUMP %@ %6d %-15@ dark %.2f dom %.2f lit %.3f boxes %2d cov %.4f dy %5.2f dx %5.2f ncc %.2f speed %.3f",
                         tc(s.frame), s.frame, k.rawValue, f.darkFraction, f.dominantBinShare, f.litFraction,
                         f.textBoxes.count, f.textCoverage, s.dy, s.dx, s.ncc, s.speed(fps: fps)))
        }
        for span in CreditsDetector.spans(kinds) {
            print("DUMP span \(span.kind.rawValue) \(tc(samples[span.samples.lowerBound].frame))–\(tc(samples[span.samples.upperBound - 1].frame))")
        }
        let frames = (env["CREDITS_FRAMES"] ?? "").split(separator: ",").compactMap { Int($0) }
        try await writeFrames(frames, from: reader, named: { "\($0)" })
    }

    private func writeFrames(_ frames: [Int], from reader: CompositionPictureReader,
                             named: (Int) -> String) async throws {
        guard let out = ProcessInfo.processInfo.environment["CREDITS_OUT"], !frames.isEmpty else { return }
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let planes = try await reader.planes(at: frames, isCancelled: { false })
        for frame in Set(frames).sorted() {
            guard let image = planes[frame]?.grayImage() else { continue }
            let url = dir.appendingPathComponent("\(named(frame)).png")
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { continue }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
    }
}
