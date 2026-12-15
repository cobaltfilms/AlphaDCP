import XCTest
import Combine
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// The writer request the export window builds, asserted without the folder
/// panel: the old per-Mac encryption switch, the project's choice, OV / VF /
/// InterOp, the one-time question, and the signer an encrypted DCP must have
/// (GitHub issue cobaltfilms/AlphaDCP#9).
@MainActor
final class ExportRequestTests: XCTestCase {

    // MARK: Fixtures

    /// A defaults suite of the test's own: `legacy` is the old export-window
    /// switch as 1.6.11 left it, nil when it was never touched.
    private func useDefaults(legacy: Bool?) throws -> UserDefaults {
        let suite = "alphadcp-tests-encryption-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if let legacy { defaults.set(legacy, forKey: EncryptionDefaults.legacyKey) }
        let previous = EncryptionDefaults.current
        EncryptionDefaults.current = EncryptionDefaults(defaults: defaults)
        addTeardownBlock { @MainActor in
            EncryptionDefaults.current = previous
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    /// An imported SMPTE package with a picture track file on its reel and
    /// its own subtitle on the reel, made while `useDefaults` is in force.
    private func importedModel(standard: DCPStandard = .smpte) throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-exportrequest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")])]
        let name = "Test_FTR_F_FR-FR_INT_51_2K_TST_20261214_TST_SMPTE_OV"
        let request = DCPPackageWriter.Request(
            packageName: name, contentKind: "feature", standard: .smpte,
            versions: [DCPPackageWriter.SubtitleVersion(
                cplName: name, reels: [DCPPackageWriter.ReelSubtitles(track: track)])],
            frameRate: .fps24)
        let package = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        let store = try XCTUnwrap(model.store)
        var compositions = store.project.compositions
        compositions[0].reels[0].picture = DCPAssetRef(
            uuid: UUID(), kind: .picture, editRateNum: 24, editRateDen: 1,
            intrinsicDuration: 240, entryPoint: 0, duration: 240,
            filePath: directory.appendingPathComponent("picture.mxf").path)
        for index in compositions.indices { compositions[index].standard = standard }
        store.replaceCompositions(compositions)
        model.naming.packageType = "OV"
        return model
    }

    private func panel(for model: AlphaDCPModel) throws -> DCPAuthoringPanel {
        let document = try XCTUnwrap(model.document)
        return DCPAuthoringPanel(document: document, model: document.jobs, naming: document.naming)
    }

    private func readyExport(_ prepared: DCPAuthoringPanel.PreparedExport,
                             file: StaticString = #filePath, line: UInt = #line) throws
        -> DCPAuthoringPanel.PanelExport {
        guard case .ready(let export) = prepared else {
            XCTFail("expected requests, got \(prepared)", file: file, line: line)
            throw XCTSkip("no requests")
        }
        return export
    }

    // MARK: The old per-Mac switch

    func testTheOldSwitchIsReadOnceAndKept() throws {
        let defaults = try useDefaults(legacy: true)
        XCTAssertTrue(EncryptionDefaults.current.encryptNewProjects)
        defaults.set(false, forKey: EncryptionDefaults.legacyKey)
        XCTAssertTrue(EncryptionDefaults.current.encryptNewProjects,
                      "read once: the new setting is its own from then on")
        XCTAssertNotNil(defaults.object(forKey: EncryptionDefaults.legacyKey),
                        "the old key stays readable for an older build")
    }

    private func question(_ prepared: DCPAuthoringPanel.PreparedExport) -> EncryptionQuestion.Effect? {
        if case .needsEncryptionChoice(let effect) = prepared { return effect }
        return nil
    }

    private func isUnencryptedRecorded(_ model: AlphaDCPModel) throws -> Bool {
        EncryptionDefaults.current.isRecordedUnencrypted(try XCTUnwrap(model.store).project.id)
    }

    /// Legacy ON, imported OV: never marked; the first export asks, says the
    /// track files would be rewrapped, and "unencrypted" keeps Copy MXF.
    func testImportedOVOnALegacyOnMacIsAskedAndCopyStaysCopy() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        XCTAssertFalse(model.encryptsAtExport, "an imported package is never marked")
        XCTAssertFalse(try isUnencryptedRecorded(model))

        let panel = try panel(for: model)
        XCTAssertEqual(question(panel.prepareExport()), .rewrapFromCopy,
                       "the question comes before any request, and says what Encrypt does here")
        let text = EncryptionQuestion.message(for: .rewrapFromCopy)
        XCTAssertTrue(text.contains("new identifiers"))
        XCTAssertTrue(text.contains("copied as they are"))

        XCTAssertTrue(EncryptionQuestion.apply(.exportUnencrypted, to: try XCTUnwrap(model.document)))
        XCTAssertFalse(model.isDirty, "remembered on this Mac, not in the project file")
        XCTAssertTrue(try isUnencryptedRecorded(model))
        let export = try readyExport(panel.prepareExport())
        XCTAssertFalse(export.requests[0].encrypt)
        XCTAssertEqual(export.requests[0].mediaMode, .copy, "Copy MXF stays Copy MXF")
    }

    func testAnsweringEncryptMarksTheProjectAndRecordsNothing() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        let panel = try panel(for: model)
        XCTAssertNotNil(question(panel.prepareExport()))
        XCTAssertTrue(EncryptionQuestion.apply(.encrypt, to: try XCTUnwrap(model.document)))
        XCTAssertTrue(model.encryptsAtExport)
        XCTAssertFalse(try isUnencryptedRecorded(model))
        let export = try readyExport(panel.prepareExport())
        XCTAssertTrue(export.requests[0].encrypt)
        XCTAssertEqual(export.requests[0].mediaMode, .rewrap)
        XCTAssertTrue(export.needsSigner)
        XCTAssertNil(export.requests[0].signer, "attached later, by DCPExportSigning")
    }

    /// The choice lives in the project: undone, it is gone, and so the
    /// question is asked again rather than the export going out clear.
    func testAnswerEncryptThenUndoAsksAgain() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        XCTAssertTrue(EncryptionQuestion.apply(.encrypt, to: try XCTUnwrap(model.document)))
        model.undo()
        XCTAssertFalse(model.encryptsAtExport)
        XCTAssertNotNil(question(try panel(for: model).prepareExport()), "asked again")
    }

    /// Answer Encrypt, quit with Don't Save, reopen: the project on disk is
    /// not marked, and the question comes back.
    func testAnswerEncryptThenDontSaveAndReopenAsksAgain() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-dontsave-\(UUID().uuidString).alphadcp")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        model.fileURL = url
        model.save()
        XCTAssertFalse(model.isDirty)

        XCTAssertTrue(EncryptionQuestion.apply(.encrypt, to: try XCTUnwrap(model.document)))
        XCTAssertTrue(model.isDirty)
        // Don't Save: nothing is written; the file is opened again.
        let reopened = AlphaDCPModel()
        reopened.load(from: url)
        XCTAssertFalse(reopened.encryptsAtExport)
        reopened.naming.packageType = "OV"
        XCTAssertNotNil(question(try panel(for: reopened).prepareExport()), "asked again")
    }

    /// Unticking Encrypt is an answer: no question afterwards. Ticking it
    /// again forgets the recorded "unencrypted".
    func testExplicitUntickIsAnAnswer() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        model.encryptsAtExport = true
        model.encryptsAtExport = false
        XCTAssertTrue(try isUnencryptedRecorded(model))
        let export = try readyExport(try panel(for: model).prepareExport())
        XCTAssertFalse(export.requests[0].encrypt)

        model.encryptsAtExport = true
        XCTAssertFalse(try isUnencryptedRecorded(model), "ticking forgets it")
    }

    func testCreatedProjectOnALegacyOnMacIsMarked() throws {
        _ = try useDefaults(legacy: true)
        let model = AlphaDCPModel()
        model.createProject(title: "New", profile: .smpte422, fps: 24)
        XCTAssertTrue(model.encryptsAtExport)
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(try isUnencryptedRecorded(model), "nothing recorded")
    }

    /// InterOp: never marked, never asked, Export not refused.
    func testInterOpProjectOnALegacyOnMacIsNotMarkedNorAsked() throws {
        _ = try useDefaults(legacy: true)
        let created = AlphaDCPModel()
        created.createProject(title: "New", profile: .interop, fps: 24)
        XCTAssertFalse(created.encryptsAtExport)
        let project = try XCTUnwrap(created.store?.project)
        XCTAssertFalse(DCPFindings.compute(project: project, tracks: [:]).findings
            .contains { $0.message.contains("InterOp package cannot be encrypted") })

        let imported = try importedModel(standard: .interop)
        XCTAssertFalse(imported.encryptsAtExport)
        let export = try readyExport(try panel(for: imported).prepareExport())
        XCTAssertFalse(export.requests[0].encrypt)
    }

    func testCancellingTheQuestionRemembersNothing() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        XCTAssertFalse(EncryptionQuestion.apply(.cancel, to: try XCTUnwrap(model.document)))
        XCTAssertNotNil(question(try panel(for: model).prepareExport()), "asked again next time")
    }

    // MARK: VF over an OV

    private func stripSubtitles(_ model: AlphaDCPModel, keyed: Bool) throws {
        let store = try XCTUnwrap(model.store)
        var compositions = store.project.compositions
        for index in compositions[0].reels.indices {
            compositions[0].reels[index].subtitle = nil
            compositions[0].reels[index].picture?.keyID = keyed ? UUID() : nil
        }
        store.replaceCompositions(compositions)
        model.naming.packageType = "VF"
    }

    /// A VF with no subtitle over an encrypted OV still references encrypted
    /// track files: the request stays encrypting, so the writer records the
    /// OV's keys against the VF's CPL in its key file.
    func testVersionFileWithNoSubtitleOverAnEncryptedOVKeepsItsKeyFile() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        try stripSubtitles(model, keyed: true)
        model.encryptsAtExport = true

        XCTAssertTrue(model.exportEncryption.writesOnlyReferencedKeys)
        XCTAssertTrue(model.exportEncryptedItems.isEmpty, "nothing new is encrypted")
        let export = try readyExport(try panel(for: model).prepareExport())
        let request = export.requests[0]
        XCTAssertTrue(request.encrypt, "the writer writes the key file only when encrypting")
        XCTAssertEqual(request.standard, .smpte)
        XCTAssertEqual(request.mediaMode, .reference)
        XCTAssertNotNil(request.sourceComposition?.reels.first?.picture?.keyID,
                        "the keyed picture its key file is written for")
    }

    func testVersionFileWithNoSubtitleOverAClearOVIsNotAsked() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        try stripSubtitles(model, keyed: false)
        XCTAssertNil(question(try panel(for: model).prepareExport()),
                     "nothing to encrypt and no key to carry")
        XCTAssertTrue(model.exportEncryption.isEncrypting == false)
    }

    func testVersionFileWithNoSubtitleOverAnEncryptedOVIsAskedAboutItsKeyFile() throws {
        _ = try useDefaults(legacy: true)
        let model = try importedModel()
        try stripSubtitles(model, keyed: true)
        XCTAssertEqual(question(try panel(for: model).prepareExport()), .referencedKeysOnly)
    }

    /// Legacy OFF: no question, no change.
    func testOldSwitchOffChangesNothing() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        XCTAssertFalse(model.encryptsAtExport)
        let export = try readyExport(try panel(for: model).prepareExport())
        XCTAssertFalse(export.requests[0].encrypt)
        XCTAssertEqual(export.requests[0].mediaMode, .copy)

        _ = try useDefaults(legacy: nil)
        let untouched = try readyExport(try panel(for: model).prepareExport())
        XCTAssertFalse(untouched.requests[0].encrypt, "a Mac that never had the switch on")
    }

    // MARK: The project's flag × OV / VF / InterOp

    func testFlagOnAndOffForAnOriginalVersion() throws {
        _ = try useDefaults(legacy: false)
        for encrypt in [false, true] {
            let model = try importedModel()
            model.encryptsAtExport = encrypt
            let export = try readyExport(try panel(for: model).prepareExport())
            XCTAssertEqual(export.requests[0].encrypt, encrypt)
            XCTAssertEqual(export.requests[0].mediaMode, encrypt ? .rewrap : .copy)
            if encrypt { XCTAssertTrue(export.needsSigner, "an encrypted DCP is signed") }
        }
    }

    func testFlagOnAndOffForAVersionFile() throws {
        _ = try useDefaults(legacy: false)
        for encrypt in [false, true] {
            let model = try importedModel()
            model.naming.packageType = "VF"
            model.encryptsAtExport = encrypt
            let export = try readyExport(try panel(for: model).prepareExport())
            XCTAssertEqual(export.requests[0].encrypt, encrypt, "its subtitle track files")
            XCTAssertEqual(export.requests[0].mediaMode, .reference)
        }
    }

    func testFlagOnForInterOpIsRefusedAndBuildsNothing() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel(standard: .interop)
        model.encryptsAtExport = true
        guard case .refused(let reasons) = try panel(for: model).prepareExport() else {
            return XCTFail("an InterOp package cannot be encrypted")
        }
        XCTAssertTrue(reasons.contains { $0.contains("InterOp") })

        model.encryptsAtExport = false
        let export = try readyExport(try panel(for: model).prepareExport())
        XCTAssertFalse(export.requests[0].encrypt)
    }

    // MARK: An encrypted DCP is always signed

    private struct NoSigner: LocalizedError {
        var errorDescription: String? { "The signer's keychain item is missing." }
    }

    func testEncryptingWithNoSignerIsRefused() {
        let result = DCPExportSigning.resolve(needed: true, encrypting: true,
                                              obtain: { () throws -> Int in throw NoSigner() })
        guard case .failure(let refusal) = result else { return XCTFail("refused") }
        XCTAssertTrue(refusal.message.contains("keychain item is missing"), "the reason is said")
    }

    func testSigningOnlyWithNoSignerGoesAheadUnsignedAsBefore() {
        let result = DCPExportSigning.resolve(needed: true, encrypting: false,
                                              obtain: { () throws -> Int in throw NoSigner() })
        guard case .success(let signer) = result else { return XCTFail("not refused") }
        XCTAssertNil(signer)
    }

    func testNoSignerAskedForWhenNotNeeded() {
        var asked = false
        let result = DCPExportSigning.resolve(needed: false, encrypting: false,
                                              obtain: { () throws -> Int in asked = true; return 1 })
        guard case .success(let signer) = result else { return XCTFail() }
        XCTAssertNil(signer)
        XCTAssertFalse(asked)
    }

    func testTheSignerIsUsedWhenThereIsOne() {
        let result = DCPExportSigning.resolve(needed: true, encrypting: true,
                                              obtain: { () throws -> Int in 7 })
        guard case .success(let signer) = result else { return XCTFail() }
        XCTAssertEqual(signer, 7)
    }

    // MARK: Rewrap's new identity is said

    func testSwitchingEncryptionOnOverCopySaysTheIdentityChanges() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        model.encryptsAtExport = true
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains(DCPExportEncryptionText.newIdentity))
        XCTAssertTrue(DCPExportEncryptionText.newIdentity.contains("UUID"))
        XCTAssertTrue(DCPExportEncryptionText.newIdentity.contains("Version Files"))
    }

    // MARK: Update DCP

    func testUpdateDCPSaysItDoesNotEncrypt() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        let project = try XCTUnwrap(model.store?.project)
        XCTAssertNil(AlphaDCPModel.updateEncryptionNote(for: project))
        model.encryptsAtExport = true
        let note = try XCTUnwrap(AlphaDCPModel.updateEncryptionNote(for: try XCTUnwrap(model.store?.project)))
        XCTAssertTrue(note.contains("does not encrypt"))
    }

    /// Update DCP saves the compositions, not the project file: an
    /// encryption choice made before it stays an unsaved edit.
    func testUpdateDCPKeepsTheEditedMarkForWhatItDidNotSave() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        model.markClean()
        model.encryptsAtExport = true
        XCTAssertTrue(model.isDirty)
        model.settleDirtyStateAfterUpdate()
        XCTAssertTrue(model.isDirty, "the encryption choice is not in the package")

        model.encryptsAtExport = false
        model.settleDirtyStateAfterUpdate()
        XCTAssertFalse(model.isDirty, "back as saved")
    }

    func testUpdateDCPClearsTheEditedMarkForWhatItSaved() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        model.markClean()
        let store = try XCTUnwrap(model.store)
        var compositions = store.project.compositions
        compositions[0].title = "Updated"
        store.replaceCompositions(compositions)
        model.markDirty()
        model.settleDirtyStateAfterUpdate()
        XCTAssertFalse(model.isDirty)
    }

    // MARK: Badges follow OV / VF

    /// The Bin and the outline observe the model, not the naming helper: an
    /// OV/VF switch has to reach them through it.
    func testThePackageTypeChangeIsRepublishedByTheModel() throws {
        _ = try useDefaults(legacy: false)
        let model = try importedModel()
        var changes = 0
        let observer = model.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        model.naming.packageType = "VF"
        XCTAssertGreaterThan(changes, 0)
        let before = changes
        model.naming.packageType = "VF"
        XCTAssertEqual(changes, before, "the same value is not a change")
    }
}
