import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// The one rule every surface reads "is this DCP encrypted?" through — the
/// export window, the main window's badges and the planner (GitHub issue
/// cobaltfilms/AlphaDCP#9).
final class DCPExportEncryptionTests: XCTestCase {

    // MARK: Fixtures

    private let picturePath = "/fixtures/pkg/picture_r1.mxf"
    private let soundPath = "/fixtures/pkg/sound_r1.mxf"
    private let subtitlePath = "/fixtures/pkg/subtitle_r1.mxf"

    private func reel(subtitleTrack: UUID? = nil) -> DCPReel {
        var reel = DCPReel()
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, duration: 240,
                                   filePath: picturePath)
        reel.sound = DCPAssetRef(kind: .sound, editRateNum: 24, editRateDen: 1,
                                 intrinsicDuration: 240, duration: 240,
                                 filePath: soundPath)
        if let subtitleTrack {
            reel.subtitle = .projectSubtitle(trackID: subtitleTrack, editRateNum: 24,
                                             duration: 240, language: "fr")
        } else {
            reel.subtitle = DCPAssetRef(kind: .subtitle, editRateNum: 24, editRateDen: 1,
                                        intrinsicDuration: 240, duration: 240,
                                        filePath: subtitlePath)
        }
        return reel
    }

    private func project(encrypt: Bool, standard: DCPStandard = .smpte,
                         packageType: DCPPackagingOptions.PackageType = .ov,
                         reels: [DCPReel]? = nil) -> DCPProject {
        let composition = DCPComposition(standard: standard, title: "Film",
                                         editRateNum: 24, editRateDen: 1,
                                         reels: reels ?? [reel()])
        return DCPProject(title: "Film", standard: standard, compositions: [composition],
                          packaging: DCPPackagingOptions(packageType: packageType,
                                                         encrypt: encrypt))
    }

    // MARK: What is encrypted

    func testNotRequestedEncryptsNothingAndRefusesNothing() {
        let e = DCPExportEncryption(requested: false, standard: .smpte,
                                    isVersionFile: false, hasComposition: true)
        XCTAssertFalse(e.isEncrypting)
        XCTAssertEqual(e.coverage, .none)
        XCTAssertNil(e.refusal)
        XCTAssertFalse(e.covers(.picture))
    }

    func testSMPTEOriginalVersionEncryptsAllEssence() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: false, hasComposition: true)
        XCTAssertTrue(e.isEncrypting)
        XCTAssertEqual(e.coverage, .allEssence)
        XCTAssertTrue(e.covers(.picture))
        XCTAssertTrue(e.covers(.sound))
        XCTAssertTrue(e.covers(.subtitle))
    }

    /// A VF writes no picture or sound: what it encrypts is its subtitles.
    func testVersionFileEncryptsSubtitlesOnly() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: true, hasComposition: true)
        XCTAssertEqual(e.coverage, .subtitlesOnly)
        XCTAssertTrue(e.covers(.subtitle))
        XCTAssertFalse(e.covers(.picture))
        XCTAssertFalse(e.covers(.sound))
    }

    func testOriginalVersionWithoutACompositionIsSubtitlesOnly() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: false, hasComposition: false)
        XCTAssertEqual(e.coverage, .subtitlesOnly)
    }

    /// The writer ignores the flag for InterOp; asked for, that would be a
    /// clear package the operator believes is encrypted.
    func testInterOpRequestIsRefusedNotIgnored() {
        let e = DCPExportEncryption(requested: true, standard: .interop,
                                    isVersionFile: false, hasComposition: true)
        XCTAssertFalse(e.isEncrypting)
        XCTAssertEqual(e.refusal, .interop)
        XCTAssertTrue(e.requested)
    }

    func testInterOpWithoutARequestIsNotARefusal() {
        let e = DCPExportEncryption(requested: false, standard: .interop,
                                    isVersionFile: false, hasComposition: true)
        XCTAssertNil(e.refusal)
    }

    // MARK: The project is the source

    func testProjectInitReadsTheStoredChoice() {
        XCTAssertTrue(DCPExportEncryption(project: project(encrypt: true)).isEncrypting)
        XCTAssertFalse(DCPExportEncryption(project: project(encrypt: false)).isEncrypting)
        XCTAssertEqual(DCPExportEncryption(project: project(encrypt: true, standard: .interop)).refusal,
                       .interop)
    }

    /// A VF needs essence to reference; a project made only of linked sources
    /// is always an OV, whatever the packaging says.
    func testProjectInitTakesVFFromThePackagingWhenOneIsPossible() {
        let vf = project(encrypt: true, packageType: .vf)
        XCTAssertTrue(vf.canBeVersionFile)
        XCTAssertEqual(DCPExportEncryption(project: vf).coverage, .subtitlesOnly)
        XCTAssertEqual(DCPExportEncryption(project: vf, isVersionFile: false).coverage, .allEssence,
                       "the caller's package type wins when it states one")
    }

    /// Stored with the project, so the choice travels with it — it has been
    /// in the format since the first `.alphadcp`, so no migration is needed.
    func testTheChoiceSurvivesAnArchiveRoundTrip() throws {
        let original = project(encrypt: true)
        let reopened = try JSONDecoder().decode(DCPProject.self,
                                                from: JSONEncoder().encode(original))
        XCTAssertTrue(reopened.packaging.encrypt)
        XCTAssertTrue(DCPExportEncryption(project: reopened).isEncrypting)
    }

    // MARK: Media mode follows the choice

    func testEncryptingAnOVWithTrackFilesRewraps() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: false, hasComposition: true)
        XCTAssertEqual(e.mediaMode(chosen: .copy, enforcesBv21: false,
                                   essenceIsAllLinked: false, hasSourceMedia: true), .rewrap)
        XCTAssertTrue(e.forcesRewrap(hasSourceMedia: true))
    }

    func testNotEncryptingKeepsTheOperatorsChoice() {
        let e = DCPExportEncryption(requested: false, standard: .smpte,
                                    isVersionFile: false, hasComposition: true)
        XCTAssertEqual(e.mediaMode(chosen: .copy, enforcesBv21: false,
                                   essenceIsAllLinked: false, hasSourceMedia: true), .copy)
        XCTAssertEqual(e.mediaMode(chosen: .rewrap, enforcesBv21: false,
                                   essenceIsAllLinked: false, hasSourceMedia: true), .rewrap)
        XCTAssertFalse(e.forcesRewrap(hasSourceMedia: true))
    }

    func testLinkedEssenceIsCopiedUnlessEncrypted() {
        let clear = DCPExportEncryption(requested: false, standard: .smpte,
                                        isVersionFile: false, hasComposition: true)
        let encrypted = DCPExportEncryption(requested: true, standard: .smpte,
                                            isVersionFile: false, hasComposition: true)
        XCTAssertEqual(clear.mediaMode(chosen: .rewrap, enforcesBv21: false,
                                       essenceIsAllLinked: true, hasSourceMedia: true), .copy)
        XCTAssertEqual(encrypted.mediaMode(chosen: .copy, enforcesBv21: false,
                                           essenceIsAllLinked: true, hasSourceMedia: true), .rewrap)
    }

    func testBv21AlwaysRewraps() {
        let clear = DCPExportEncryption(requested: false, standard: .smpte,
                                        isVersionFile: false, hasComposition: true)
        XCTAssertEqual(clear.mediaMode(chosen: .copy, enforcesBv21: true,
                                       essenceIsAllLinked: false, hasSourceMedia: true), .rewrap)
    }

    /// Subtitles only: there is no picture or sound to rewrap.
    func testNoSourceMediaKeepsTheChosenMode() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: false, hasComposition: false)
        XCTAssertEqual(e.mediaMode(chosen: .copy, enforcesBv21: false,
                                   essenceIsAllLinked: false, hasSourceMedia: false), .copy)
        XCTAssertFalse(e.forcesRewrap(hasSourceMedia: false))
    }

    // MARK: What the main window badges

    func testEncryptedItemsAreWhatSitsOnTheReels() {
        let track = UUID()
        let p = project(encrypt: true, reels: [reel(subtitleTrack: track)])
        let items = DCPExportEncryption(project: p).encryptedItems(in: p)
        XCTAssertTrue(items.contains(path: picturePath))
        XCTAssertTrue(items.contains(path: soundPath))
        XCTAssertTrue(items.contains(sourceID: track))
        XCTAssertFalse(items.contains(path: "/fixtures/pkg/unplaced.mxf"),
                       "an asset on no reel is not exported, so not encrypted")
        XCTAssertTrue(items.contains(p.compositions[0].reels[0].picture))
    }

    func testVersionFileBadgesOnlyItsSubtitles() {
        let p = project(encrypt: true, packageType: .vf)
        let items = DCPExportEncryption(project: p).encryptedItems(in: p)
        XCTAssertEqual(items.paths, [subtitlePath])
        XCTAssertFalse(items.contains(path: picturePath))
    }

    func testNothingIsBadgedWhenNotEncrypting() {
        for p in [project(encrypt: false), project(encrypt: true, standard: .interop)] {
            let items = DCPExportEncryption(project: p).encryptedItems(in: p)
            XCTAssertEqual(items, .init())
        }
    }

    // MARK: What the plan receives

    /// The planner reads the project through the same rule as the export
    /// window: an encrypted OV is rewrapped, never copied — the writer
    /// refuses Copy MXF with encryption, and copied track files would be in
    /// the clear — and a clear OV is copied as before.
    func testPlanCarriesTheProjectsChoice() throws {
        let clear = try DCPExportPlanner.plan(project: project(encrypt: false),
                                              tracks: [:], packageName: "PKG").get()
        XCTAssertFalse(clear.request.encrypt)
        XCTAssertEqual(clear.request.mediaMode, .copy)

        let encrypted = try DCPExportPlanner.plan(project: project(encrypt: true),
                                                  tracks: [:], packageName: "PKG").get()
        XCTAssertTrue(encrypted.request.encrypt)
        XCTAssertEqual(encrypted.request.mediaMode, .rewrap,
                       "Copy MXF with encryption is what the writer refuses")
        XCTAssertTrue(encrypted.refusals.isEmpty)
    }

    /// A VF references its OV: nothing to rewrap, its own files encrypted.
    func testPlanForAnEncryptedVersionFileReferences() throws {
        var vf = project(encrypt: true, packageType: .vf)
        vf.sourcePackagePath = "/fixtures/pkg"
        let plan = try DCPExportPlanner.plan(project: vf, tracks: [:], packageName: "PKG").get()
        XCTAssertEqual(plan.request.mediaMode, .reference)
        XCTAssertTrue(plan.request.encrypt)
    }

    /// InterOp marked to be encrypted is refused, as the export window
    /// refuses it — not a warning the export goes past.
    func testPlanForAnInterOpRequestRefusesIt() throws {
        let plan = try DCPExportPlanner.plan(project: project(encrypt: true, standard: .interop),
                                             tracks: [:], packageName: "PKG").get()
        XCTAssertFalse(plan.request.encrypt)
        XCTAssertEqual(plan.refusals.count, 1)
        XCTAssertTrue(plan.refusals[0].contains("InterOp"))
        XCTAssertFalse(plan.warnings.contains(plan.refusals[0]), "a refusal, not a warning")

        let clear = try DCPExportPlanner.plan(project: project(encrypt: false, standard: .interop),
                                              tracks: [:], packageName: "PKG").get()
        XCTAssertTrue(clear.refusals.isEmpty)
    }

    // MARK: Nothing to encrypt

    /// A VF that writes no subtitle has no track file of its own: it is not
    /// called encrypted, it says why.
    func testVersionFileWithNoSubtitleHasNothingToEncrypt() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: true, hasComposition: true,
                                    writesOwnEssence: false)
        XCTAssertFalse(e.isEncrypting)
        XCTAssertTrue(e.nothingToEncrypt)
        XCTAssertNil(e.refusal)
        XCTAssertFalse(e.covers(.subtitle))
    }

    func testAnOriginalVersionAlwaysHasSomethingToEncrypt() {
        let e = DCPExportEncryption(requested: true, standard: .smpte,
                                    isVersionFile: false, hasComposition: true,
                                    writesOwnEssence: false)
        XCTAssertTrue(e.isEncrypting)
        XCTAssertFalse(e.nothingToEncrypt)
    }

    func testTheProjectsVersionFileWithNoSubtitleOnItsReels() {
        var reelWithout = reel()
        reelWithout.subtitle = nil
        var vf = project(encrypt: true, packageType: .vf, reels: [reelWithout])
        vf.sourcePackagePath = "/fixtures/pkg"
        let e = DCPExportEncryption(project: vf, isVersionFile: true)
        XCTAssertTrue(e.nothingToEncrypt)
        XCTAssertTrue(e.encryptedItems(in: vf).isEmpty)

        var withSubtitle = project(encrypt: true, packageType: .vf)
        withSubtitle.sourcePackagePath = "/fixtures/pkg"
        let subtitled = DCPExportEncryption(project: withSubtitle, isVersionFile: true)
        XCTAssertFalse(subtitled.nothingToEncrypt)
        XCTAssertEqual(subtitled.coverage, .subtitlesOnly)
    }

    /// A VF over an encrypted OV references keyed track files: even with
    /// nothing of its own, its request encrypts, so its key file is written.
    func testVersionFileOverAnEncryptedOVCarriesTheReferencedKeys() {
        var keyed = reel()
        keyed.subtitle = nil
        keyed.picture?.keyID = UUID()
        var vf = project(encrypt: true, packageType: .vf, reels: [keyed])
        vf.sourcePackagePath = "/fixtures/pkg"
        let e = DCPExportEncryption.forExport(project: vf, wantsVersionFile: true)
        XCTAssertTrue(e.nothingToEncrypt)
        XCTAssertTrue(e.carriesReferencedKeys)
        XCTAssertTrue(e.writesOnlyReferencedKeys)
        XCTAssertTrue(e.isEncrypting)
        XCTAssertTrue(e.encryptedItems(in: vf).isEmpty, "nothing new is badged")
        XCTAssertEqual(e.mediaMode(chosen: .copy, enforcesBv21: false,
                                   essenceIsAllLinked: false, hasSourceMedia: false), .copy)

        // Not marked: not touched — no key file, as before.
        vf.packaging.encrypt = false
        XCTAssertFalse(DCPExportEncryption.forExport(project: vf, wantsVersionFile: true).isEncrypting)

        // An OV over the same reels is not "referenced keys".
        var ov = vf
        ov.packaging.encrypt = true
        let asOV = DCPExportEncryption.forExport(project: ov, wantsVersionFile: false)
        XCTAssertFalse(asOV.carriesReferencedKeys)
        XCTAssertEqual(asOV.coverage, .allEssence)
    }

    /// Findings and the export window read the composition's standard and the
    /// window's OV/VF through one function.
    func testForExportReadsTheCompositionsStandardAndTheWindowsPackageType() throws {
        var p = project(encrypt: true)
        p.standard = .smpte
        p.compositions[0].standard = .interop
        XCTAssertEqual(DCPExportEncryption.forExport(project: p, wantsVersionFile: false).refusal,
                       .interop, "the composition's standard, as the window shows it")
        let plan = try DCPExportPlanner.plan(project: p, tracks: [:], packageName: "PKG").get()
        XCTAssertFalse(plan.refusals.isEmpty, "and the Findings strip says the same")

        var vf = project(encrypt: true)
        vf.sourcePackagePath = "/fixtures/pkg"
        XCTAssertEqual(DCPExportEncryption.forExport(project: vf, wantsVersionFile: true).coverage,
                       .subtitlesOnly, "packaging says OV; the window's VF wins")
    }

    func testNotRequestedIsNeverNothingToEncrypt() {
        let e = DCPExportEncryption(requested: false, standard: .smpte,
                                    isVersionFile: true, hasComposition: true,
                                    writesOwnEssence: false)
        XCTAssertFalse(e.nothingToEncrypt)
    }
}
