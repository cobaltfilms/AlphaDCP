import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Conform keeps every frame of a video and plays them at the composition's
/// rate; the sound read out of that same file keeps the speed it had. On one
/// reel the two drift apart, and the export wrote the package all the same:
/// a reel of 500 picture frames over 480 of sound at 25 → 24, and a silent
/// 0.1 % drift at 23.976 → 24. The pair is refused before anything is written.
final class DCPConformedSoundTests: XCTestCase {

    private let videoPath = "/Volumes/Media/master.mov"

    private func picture(fps: Double, seconds: Double,
                         rate: DCPPictureSource.RateHandling = .conform) -> DCPPictureSource {
        DCPPictureSource(name: "Master", path: videoPath, sourceWidth: 1920, sourceHeight: 1080,
                         sourceFrameRate: fps, durationSeconds: seconds,
                         container: .k2, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                         rateHandling: rate, crop: nil)
    }

    /// A stereo source read from `path`.
    private func sound(from path: String, seconds: Double) -> DCPSoundSource {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne, assignments: [
            1: DCPChannelAssignment(sourcePath: path, channelInFile: 1, sourceDurationSeconds: seconds),
            2: DCPChannelAssignment(sourcePath: path, channelInFile: 2, sourceDurationSeconds: seconds),
        ])
        return DCPSoundSource(name: "Sound", routing: routing, durationSeconds: seconds)
    }

    /// One reel playing `picture` and `sound` from their start, at `rate`.
    private func project(picture: DCPPictureSource, sound: DCPSoundSource,
                         rate: Int = 24) -> (DCPProject, DCPComposition) {
        var reel = DCPReel(uuid: UUID())
        reel.picture = picture.assetRef(editRateNum: rate, editRateDen: 1, reelDuration: 0)
        reel.sound = sound.assetRef(editRateNum: rate, editRateDen: 1, reelDuration: 0)
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                                         editRateNum: rate, editRateDen: 1, reels: [reel])
        let project = DCPProject(title: "Film", compositions: [composition],
                                 soundSources: [sound], pictureSources: [picture])
        return (project, composition)
    }

    /// The case found in the app: 20 seconds at 25 fps, conformed to 24, with
    /// the video's own sound — 500 picture frames over 480 of sound.
    func testAConformedVideoWithItsOwnSoundIsFound() throws {
        let (project, composition) = project(picture: picture(fps: 25, seconds: 20),
                                             sound: sound(from: videoPath, seconds: 20))
        XCTAssertEqual(composition.reels[0].picture?.duration, 500)
        XCTAssertEqual(composition.reels[0].sound?.duration, 480)

        let found = DCPConformedSound.findings(in: composition, project: project)
        XCTAssertEqual(found.count, 1)
        let finding = try XCTUnwrap(found.first)
        XCTAssertEqual(finding.reelIndex, 0)
        // 480 frames are 20 s of the reel and 19.2 s of the video.
        XCTAssertEqual(finding.driftSeconds, 0.8, accuracy: 0.001)
        XCTAssertTrue(finding.message.contains("Reel 1"), finding.message)
        XCTAssertTrue(finding.message.contains("Master"), finding.message)
        XCTAssertTrue(finding.message.contains("25"), finding.message)
        XCTAssertTrue(finding.message.contains("24"), finding.message)
        XCTAssertTrue(finding.message.contains("4.00%"), finding.message)
        XCTAssertTrue(finding.message.contains("slower"), finding.message)
        XCTAssertTrue(finding.message.contains("0.80"), finding.message)
    }

    /// 23.976 → 24 fails no validator: the reel's two lengths agree to the
    /// frame on a short clip and the sound simply runs late. Two minutes are
    /// already three frames.
    func testTheSilentDriftOfAPulledDownMasterIsFound() throws {
        let fps = 24000.0 / 1001.0
        let (project, composition) = project(picture: picture(fps: fps, seconds: 120),
                                             sound: sound(from: videoPath, seconds: 120))
        let finding = try XCTUnwrap(DCPConformedSound.findings(in: composition, project: project).first)
        XCTAssertEqual(finding.driftSeconds, 0.12, accuracy: 0.005)
        XCTAssertTrue(finding.message.contains("23.976"), finding.message)
        XCTAssertTrue(finding.message.contains("0.10%"), finding.message)
        XCTAssertTrue(finding.message.contains("faster"), finding.message)
    }

    /// Under a frame nothing is heard, and nothing is said.
    func testADriftUnderAFrameIsNotReported() {
        let fps = 24000.0 / 1001.0
        let (project, composition) = project(picture: picture(fps: fps, seconds: 20),
                                             sound: sound(from: videoPath, seconds: 20))
        XCTAssertTrue(DCPConformedSound.findings(in: composition, project: project).isEmpty)
    }

    /// Resample holds the running time: the video's own sound is in step.
    func testAResampledVideoWithItsOwnSoundIsFine() {
        let (project, composition) = project(picture: picture(fps: 25, seconds: 20, rate: .resample),
                                             sound: sound(from: videoPath, seconds: 20))
        XCTAssertTrue(DCPConformedSound.findings(in: composition, project: project).isEmpty)
    }

    /// A video already at the composition's rate is not changed by Conform.
    func testAVideoAtTheCompositionsRateIsFine() {
        let (project, composition) = project(picture: picture(fps: 24, seconds: 3600),
                                             sound: sound(from: videoPath, seconds: 3600))
        XCTAssertTrue(DCPConformedSound.findings(in: composition, project: project).isEmpty)
    }

    /// A separate mix may have been made for the new speed — that is how a
    /// conformed master is delivered — so it is the operator's to answer for.
    func testASeparateMixIsNotJudged() {
        let (project, composition) = project(picture: picture(fps: 25, seconds: 20),
                                             sound: sound(from: "/Volumes/Media/mix.wav", seconds: 20))
        XCTAssertTrue(DCPConformedSound.findings(in: composition, project: project).isEmpty)
    }

    /// Only the reels the pair shares: the same video on a reel with no sound
    /// of its own, or its sound under another picture, drifts against nothing.
    func testOnlyTheReelsThatHoldBothAreNamed() {
        let video = picture(fps: 25, seconds: 60)
        let own = sound(from: videoPath, seconds: 60)
        var first = DCPReel(uuid: UUID())
        first.picture = video.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        var second = DCPReel(uuid: UUID())
        second.picture = video.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        second.sound = own.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        var third = DCPReel(uuid: UUID())
        third.sound = own.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                                         editRateNum: 24, editRateDen: 1, reels: [first, second, third])
        let project = DCPProject(title: "Film", compositions: [composition],
                                 soundSources: [own], pictureSources: [video])
        XCTAssertEqual(DCPConformedSound.findings(in: composition, project: project).map(\.reelIndex), [1])
    }

    /// Both slots count from the start of the video — the picture in its
    /// own frames, the sound in reel frames — so a reel cut an hour into a
    /// 23.976 master starts 3.6 s apart, however short it is. Thirty seconds
    /// from the start of the same master drift by 0.7 frame and pass.
    func testAShortReelCutFarIntoTheVideoIsFound() throws {
        let hourIn = 86_400, halfAMinute = 720
        var (project, composition) = project(picture: picture(fps: 24_000.0 / 1001.0, seconds: 7_200),
                                             sound: sound(from: videoPath, seconds: 7_200))
        composition.reels[0].picture?.duration = halfAMinute
        composition.reels[0].sound?.duration = halfAMinute
        XCTAssertTrue(DCPConformedSound.findings(in: composition, project: project).isEmpty,
                      "from the start, half a minute stays under a frame")

        composition.reels[0].picture?.entryPoint = hourIn
        composition.reels[0].sound?.entryPoint = hourIn
        project.compositions = [composition]
        let finding = try XCTUnwrap(DCPConformedSound.findings(in: composition, project: project).first)
        // 86,400 frames are 3,603.6 s of the video and 3,600 s of the sound.
        XCTAssertEqual(finding.driftSeconds, 3.63, accuracy: 0.01)
    }

    /// The sound slipped so that the reel starts in sync is still a frame or
    /// more out by its end: the slip moves the two, it does not stop them
    /// parting.
    func testASoundSlippedIntoSyncAtTheStartStillDrifts() throws {
        var (project, composition) = project(picture: picture(fps: 25, seconds: 20),
                                             sound: sound(from: videoPath, seconds: 20))
        // Picture from source frame 100 = 4 s of the video = reel frame 96 of the sound.
        composition.reels[0].picture?.entryPoint = 100
        composition.reels[0].sound?.entryPoint = 96
        composition.reels[0].picture?.duration = 240
        composition.reels[0].sound?.duration = 240
        project.compositions = [composition]
        let finding = try XCTUnwrap(DCPConformedSound.findings(in: composition, project: project).first)
        // 240 frames: 9.6 s of the video against 10 s of the sound.
        XCTAssertEqual(finding.driftSeconds, 0.4, accuracy: 0.001)
    }

    /// A file that reports 24.0005 is a 24 fps file: the import sheet takes
    /// it for the composition's rate and offers no Conform or Resample, so
    /// the default it leaves in the source is not a conform to refuse.
    func testARateTheSheetTakesForTheCompositionsIsNotAConform() {
        let (project, composition) = project(picture: picture(fps: 24.0005, seconds: 7_200),
                                             sound: sound(from: videoPath, seconds: 7_200))
        XCTAssertTrue(DCPConformedSound.findings(in: composition, project: project).isEmpty)
    }

    /// The planner refuses it and says which reel — what the Findings strip
    /// shows while the project can still be changed.
    func testThePlannerRefusesItAndPointsAtTheReel() throws {
        let (project, composition) = project(picture: picture(fps: 25, seconds: 20),
                                             sound: sound(from: videoPath, seconds: 20))
        let result = DCPExportPlanner.plan(project: project, tracks: [:], packageName: "PKG")
        guard case .success(let plan) = result else { return XCTFail("the plan is built: \(result)") }
        XCTAssertEqual(plan.refusals.count, 1)
        let refusal = try XCTUnwrap(plan.refusals.first)
        XCTAssertTrue(refusal.contains("Master"), refusal)
        XCTAssertEqual(plan.location(of: refusal),
                       DCPExportPlanner.Location(compositionID: composition.uuid, reelIndex: 0))
        XCTAssertFalse(plan.warnings.contains(refusal), "a refusal, not a warning")
    }
}
