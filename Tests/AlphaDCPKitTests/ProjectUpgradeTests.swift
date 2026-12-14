import XCTest
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// Opening a project written by an earlier AlphaDCP, and saving without losing
/// what a newer one wrote. The case that drove it (2026-09-10): a 1.0.15
/// project whose sound was routed straight from WAV files exported from 1.2.0
/// with no sound at all, and nothing said so.
final class ProjectUpgradeTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectUpgradeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    /// A real 48 kHz / 24-bit PCM WAV of `frames` edit units at 25 fps.
    private func makeWAV(_ name: String, channels: Int, frames: Int, in folder: URL? = nil) -> String {
        let samples = frames * 1920
        let dataSize = samples * channels * 3
        var bytes = [UInt8]()
        func append(_ s: String) { bytes.append(contentsOf: s.utf8) }
        func u32(_ v: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        func u16(_ v: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); u32(36 + dataSize); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(channels); u32(48000)
        u32(48000 * channels * 3); u16(channels * 3); u16(24)
        append("data"); u32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        let url = (folder ?? dir).appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data(bytes))
        return url.path
    }

    /// A project exactly as 1.0.15 saved one: format 1, the WAV in the
    /// routing, no sound sources, one reel with picture and no sound.
    private func versionOneProjectWithRoutedWAV(frames: Int = 50, in folder: URL? = nil) throws -> DCPProject {
        let path = makeWAV("MIX_51.wav", channels: 6, frames: frames, in: folder)
        let probe = try XCTUnwrap(DCPWAVProbe.probe(URL(fileURLWithPath: path)))
        let routing = DCPAudioRouting().adding(sourceAt: path, channelCount: 6,
                                               profile: .smpte422, bitDepth: probe.bitsPerSample,
                                               sampleRateHz: probe.sampleRateHz,
                                               durationSeconds: probe.durationSeconds)
        let reel = DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 25, intrinsicDuration: frames, duration: frames))
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL", reels: [reel])
        composition.editRateNum = 25
        var project = DCPProject(title: "Film", compositions: [composition])
        project.profile = .smpte422
        project.audioRouting = routing
        project.formatVersion = 1
        return project
    }

    /// Writes `project` the way builds up to 1.2.0 did: no manifest.
    private func writeOld(_ project: DCPProject, named name: String = "Film") throws -> URL {
        let url = dir.appendingPathComponent("\(name).alphadcp")
        try DCPProjectArchive.write(project: project, embeddedTracks: [:], to: url)
        return url
    }

    private func ditto(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = args
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    private func projectJSON(in archive: URL) throws -> [String: Any] {
        let out = dir.appendingPathComponent("x-\(UUID().uuidString)")
        try ditto(["-x", "-k", archive.path, out.path])
        let data = try Data(contentsOf: out.appendingPathComponent(DCPProjectArchive.projectEntry))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The same archive with its project.json edited — a file some other
    /// build wrote.
    private func rewrite(_ archive: URL, _ change: (inout [String: Any]) -> Void) throws -> URL {
        let out = dir.appendingPathComponent("r-\(UUID().uuidString)")
        try ditto(["-x", "-k", archive.path, out.path])
        let entry = out.appendingPathComponent(DCPProjectArchive.projectEntry)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: entry)) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: entry)
        let rezipped = dir.appendingPathComponent("r-\(UUID().uuidString).alphadcp")
        try ditto(["-c", "-k", out.path, rezipped.path])
        return rezipped
    }

    private func save(_ loaded: DCPProjectArchive.Loaded, _ project: DCPProject? = nil, as name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try DCPProjectArchive.write(project: project ?? loaded.project, embeddedTracks: loaded.tracks, to: url,
                                    manifest: .saving(previous: loaded.manifest, by: "AlphaDCP 1.2.1"),
                                    preserved: loaded.preserved)
        return url
    }

    // MARK: 1 → 2: routed WAV sound

    func testAVersionOneRoutingWithWAVsBecomesASoundSourceInAssets() throws {
        let old = try versionOneProjectWithRoutedWAV()
        let loaded = try DCPProjectArchive.open(from: try writeOld(old))

        XCTAssertEqual(loaded.upgradedFrom, 1)
        XCTAssertEqual(loaded.project.formatVersion, DCPProject.currentFormatVersion)
        let sources = try XCTUnwrap(loaded.project.soundSources)
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources[0].durationSeconds, 2.0, accuracy: 0.001, "50 frames at 25 fps")
        XCTAssertEqual(loaded.project.audioRouting?.hasAssignedSources, false, "the files live in the source now")
        XCTAssertEqual(loaded.project.audioRouting?.soundfieldGroup, old.audioRouting?.soundfieldGroup,
                       "the layout stays: it is what the CPL states")
        XCTAssertEqual(loaded.notes.count, 1)
        XCTAssertTrue(loaded.notes[0].contains(sources[0].name), "the note names what to place")
        // Placed nowhere: which reels a mix belongs on is the operator's call.
        let reel = try XCTUnwrap(loaded.project.compositions.first?.reels.first)
        XCTAssertNil(reel.sound)
        XCTAssertNil(reel.soundSourceID)
    }

    func testAnUpgradeWithNothingToChangeSaysNothing() throws {
        var project = DCPProject(title: "Film")
        project.formatVersion = 1
        let loaded = try DCPProjectArchive.open(from: try writeOld(project))
        XCTAssertEqual(loaded.upgradedFrom, 1)
        XCTAssertEqual(loaded.project.formatVersion, DCPProject.currentFormatVersion)
        XCTAssertTrue(loaded.notes.isEmpty)
        XCTAssertTrue(loaded.project.soundSources?.isEmpty ?? true)
    }

    func testACurrentProjectIsNotUpgraded() throws {
        let url = dir.appendingPathComponent("Now.alphadcp")
        try DCPProjectArchive.write(project: DCPProject(title: "Now"), embeddedTracks: [:], to: url,
                                    manifest: .saving(previous: nil, by: "AlphaDCP 1.2.1"))
        let loaded = try DCPProjectArchive.open(from: url)
        XCTAssertNil(loaded.upgradedFrom)
        XCTAssertTrue(loaded.notes.isEmpty)
        XCTAssertEqual(loaded.manifest.createdWith, "AlphaDCP 1.2.1", "a new project was created by this build")
    }

    /// The protection the format bump buys: 1.0.15 and 1.2.0 refuse any number
    /// above 1 instead of opening the file and dropping what they cannot read.
    func testASavedUpgradeStatesTheNewFormatAndDoesNotUpgradeAgain() throws {
        let loaded = try DCPProjectArchive.open(from: try writeOld(try versionOneProjectWithRoutedWAV()))
        let saved = try save(loaded, as: "Saved.alphadcp")

        XCTAssertEqual(try projectJSON(in: saved)["formatVersion"] as? Int, DCPProject.currentFormatVersion)
        XCTAssertGreaterThan(DCPProject.currentFormatVersion, 1, "older builds only refuse a number above 1")
        let reopened = try DCPProjectArchive.open(from: saved)
        XCTAssertNil(reopened.upgradedFrom)
        XCTAssertEqual(reopened.project.soundSources?.count, 1, "the source is not added twice")
        XCTAssertNil(reopened.manifest.createdWith, "who made a pre-manifest project is unknown, not guessed")
        XCTAssertEqual(reopened.manifest.lastSavedWith, "AlphaDCP 1.2.1")
    }

    // MARK: What a newer build wrote

    func testFieldsFromANewerAlphaDCPSurviveASave() throws {
        let url = dir.appendingPathComponent("Future.alphadcp")
        try DCPProjectArchive.write(project: DCPProject(title: "Film"), embeddedTracks: [:], to: url)
        let future = try rewrite(url) { json in
            json["futureFeature"] = ["enabled": true, "level": 3]
            var packaging = json["packaging"] as? [String: Any] ?? [:]
            packaging["futureOption"] = "kept"
            json["packaging"] = packaging
        }
        let loaded = try DCPProjectArchive.open(from: future)
        XCTAssertEqual(loaded.preserved.entries.map(\.path), [["futureFeature"], ["packaging", "futureOption"]])

        let saved = try save(loaded, as: "Resaved.alphadcp")
        let json = try projectJSON(in: saved)
        XCTAssertEqual((json["futureFeature"] as? [String: Any])?["level"] as? Int, 3)
        XCTAssertEqual((json["packaging"] as? [String: Any])?["futureOption"] as? String, "kept")
        XCTAssertEqual(try DCPProjectArchive.read(from: saved).project, loaded.project,
                       "and this build's own fields are untouched")
    }

    func testAFieldTheOperatorClearedDoesNotComeBack() throws {
        var project = DCPProject(title: "Film")
        project.packaging.pictureBitRateMbps = 110
        let url = dir.appendingPathComponent("Rate.alphadcp")
        try DCPProjectArchive.write(project: project, embeddedTracks: [:], to: url)
        let loaded = try DCPProjectArchive.open(from: url)
        XCTAssertTrue(loaded.preserved.isEmpty, "every field in it is one this build knows")

        var edited = loaded.project
        edited.packaging.pictureBitRateMbps = nil
        let saved = try save(loaded, edited, as: "Cleared.alphadcp")
        XCTAssertNil(try DCPProjectArchive.read(from: saved).project.packaging.pictureBitRateMbps)
    }

    func testAFormatFromTheFutureIsRefusedBeforeDecoding() throws {
        let url = dir.appendingPathComponent("Next.alphadcp")
        try DCPProjectArchive.write(project: DCPProject(title: "Next"), embeddedTracks: [:], to: url)
        let future = try rewrite(url) { json in
            json["formatVersion"] = DCPProject.currentFormatVersion + 1
            json["compositions"] = "not something this build can decode"
        }
        XCTAssertThrowsError(try DCPProjectArchive.open(from: future)) { error in
            guard case DCPProjectArchive.ArchiveError.unsupportedFormatVersion = error else {
                return XCTFail("expected 'saved by a newer version', got \(error)")
            }
        }
    }

    // MARK: Keeping the original

    func testTheOriginalIsKeptBesideItAndNeverReplaced() throws {
        let url = try writeOld(try versionOneProjectWithRoutedWAV(), named: "ExampleFilm")
        let original = try Data(contentsOf: url)
        let backup = try DCPProjectArchive.keepOriginal(of: url, label: "before AlphaDCP 1.2.1")
        XCTAssertEqual(backup.lastPathComponent, "ExampleFilm (before AlphaDCP 1.2.1).alphadcp")
        XCTAssertEqual(try Data(contentsOf: backup), original)

        // Upgrading the same file again must not replace the first copy.
        try Data("changed".utf8).write(to: url)
        XCTAssertEqual(try DCPProjectArchive.keepOriginal(of: url, label: "before AlphaDCP 1.2.1"), backup)
        XCTAssertEqual(try Data(contentsOf: backup), original)
    }

    // MARK: For a check by hand

    /// Writes a project exactly as 1.0.15 saved one — a 10-second silent 5.1
    /// WAV routed into the package sound, one reel — into the folder named by
    /// ALPHADCP_WRITE_V1_FIXTURE, for opening in the app.
    func testWriteAVersionOneProjectForACheckByHand() throws {
        guard let folder = ProcessInfo.processInfo.environment["ALPHADCP_WRITE_V1_FIXTURE"] else {
            throw XCTSkip("set ALPHADCP_WRITE_V1_FIXTURE to a folder to write the project into")
        }
        let out = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var project = try versionOneProjectWithRoutedWAV(frames: 250, in: out)
        project.title = "Routed WAV from AlphaDCP 1.0"
        try DCPProjectArchive.write(project: project, embeddedTracks: [:],
                                    to: out.appendingPathComponent("Routed WAV from AlphaDCP 1.0.alphadcp"))
    }

    // MARK: Real projects

    /// Projects saved by earlier builds, when ALPHADCP_REAL_PROJECTS names a
    /// folder of them. Works on copies; the files in that folder are never
    /// written.
    func testRealProjectsUpgradeWithoutLosingAnything() throws {
        guard let folder = ProcessInfo.processInfo.environment["ALPHADCP_REAL_PROJECTS"] else {
            throw XCTSkip("set ALPHADCP_REAL_PROJECTS to a folder of .alphadcp files")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".alphadcp") }
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let copy = dir.appendingPathComponent(name)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: folder).appendingPathComponent(name), to: copy)
            let before = try projectJSON(in: copy)
            let loaded = try DCPProjectArchive.open(from: copy)
            let saved = try save(loaded, as: "resaved-\(name)")
            let after = try projectJSON(in: saved)
            XCTAssertEqual(Set(before.keys).subtracting(after.keys), [], "\(name): a key was lost")
            XCTAssertEqual(try DCPProjectArchive.read(from: saved).project, loaded.project, name)
            print("REAL \(name): from=\(loaded.upgradedFrom.map { "\($0)" } ?? "-") notes=\(loaded.notes.count) preserved=\(loaded.preserved.entries.count) tracks=\(loaded.tracks.count)")
        }
    }
}
