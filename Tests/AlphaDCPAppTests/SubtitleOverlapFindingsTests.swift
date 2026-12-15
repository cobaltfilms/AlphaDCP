import XCTest
import AlphaSubCore
import AlphaSubFormats
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// Subtitles drawn over each other on screen. A package read through the
/// app's own import is judged where its file puts each line; any other track
/// as it will be written. A collision is a warning of its own kind; a cue the
/// file check could not look at is information. An untouched package and an
/// ordinary project gain no finding at all.
@MainActor
final class SubtitleOverlapFindingsTests: XCTestCase {

    private static let overlapKinds: Set<String> = [ConformanceKind.overlapOnScreen.rawValue,
                                                    ConformanceKind.notComparedWithFile.rawValue]

    private func cue(_ from: Double, _ to: Double, _ text: String) -> Subtitle {
        Subtitle(startTime: Timecode.fromSeconds(from, frameRate: .fps24),
                 endTime: Timecode.fromSeconds(to, frameRate: .fps24),
                 textBlocks: [TextBlock(plainText: text)])
    }

    /// A subtitle-only InterOp package, written by the real writer, imported
    /// by the app as an operator would.
    private func imported(_ cues: [Subtitle]) throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-overlap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = cues
        let request = DCPPackageWriter.Request(
            packageName: "Overlap_SHR_F_FR-FR_BE_51_2K_CBF_20261214_CBF_IOP_OV",
            contentKind: "short",
            reels: [DCPPackageWriter.ReelSubtitles(track: track)],
            frameRate: .fps24)
        let package = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        return model
    }

    private func check(_ model: AlphaDCPModel) throws -> [DCPSubtitleConformance.Issue] {
        let store = try XCTUnwrap(model.store)
        return DCPSubtitleConformance.check(project: store.project, tracks: store.allTracks())
    }

    func testAnUntouchedImportedPackageGainsNoFinding() throws {
        let model = try imported([cue(1, 3, "Bonjour"), cue(4, 6, "Au revoir")])
        let store = try XCTUnwrap(model.store)
        let tracks = store.allTracks()
        XCTAssertFalse(tracks.isEmpty)
        // The app's import path keeps every cue placed and worded as the file
        // wrote it, so the file check judges all of them.
        XCTAssertTrue(tracks.values.allSatisfy(\.isAsImportedFromDCP),
                      "the import lost the file's placement: the cues would go uncompared")
        XCTAssertEqual(try check(model).filter { Self.overlapKinds.contains($0.kind) }, [])
        let findings = DCPFindings.compute(project: store.project, tracks: tracks)
        XCTAssertFalse(findings.findings.contains { $0.severity == .information })
    }

    func testLinesThatCollideInAnImportedPackageAreAWarningJudgedOnTheFile() throws {
        // Two cues on screen together, both where the writer puts a single
        // line: one is drawn over the other.
        let model = try imported([cue(1, 4, "Bonjour"), cue(2, 5, "Au revoir")])
        let issues = try check(model)
        let overlap = issues.filter { $0.kind == ConformanceKind.overlapOnScreen.rawValue }
        XCTAssertFalse(overlap.isEmpty, "the collision was not found: \(issues.map(\.kind))")
        XCTAssertTrue(overlap.allSatisfy { $0.severity == .warning })
        XCTAssertFalse(issues.contains { $0.kind == ConformanceKind.notComparedWithFile.rawValue },
                       "the imported cues were not compared with their file")

        let store = try XCTUnwrap(model.store)
        let findings = DCPFindings.compute(project: store.project, tracks: store.allTracks())
        XCTAssertEqual(findings.errorCount, 0, "a collision is never an error")
        XCTAssertTrue(findings.findings.contains {
            $0.severity == .warning && $0.message.contains(overlap[0].title)
        })
    }

    func testAnOrdinaryAuthoredTrackGainsNoFinding() throws {
        let id = UUID()
        var track = Track(id: id, name: "EN", language: LanguageCode("en"))
        track.frameRate = .fps24
        track.subtitles = [cue(1, 3, "Hello"), cue(4, 6, "Goodbye")]
        let composition = DCPComposition(standard: .smpte, title: "CPL",
                                         reels: [DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24,
                                                                              intrinsicDuration: 240, duration: 240))])
        let source = DCPSubtitleSource(id: id, name: "EN", language: "en",
                                       origin: .embedded(entry: "s.json"),
                                       cachedCueCount: 2, compositionID: composition.uuid)
        let project = DCPProject(title: "Authored", standard: .smpte,
                                 compositions: [composition], subtitleSources: [source])
        XCTAssertFalse(track.isAsImportedFromDCP)
        let issues = DCPSubtitleConformance.check(project: project, tracks: [id: track])
        XCTAssertEqual(issues.filter { Self.overlapKinds.contains($0.kind) }, [])
        XCTAssertFalse(DCPFindings.compute(project: project, tracks: [id: track])
            .findings.contains { $0.severity == .information })
    }

    func testInformationIsNeitherCountedNorQuoted() {
        let note = DCPFindings.Finding(severity: .information, clause: "subtitles",
                                       message: "3 cues were not compared with the file")
        let result = DCPFindings(findings: [note])
        XCTAssertEqual(result.errorCount, 0)
        XCTAssertEqual(result.warningCount, 0)
        XCTAssertTrue(result.isConformant, "information is not a fault")
        XCTAssertNil(result.headline, "the strip quotes problems, not information")
    }
}
