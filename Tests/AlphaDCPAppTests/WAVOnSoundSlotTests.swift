import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// A WAV put on a reel's sound slot: Import Audio opens with it, and after
/// Import the sound is ONE asset in the Bin, placed on that reel — and on no
/// other. It used to become a project-wide routing that the export wrote into
/// every reel without sound, so the opening's stems landed on reel 2 as well.
@MainActor
final class WAVOnSoundSlotTests: XCTestCase {

    /// `AlphaDCPDocument` holds its model `unowned`, so the test keeps it.
    private var model: AlphaDCPModel!
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WAVOnSoundSlotTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        model = nil
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    /// Two reels of two frames each at 25 fps.
    private func makeDocument() -> AlphaDCPDocument {
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpte422, fps: 25)
        let document = model.document!
        let reels = (0..<2).map { _ in
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 25,
                                         intrinsicDuration: 2, duration: 2))
        }
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL", reels: reels)
        composition.editRateNum = 25
        document.dcpCompositions = [composition]
        return document
    }

    /// A real 48 kHz / 24-bit PCM WAV: a tenth of a second of silence.
    private func makeWAV(_ name: String, channels: Int) -> URL {
        let url = tempDir.appendingPathComponent(name)
        let dataSize = 4800 * channels * 3
        var bytes = [UInt8]()
        func append(_ string: String) { bytes.append(contentsOf: string.utf8) }
        func appendU32(_ value: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) }) }
        func appendU16(_ value: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); appendU32(36 + dataSize); append("WAVE")
        append("fmt "); appendU32(16)
        appendU16(1); appendU16(channels); appendU32(48000)
        appendU32(48000 * channels * 3); appendU16(channels * 3); appendU16(24)
        append("data"); appendU32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        FileManager.default.createFile(atPath: url.path, contents: Data(bytes))
        return url
    }

    private func addWAV(_ document: AlphaDCPDocument, _ name: String, channels: Int) throws -> DCPPoolAsset {
        let asset = try DCPAssetImporter.importAsset(at: makeWAV(name, channels: channels))
        document.store.addPoolAsset(asset)
        return asset
    }

    func testAWAVOnASoundSlotOpensImportAudioForThatReelOnly() throws {
        let document = makeDocument()
        let wav = try addWAV(document, "ExampleFilm_R709.wav", channels: 6)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        XCTAssertFalse(editor.assignPoolAsset(reelIndex: 1, kind: .sound, assetID: wav.id),
                       "a WAV is not placed as it is — it becomes an asset through Import Audio")
        XCTAssertTrue(model.showingAudioImport)
        XCTAssertEqual(model.pendingAudioSource?.path, wav.path)
        XCTAssertEqual(model.pendingSoundTarget,
                       ReelPlacementTarget(compositionID: document.dcpCompositions[0].uuid, reelIndex: 1))
        XCTAssertEqual(document.audioRouting?.soundfieldGroup, .fiveOne)
        XCTAssertTrue(document.dcpCompositions[0].reels.allSatisfy { $0.sound == nil },
                      "nothing is on any reel until Import")
    }

    func testCancelTakesTheSuggestionBack() throws {
        let document = makeDocument()
        let wav = try addWAV(document, "mix.wav", channels: 2)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.assignPoolAsset(reelIndex: 0, kind: .sound, assetID: wav.id)

        model.cancelAudioImport()

        XCTAssertNil(document.audioRouting, "the project had no routing, and has none again")
        XCTAssertFalse(model.showingAudioImport)
        XCTAssertNil(model.pendingAudioSource)
        XCTAssertNil(model.pendingSoundTarget)
    }

    /// The whole point: the import is ONE sound source — linked, not
    /// converted — on the reel it was dropped on, and reel 1 left alone.
    func testImportLinksOneSoundSourceOntoThatReelOnly() throws {
        let document = makeDocument()
        let wav = try addWAV(document, "ExampleFilm_R709.wav", channels: 6)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.assignPoolAsset(reelIndex: 1, kind: .sound, assetID: wav.id)

        model.importRoutedSound(try XCTUnwrap(document.audioRouting))

        let sources = document.store.project.soundSources ?? []
        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.name, "ExampleFilm_R709 — 5.1")
        let reels = document.dcpCompositions[0].reels
        XCTAssertNil(reels[0].sound, "reel 1 is left alone")
        XCTAssertEqual(reels[1].soundSourceID, sources.first?.id)
        XCTAssertNil(reels[1].sound?.filePath, "linked, not converted — that happens at export")
        XCTAssertFalse(model.showingAudioImport)
        XCTAssertEqual(document.audioRouting?.hasAssignedSources, false,
                       "the project keeps the layout; the files live in the source")
        XCTAssertFalse(document.store.project.assetPool.assets.contains { $0.path.hasSuffix(".mxf") },
                       "no track file was made at import")
    }

    /// Reached from the reel editor: a source already in the project, onto
    /// one reel.
    func testASoundSourceGoesOnTheReelItIsAssignedTo() throws {
        let document = makeDocument()
        let wav = try addWAV(document, "mix.wav", channels: 2)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.assignPoolAsset(reelIndex: 0, kind: .sound, assetID: wav.id)
        model.importRoutedSound(try XCTUnwrap(document.audioRouting))
        let id = try XCTUnwrap(document.store.project.soundSources?.first?.id)

        editor.assignSoundSource(reelIndex: 1, sourceID: id)

        XCTAssertEqual(document.dcpCompositions[0].reels.map(\.soundSourceID), [id, id],
                       "placed twice because it was put there twice — never on its own")
    }

    /// Import Video from reel 2's picture slot: the picture AND the video's own
    /// sound come in as linked sources, both on reel 2 and nowhere else, and
    /// nothing is encoded.
    func testImportVideoFromAPictureSlotPlacesPictureAndSoundOnThatReel() throws {
        let document = makeDocument()
        let movie = makeWAV("stand-in.wav", channels: 2)        // any file; nothing is read at import
        let cpl = document.dcpCompositions[0].uuid
        model.createPictureFromVideo(source: movie, placingOn: ReelPlacementTarget(compositionID: cpl, reelIndex: 1))
        var routing = DCPAudioRouting(soundfieldGroup: .stereo, useMCA: false)
        for key in [1, 2] {
            var assignment = DCPChannelAssignment(sourcePath: movie.path, channelInFile: key)
            assignment.sourceChannelCount = 2
            assignment.sourceDurationSeconds = 0.1
            routing.assignments[key] = assignment
        }
        let picture = DCPPictureSource(name: "Film", path: movie.path, sourceWidth: 1920, sourceHeight: 1080,
                                       sourceFrameRate: 25, durationSeconds: 0.1,
                                       container: .k2, aspect: .flat, colorSpace: .rec709,
                                       adaptation: .bradford, rateHandling: .conform, crop: nil)

        model.importVideo(VideoImport(picture: picture, sound: routing))

        let reels = document.dcpCompositions[0].reels
        XCTAssertEqual(reels[1].pictureSourceID, picture.id)
        XCTAssertNotNil(reels[1].soundSourceID)
        XCTAssertNil(reels[0].pictureSourceID, "reel 1 is left alone")
        XCTAssertNil(reels[0].sound)
        XCTAssertEqual(document.store.project.soundSources?.count, 1)
        XCTAssertNil(reels[1].picture?.filePath, "nothing is encoded at import")
        XCTAssertFalse(model.showingVideoToDCP)
    }
}
