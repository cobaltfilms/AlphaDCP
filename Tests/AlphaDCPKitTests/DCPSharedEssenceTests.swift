import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A package is written with ONE picture and ONE sound, the first CPL's, and
/// one CPL per composition over them. A CPL built on other essence was
/// written all the same — with the first CPL's, or with none when the first
/// CPL was empty. Until the writer can give each CPL its own, such a CPL is
/// refused before anything is written.
final class DCPSharedEssenceTests: XCTestCase {

    private func ref(_ kind: DCPAssetKind, id: UUID = UUID(), source: UUID? = nil,
                     entry: Int = 0, duration: Int = 240) -> DCPAssetRef {
        var ref = DCPAssetRef(kind: kind, editRateNum: 24, editRateDen: 1,
                              intrinsicDuration: 480, entryPoint: entry, duration: duration)
        ref.uuid = id
        ref.sourceTrackID = source
        return ref
    }

    private func reel(picture: DCPAssetRef? = nil, sound: DCPAssetRef? = nil,
                      subtitle: DCPAssetRef? = nil) -> DCPReel {
        var reel = DCPReel(uuid: UUID())
        reel.picture = picture; reel.sound = sound; reel.subtitle = subtitle
        return reel
    }

    private func composition(_ title: String, _ reels: [DCPReel], rate: Int = 24) -> DCPComposition {
        DCPComposition(uuid: UUID(), standard: .smpte, title: title,
                       editRateNum: rate, editRateDen: 1, reels: reels)
    }

    private func project(_ compositions: [DCPComposition],
                         pictures: [DCPPictureSource] = [],
                         sounds: [DCPSoundSource] = []) -> DCPProject {
        DCPProject(title: "Project", compositions: compositions,
                   soundSources: sounds, pictureSources: pictures)
    }

    private func video(_ path: String, name: String = "Video",
                       rate: DCPPictureSource.RateHandling = .conform) -> DCPPictureSource {
        DCPPictureSource(name: name, path: path, sourceWidth: 1920, sourceHeight: 1080,
                         sourceFrameRate: 24, durationSeconds: 20,
                         container: .k2, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                         rateHandling: rate, crop: nil)
    }

    private func mix(_ path: String, name: String = "Mix") -> DCPSoundSource {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne, assignments: [
            1: DCPChannelAssignment(sourcePath: path, channelInFile: 1, sourceDurationSeconds: 20),
            2: DCPChannelAssignment(sourcePath: path, channelInFile: 2, sourceDurationSeconds: 20),
        ])
        return DCPSoundSource(name: name, routing: routing, durationSeconds: 20)
    }

    private func difference(_ composition: DCPComposition, _ first: DCPComposition,
                            in project: DCPProject? = nil) -> DCPSharedEssence.Difference? {
        DCPSharedEssence.difference(between: composition, and: first,
                                    project: project ?? self.project([first, composition]))
    }

    /// What Duplicate CPL makes: the same slots under fresh reel ids, and then
    /// another subtitle — one film in two versions.
    func testACopyWithAnotherSubtitleSharesTheEssence() {
        let picture = ref(.picture), sound = ref(.sound)
        let first = composition("Film FR", [reel(picture: picture, sound: sound,
                                                 subtitle: ref(.subtitle))])
        let copy = composition("Film EN", [reel(picture: picture, sound: sound,
                                                subtitle: ref(.subtitle))])
        let project = project([first, copy])
        XCTAssertTrue(DCPSharedEssence.sharesEssence(copy, with: first, project: project))
        XCTAssertTrue(DCPSharedEssence.mismatches(in: [first, copy], against: first,
                                                  project: project).isEmpty)
    }

    func testAnotherPictureIsFoundAndBothCPLsAreNamed() throws {
        let sound = ref(.sound)
        let first = composition("Feature", [reel(picture: ref(.picture), sound: sound)])
        let other = composition("Trailer", [reel(picture: ref(.picture), sound: sound)])
        let found = DCPSharedEssence.mismatches(in: [first, other], against: first,
                                                project: project([first, other]))
        XCTAssertEqual(found.map(\.compositionID), [other.uuid])
        XCTAssertEqual(found.first?.difference, .essence(reel: 0, kind: .picture))
        let message = try XCTUnwrap(found.first?.message)
        XCTAssertTrue(message.contains("Trailer"), message)
        XCTAssertTrue(message.contains("Feature"), message)
        // What differs, and the way out.
        XCTAssertTrue(message.contains("On reel 1, its picture is not the first CPL's."), message)
        XCTAssertTrue(message.contains("a project of its own"), message)
    }

    func testAnotherSoundIsFound() {
        let picture = ref(.picture)
        let first = composition("Film 5.1", [reel(picture: picture, sound: ref(.sound))])
        let other = composition("Film 7.1", [reel(picture: picture, sound: ref(.sound))])
        XCTAssertEqual(difference(other, first), .essence(reel: 0, kind: .sound))
    }

    /// The case run in the app: an empty "CPL 1" left unticked, and the film
    /// in the second CPL. The package came out with no picture and no sound.
    func testAnEmptyFirstCPLDoesNotCarryTheSecond() {
        let first = composition("CPL 1", [reel()])
        let film = composition("Film", [reel(picture: ref(.picture), sound: ref(.sound))])
        // Only the film is exported; the essence is still the first CPL's.
        let found = DCPSharedEssence.mismatches(in: [film], against: first,
                                                project: project([first, film]))
        XCTAssertEqual(found.map(\.compositionID), [film.uuid])
    }

    func testAnotherReelCountIsFoundAndSaid() throws {
        let picture = ref(.picture), sound = ref(.sound)
        let first = composition("Film", [reel(picture: picture, sound: sound)])
        let cut = composition("Film, two reels", [
            reel(picture: ref(.picture, id: picture.uuid, duration: 120),
                 sound: ref(.sound, id: sound.uuid, duration: 120)),
            reel(picture: ref(.picture, id: picture.uuid, entry: 120, duration: 120),
                 sound: ref(.sound, id: sound.uuid, entry: 120, duration: 120)),
        ])
        XCTAssertEqual(difference(cut, first), .reelCount(own: 2, first: 1))
        let message = try XCTUnwrap(DCPSharedEssence.mismatches(
            in: [cut], against: first, project: project([first, cut])).first?.message)
        XCTAssertTrue(message.contains("another number of reels: 2, where the first CPL has 1"), message)
    }

    /// The same sound slid by two frames in one CPL only: the package would
    /// carry the first CPL's entry point under both.
    func testAnotherStartOfTheSameFileIsFoundAndSaid() throws {
        let picture = ref(.picture), sound = ref(.sound)
        let first = composition("Film", [reel(picture: picture, sound: sound)])
        let slipped = composition("Film, sound slipped", [
            reel(picture: picture, sound: ref(.sound, id: sound.uuid, entry: 2)),
        ])
        XCTAssertEqual(difference(slipped, first), .start(reel: 0, kind: .sound, own: 2, first: 0))
        let message = try XCTUnwrap(DCPSharedEssence.mismatches(
            in: [slipped], against: first, project: project([first, slipped])).first?.message)
        XCTAssertTrue(message.contains("its sound starts at frame 2, and the first CPL's at frame 0"), message)
    }

    /// A mix one frame shorter than the picture: the CPL filled picture first
    /// has 1000 / 999, the one filled sound first 999 / 999. It is a real
    /// difference of one frame, and the message has to say that it is one.
    func testAnotherLengthIsFoundAndSaidInFrames() throws {
        let picture = ref(.picture, duration: 1000), sound = ref(.sound, duration: 999)
        let first = composition("Film FR", [reel(picture: picture, sound: sound)])
        let other = composition("Film EN", [
            reel(picture: ref(.picture, id: picture.uuid, duration: 999), sound: sound),
        ])
        XCTAssertEqual(difference(other, first),
                       .length(reel: 0, kind: .picture, own: 999, first: 1000))
        let message = try XCTUnwrap(DCPSharedEssence.mismatches(
            in: [other], against: first, project: project([first, other])).first?.message)
        XCTAssertTrue(message.contains("its picture has another length, in frames: 999, where the first CPL's has 1000"),
                      message)
    }

    /// A linked video placed a second time gets a slot id of its own and is
    /// the same picture: the source it names is what counts.
    func testALinkedSourcePlacedAgainIsTheSameEssence() {
        let video = UUID(), mix = UUID()
        let first = composition("Film FR", [reel(picture: ref(.picture, source: video),
                                                 sound: ref(.sound, source: mix))])
        let again = composition("Film EN", [reel(picture: ref(.picture, source: video),
                                                 sound: ref(.sound, source: mix))])
        XCTAssertNil(difference(again, first))

        let otherVideo = composition("Other", [reel(picture: ref(.picture, source: UUID()),
                                                    sound: ref(.sound, source: mix))])
        XCTAssertEqual(difference(otherVideo, first), .essence(reel: 0, kind: .picture))
    }

    /// Every import makes a new source. A second CPL filled by hand with the
    /// same video and the same mix names two sources of each, alike in all
    /// but id and name — the same essence, and the export was right.
    func testTheSameFileLinkedTwiceIsTheSameEssence() {
        let videoA = video("/media/film.mov"), videoB = video("/media/film.mov", name: "film 2")
        let mixA = mix("/media/mix.wav"), mixB = mix("/media/mix.wav", name: "mix 2")
        XCTAssertNotEqual(videoA.id, videoB.id)
        let first = composition("Film FR", [reel(picture: ref(.picture, source: videoA.id),
                                                 sound: ref(.sound, source: mixA.id))])
        let second = composition("Film EN", [reel(picture: ref(.picture, source: videoB.id),
                                                  sound: ref(.sound, source: mixB.id))])
        let project = project([first, second], pictures: [videoA, videoB], sounds: [mixA, mixB])
        XCTAssertNil(difference(second, first, in: project))
    }

    /// The same file linked twice with other settings is not the same
    /// picture: one conformed, one resampled, come out as two track files.
    func testTheSameFileLinkedTwiceWithOtherSettingsIsNot() {
        let videoA = video("/media/film.mov"), videoB = video("/media/film.mov", rate: .resample)
        let mixA = mix("/media/mix.wav"), mixB = mix("/media/other-mix.wav")
        let first = composition("Film FR", [reel(picture: ref(.picture, source: videoA.id),
                                                 sound: ref(.sound, source: mixA.id))])
        let resampled = composition("Film EN", [reel(picture: ref(.picture, source: videoB.id),
                                                     sound: ref(.sound, source: mixA.id))])
        let otherMix = composition("Film DE", [reel(picture: ref(.picture, source: videoA.id),
                                                    sound: ref(.sound, source: mixB.id))])
        let project = project([first, resampled, otherMix],
                              pictures: [videoA, videoB], sounds: [mixA, mixB])
        XCTAssertEqual(difference(resampled, first, in: project), .essence(reel: 0, kind: .picture))
        XCTAssertEqual(difference(otherMix, first, in: project), .essence(reel: 0, kind: .sound))
    }

    /// An asset the pool holds no id for is given a new one each time it is
    /// dragged onto a reel: the same file under two ids is still one essence.
    func testTheSameFilePlacedTwiceUnderTwoIdsIsTheSameEssence() {
        func placed(_ kind: DCPAssetKind, _ path: String) -> DCPAssetRef {
            var slot = ref(kind)
            slot.filePath = path
            return slot
        }
        let first = composition("Film FR", [reel(picture: placed(.picture, "/media/pic.mxf"),
                                                 sound: placed(.sound, "/media/snd.mxf"))])
        let again = composition("Film EN", [reel(picture: placed(.picture, "/media/./pic.mxf"),
                                                 sound: placed(.sound, "/media/snd.mxf"))])
        XCTAssertNil(difference(again, first))

        let otherFile = composition("Other", [reel(picture: placed(.picture, "/media/pic2.mxf"),
                                                   sound: placed(.sound, "/media/snd.mxf"))])
        XCTAssertEqual(difference(otherFile, first), .essence(reel: 0, kind: .picture))
    }

    /// The same reels at another rate are not the same film.
    func testAnotherEditRateOverTheSameEssenceIsFound() {
        let picture = ref(.picture), sound = ref(.sound)
        let first = composition("Film 24", [reel(picture: picture, sound: sound)])
        let other = composition("Film 25", [reel(picture: picture, sound: sound)], rate: 25)
        XCTAssertEqual(difference(other, first), .editRate(own: "25/1", first: "24/1"))
    }

    /// A subtitle-only project has no essence in any CPL: nothing to differ,
    /// and its rates stay the planner's to warn about.
    func testCPLsWithNoEssenceAtAllShareIt() {
        let first = composition("FR", [reel(subtitle: ref(.subtitle))])
        let second = composition("EN", [reel(subtitle: ref(.subtitle))])
        let other = composition("EN 25", [reel(subtitle: ref(.subtitle))], rate: 25)
        XCTAssertNil(difference(second, first))
        XCTAssertNil(difference(other, first))
    }

    /// It is a rule of the export, not a finding on the project: a package
    /// imported for checking may hold two films and be valid, and the
    /// findings bar must not call it an error.
    func testThePlannerDoesNotCallAProjectOfTwoFilmsAnError() {
        let first = composition("Feature", [reel(picture: ref(.picture), sound: ref(.sound))])
        let other = composition("Trailer", [reel(picture: ref(.picture), sound: ref(.sound))])
        let result = DCPExportPlanner.plan(project: project([first, other]), tracks: [:],
                                           packageName: "PKG")
        guard case .success(let plan) = result else { return XCTFail("the plan is built: \(result)") }
        XCTAssertFalse(plan.refusals.contains { $0.contains("Trailer") }, "\(plan.refusals)")
    }
}
