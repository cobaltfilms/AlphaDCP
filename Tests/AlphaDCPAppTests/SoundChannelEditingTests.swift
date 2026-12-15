import XCTest
import AlphaSubCore
import AlphaDCPKit
@testable import AlphaDCPApp

/// Where a sound asset's channels are edited (GitHub issue
/// cobaltfilms/AlphaDCP#18): the one Import Audio editor, reached from the
/// Bin's right-click and the Inspect panel, for the kinds of asset it can
/// change.
@MainActor
final class SoundChannelEditingTests: XCTestCase {

    private var model: AlphaDCPModel!

    override func tearDown() async throws {
        model = nil
    }

    func testEditAudioChannelsIsOfferedOnlyWhereItApplies() throws {
        model = AlphaDCPModel()
        model.createProject(title: "Channels", profile: .smpte422, fps: 25)
        let store = try XCTUnwrap(model.store)
        let source = store.addSoundSource(DCPSoundSource(name: "Mix — 5.1", routing: DCPAudioRouting(),
                                                         durationSeconds: 10))
        let wav = store.addPoolAsset(DCPPoolAsset(name: "mix", kind: .sound, path: "/nowhere/mix.wav"))
        let track = store.addPoolAsset(DCPPoolAsset(name: "track", kind: .sound, path: "/nowhere/sound.mxf"))
        let picture = store.addPoolAsset(DCPPoolAsset(name: "picture", kind: .picture, path: "/nowhere/picture.mxf"))

        let forSource = SoundChannelEditing.forBinItem(source, in: store)
        XCTAssertEqual(forSource, .editSource(source))
        XCTAssertTrue(forSource.isEnabled)

        XCTAssertEqual(SoundChannelEditing.forBinItem(wav, in: store), .importWAV(wav))
        XCTAssertTrue(SoundChannelEditing.forBinItem(wav, in: store).isEnabled)

        let forTrack = SoundChannelEditing.forBinItem(track, in: store)
        XCTAssertEqual(forTrack, .wrappedTrackFile)
        XCTAssertFalse(forTrack.isEnabled, "a wrapped track file is not re-channelled")

        XCTAssertEqual(SoundChannelEditing.forBinItem(picture, in: store), .notSound)
        XCTAssertEqual(SoundChannelEditing.forBinItem(UUID(), in: store), .notSound)
    }

    /// The Bin's menus and the Inspect panel all go through
    /// `editChannels(of:)`: what each kind of row opens.
    func testEditAudioChannelsOpensTheOneEditorOnWhatTheRowIs() throws {
        model = AlphaDCPModel()
        model.createProject(title: "Channels", profile: .smpte422, fps: 25)
        let store = try XCTUnwrap(model.store)
        let source = store.addSoundSource(DCPSoundSource(name: "Mix — 5.1", routing: DCPAudioRouting(),
                                                         durationSeconds: 10))
        let wav = store.addPoolAsset(DCPPoolAsset(name: "mix", kind: .sound, path: "/nowhere/mix.wav"))
        let track = store.addPoolAsset(DCPPoolAsset(name: "track", kind: .sound, path: "/nowhere/sound.mxf"))

        XCTAssertEqual(model.editChannels(of: source), .editSource(source))
        XCTAssertTrue(model.showingAudioImport)
        XCTAssertEqual(model.editingSoundSourceID, source, "reopened on the source, which keeps its id")
        model.cancelAudioImport()
        XCTAssertFalse(model.showingAudioImport)

        XCTAssertEqual(model.editChannels(of: wav), .importWAV(wav))
        XCTAssertTrue(model.showingAudioImport)
        XCTAssertNil(model.editingSoundSourceID)
        XCTAssertEqual(model.pendingAudioSource?.path, "/nowhere/mix.wav", "the same sheet, opened with the file")
        model.cancelAudioImport()

        XCTAssertEqual(model.editChannels(of: track), .wrappedTrackFile)
        XCTAssertFalse(model.showingAudioImport, "a wrapped track file opens nothing")
    }
}
