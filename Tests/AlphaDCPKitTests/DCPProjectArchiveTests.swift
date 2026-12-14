import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// Round-trip tests for the `.alphadcp` archive. Everything happens in a
/// per-test temp directory removed on teardown, mirroring how
/// `ProjectArchive` itself stages through `FileManager.temporaryDirectory`.
final class DCPProjectArchiveTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcpkit-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var archiveURL: URL {
        tempDir.appendingPathComponent("test.\(DCPProjectArchive.fileExtension)")
    }

    // MARK: Fixtures

    private func makeTrack(name: String = "FR", cues: [String] = ["Bonjour", "le monde"]) -> Track {
        let subtitles = cues.enumerated().map { index, text in
            Subtitle(
                startTime: Timecode(totalFrames: Int64(index * 48), frameRate: .fps24),
                endTime: Timecode(totalFrames: Int64(index * 48 + 24), frameRate: .fps24),
                textBlocks: [TextBlock(segments: [TextSegment(text: text)])])
        }
        var track = Track(name: name, language: "fr-FR", subtitles: subtitles, frameRate: .fps24)
        track.metadata["some_format_key"] = "preserved"
        return track
    }

    private func embeddedSource(name: String = "FR embedded",
                                style: DCPSubtitleStyle = .init()) -> DCPSubtitleSource {
        let id = UUID()
        return DCPSubtitleSource(
            id: id,
            name: name,
            language: "fr-FR",
            origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
            style: style,
            cachedCueCount: 2)
    }

    /// A project exercising the model's breadth: naming, packaging, markers,
    /// overrides, bookmarks, and one source of each origin kind.
    private func makeProject(embedded: DCPSubtitleSource) -> DCPProject {
        var project = DCPProject(title: "Test Feature", standard: .smpte)
        project.subtitleSources = [
            embedded,
            DCPSubtitleSource(name: "EN file",
                              language: "en",
                              origin: .file(path: "/tmp/en.srt", format: "srt")),
            DCPSubtitleSource(name: "DE passthrough",
                              language: "de",
                              origin: .mxf(path: "/tmp/de.mxf")),
        ]
        project.naming.filmTitle = "TestFeature"
        project.packaging.encrypt = true
        project.cplMetadata.contentTitleText = "Test Feature"
        project.markers = [DCPMarkerSet(
            compositionID: UUID(), reelIndex: 0,
            markers: [DCPMarker(label: .ffoc, offsetEditUnits: 1)])]
        project.cplNameOverrides = [UUID(): "Custom_CPL"]
        project.bookmarks = ["/tmp/en.srt": Data([0x01, 0x02])]
        return project
    }

    // MARK: ditto helpers (for inspecting / hand-editing archives)

    private func extract(_ url: URL) throws -> URL {
        let out = tempDir.appendingPathComponent("extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try runDitto(["-x", "-k", url.path, out.path])
        return out
    }

    private func rezip(_ dir: URL, to url: URL) throws {
        try runDitto(["-c", "-k", "--sequesterRsrc", dir.path, url.path])
    }

    private func runDitto(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = args
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    private func entries(in dir: URL) throws -> [String] {
        // enumerator(atPath:) yields paths relative to `dir`, sidestepping the
        // /var vs /private/var symlink mismatch that breaks URL prefix math.
        let enumerator = FileManager.default.enumerator(atPath: dir.path)!
        var result: [String] = []
        for case let rel as String in enumerator {
            let values = try URL(fileURLWithPath: rel, relativeTo: dir)
                .resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            result.append(rel)
        }
        return result.sorted()
    }

    // MARK: Round trips

    func testWriteReadRoundTripsProject() throws {
        let source = embeddedSource()
        let project = makeProject(embedded: source)

        try DCPProjectArchive.write(project: project,
                                    embeddedTracks: [source.id: makeTrack()],
                                    to: archiveURL)
        let (readBack, _) = try DCPProjectArchive.read(from: archiveURL)

        XCTAssertEqual(readBack, project)
    }

    func testEmbeddedTracksRoundTripWithSubtitlesIntact() throws {
        let source = embeddedSource()
        let project = makeProject(embedded: source)
        let track = makeTrack()

        try DCPProjectArchive.write(project: project,
                                    embeddedTracks: [source.id: track],
                                    to: archiveURL)
        let (_, tracks) = try DCPProjectArchive.read(from: archiveURL)

        let readTrack = try XCTUnwrap(tracks[source.id])
        XCTAssertEqual(tracks.count, 1, "only the embedded source produces a track")
        XCTAssertEqual(readTrack.id, track.id)
        XCTAssertEqual(readTrack.name, track.name)
        XCTAssertEqual(readTrack.language, track.language)
        XCTAssertEqual(readTrack.metadata, track.metadata)
        XCTAssertEqual(readTrack.frameRate, track.frameRate)
        XCTAssertEqual(readTrack.subtitles, track.subtitles)
    }

    func testExternalSourcesAreNotEmbedded() throws {
        let source = embeddedSource()
        let project = makeProject(embedded: source)

        try DCPProjectArchive.write(project: project,
                                    embeddedTracks: [source.id: makeTrack()],
                                    to: archiveURL)

        // Exactly two entries: the project and the one embedded track. The
        // .file and .mxf sources contribute nothing.
        let extracted = try extract(archiveURL)
        XCTAssertEqual(try entries(in: extracted),
                       ["project.json", "subtitles/\(source.id.uuidString).json"])

        // And no tracks come back for them either.
        let (_, tracks) = try DCPProjectArchive.read(from: archiveURL)
        XCTAssertEqual(Set(tracks.keys), [source.id])
    }

    func testProjectWithNoEmbeddedSourcesRoundTrips() throws {
        var project = DCPProject(title: "External only")
        project.subtitleSources = [
            DCPSubtitleSource(name: "EN file",
                              origin: .file(path: "/tmp/en.srt", format: "srt")),
            DCPSubtitleSource(name: "DE passthrough",
                              origin: .mxf(path: "/tmp/de.mxf")),
        ]

        try DCPProjectArchive.write(project: project, embeddedTracks: [:], to: archiveURL)
        let (readBack, tracks) = try DCPProjectArchive.read(from: archiveURL)

        XCTAssertEqual(readBack, project)
        XCTAssertTrue(tracks.isEmpty)

        let extracted = try extract(archiveURL)
        XCTAssertEqual(try entries(in: extracted), ["project.json"])
    }

    func testStyleSurvivesByteForByte() throws {
        // The whole point of DCPSubtitleStyle storing raw strings: "1.50" must
        // not collapse to "1.5", and the hex must not be touched.
        var style = DCPSubtitleStyle()
        style.effectSize = 1.5                  // sheet canonical form: "1.50"
        style[DCPSubtitleStyle.Key.color] = "FFF2F2F2"
        let source = embeddedSource(style: style)
        let project = makeProject(embedded: source)

        try DCPProjectArchive.write(project: project,
                                    embeddedTracks: [source.id: makeTrack()],
                                    to: archiveURL)
        let (readBack, _) = try DCPProjectArchive.read(from: archiveURL)

        let readStyle = readBack.subtitleSource(source.id)?.style
        XCTAssertEqual(readStyle?[DCPSubtitleStyle.Key.effectSize], "1.50")
        XCTAssertEqual(readStyle?[DCPSubtitleStyle.Key.color], "FFF2F2F2")
        XCTAssertEqual(readBack, project)
    }

    // MARK: Failure modes

    func testNewerFormatVersionThrows() throws {
        try DCPProjectArchive.write(project: DCPProject(title: "v-test"),
                                    embeddedTracks: [:],
                                    to: archiveURL)

        // Rewrite project.json with a formatVersion from the future and rezip.
        let extracted = try extract(archiveURL)
        let projectURL = extracted.appendingPathComponent("project.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: projectURL)) as! [String: Any]
        json["formatVersion"] = DCPProject.currentFormatVersion + 1
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            .write(to: projectURL)

        let bumped = tempDir.appendingPathComponent("bumped.alphadcp")
        try rezip(extracted, to: bumped)

        XCTAssertThrowsError(try DCPProjectArchive.read(from: bumped)) { error in
            guard case DCPProjectArchive.ArchiveError.unsupportedFormatVersion(
                let found, let supported) = error else {
                return XCTFail("expected unsupportedFormatVersion, got \(error)")
            }
            XCTAssertEqual(found, DCPProject.currentFormatVersion + 1)
            XCTAssertEqual(supported, DCPProject.currentFormatVersion)
        }
    }

    func testCorruptFileThrows() throws {
        try Data("this is not a zip archive".utf8).write(to: archiveURL)
        XCTAssertThrowsError(try DCPProjectArchive.read(from: archiveURL))
    }

    func testZipWithoutProjectEntryThrows() throws {
        let dir = tempDir.appendingPathComponent("no-project", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("something-else.json"))
        try rezip(dir, to: archiveURL)
        XCTAssertThrowsError(try DCPProjectArchive.read(from: archiveURL))
    }

    func testWriteThrowsWhenEmbeddedTrackDataIsMissing() throws {
        var project = DCPProject(title: "missing data")
        let source = embeddedSource()
        project.subtitleSources = [source]

        XCTAssertThrowsError(try DCPProjectArchive.write(
            project: project, embeddedTracks: [:], to: archiveURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL.path),
                       "a failed write must not leave a half-written archive")
    }
}
