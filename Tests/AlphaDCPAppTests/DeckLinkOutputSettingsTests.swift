import XCTest
import CoreMedia
import CoreVideo
import CoreGraphics
import AlphaSubVideo
@testable import AlphaDCPApp

/// The output mode, pixel format and colour space are baked into the hardware
/// by `enableOutput`, which runs only inside `start()`. Changing one while the
/// card was already streaming used to persist the value and update the menu
/// while the card kept running whatever it had been enabled with — the fault
/// an operator sees as "I set DCI 2K RGB 10-bit and the FSI still says
/// 1920×1080 YCbCr 4:2:2, and changing it does nothing".
///
/// These tests assert against what the device was actually told, not against
/// the controller's own published state, because the published state was
/// always right — it was the card that never heard about it.
@MainActor
final class DeckLinkOutputSettingsTests: XCTestCase {

    // MARK: Fake device

    /// Records every `enableOutput` call so a test can assert what the card was
    /// last told, and how many times.
    private final class FakeOutput: DeckLinkOutputting {
        struct Enable: Equatable {
            let modeID: Int64
            let pixelFormat: DeckLinkPixelFormat
            let colorSpace: DeckLinkColorSpace
            let audioChannels: Int
        }

        /// Static, because the protocol's enumeration entry points are — the
        /// controller reaches them through `type(of: output)`.
        nonisolated(unsafe) static var devices: [DeckLinkDeviceInfo] = []
        nonisolated(unsafe) static var modesByDevice: [String: [DeckLinkOutputMode]] = [:]

        static func availableDevices() -> [DeckLinkDeviceInfo] { devices }
        static var isRuntimeAvailable: Bool { true }

        private(set) var enables: [Enable] = []
        private(set) var closeCount = 0
        var lastEnable: Enable? { enables.last }

        func availableModes(deviceID: String) -> [DeckLinkOutputMode] {
            Self.modesByDevice[deviceID] ?? []
        }
        func open(deviceID: String) -> Bool {
            Self.devices.contains { $0.id == deviceID }
        }
        func enableOutput(modeID: Int64, pixelFormat: DeckLinkPixelFormat,
                          colorSpace: DeckLinkColorSpace,
                          audioChannels: Int) -> Result<Void, Error> {
            enables.append(Enable(modeID: modeID, pixelFormat: pixelFormat,
                                  colorSpace: colorSpace, audioChannels: audioChannels))
            return .success(())
        }
        func setSourceDisplaySize(_ size: CGSize) {}
        /// What the card was last told about fitting or filling its raster.
        private(set) var fillsFrame: Bool?
        func setFillsFrame(_ fills: Bool) { fillsFrame = fills }
        func enqueueVideoFrame(_ pixelBuffer: CVPixelBuffer, overlay: CGImage?) -> Bool { true }
        func displayVideoFrame(_ pixelBuffer: CVPixelBuffer, overlay: CGImage?) -> Bool { true }
        /// Set by a test to simulate a card that would not do RGB 4:4:4.
        var configurationWarning: String?

        // SDI output settings. `sdiApplies` records every call so a test can
        // assert the card was told, and `supports*` fakes a device's capability
        // set so the link menu can be checked without hardware.
        nonisolated(unsafe) static var dualLink = false
        nonisolated(unsafe) static var quadLink = false
        nonisolated(unsafe) static var levelA = false
        var supportsDualLinkSDI: Bool { Self.dualLink }
        var supportsQuadLinkSDI: Bool { Self.quadLink }
        var supportsSMPTELevelA: Bool { Self.levelA }

        struct SDIApply: Equatable {
            let colorSpace: DeckLinkSDIColorSpace
            let link: DeckLinkSDILink
            let threeGig: DeckLinkSDI3GFormat
        }
        private(set) var sdiApplies: [SDIApply] = []
        /// Set by a test to simulate a card that refuses a setting.
        var sdiFailure: String?

        func applySDISettings(colorSpace: DeckLinkSDIColorSpace,
                              link: DeckLinkSDILink,
                              threeGig: DeckLinkSDI3GFormat) -> String? {
            sdiApplies.append(SDIApply(colorSpace: colorSpace, link: link, threeGig: threeGig))
            return sdiFailure
        }

        var bufferedVideoFrameCount: Int { 0 }
        func stopScheduledPlayback() {}
        func scheduleAudio(_ samples: UnsafePointer<Float>, frameCount: Int, at streamTime: CMTime) {}
        var bufferedAudioFrameCount: Int { 0 }
        func close() { closeCount += 1 }
    }

    // The two modes in the report: the HD one a rate-match will settle on, and
    // the DCI 2K one the operator actually wants out of the card.
    private let hd1080p24 = DeckLinkOutputMode(id: 1, width: 1920, height: 1080,
                                               fps: 24, interlaced: false, name: "HD 1080p24")
    private let dci2K24 = DeckLinkOutputMode(id: 2, width: 2048, height: 1080,
                                             fps: 24, interlaced: false, name: "2K DCI 24")

    private var suiteName = ""

    /// A controller on a fake card with both modes, streaming at HD 1080p24 /
    /// 8-bit YUV — the state the fault is observed from.
    private func makeStreamingController() -> (DeckLinkOutputController, FakeOutput) {
        let device = DeckLinkDeviceInfo(id: "fake-device", name: "Fake DeckLink")
        FakeOutput.devices = [device]
        FakeOutput.modesByDevice = [device.id: [hd1080p24, dci2K24]]

        suiteName = "DeckLinkOutputSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!

        let output = FakeOutput()
        let controller = DeckLinkOutputController(output: output, defaults: defaults)
        controller.selectedDeviceID = device.id
        controller.selectedModeID = hd1080p24.id
        controller.pixelFormat = .yuv8
        controller.colorSpace = .rec709BT1886
        controller.start()

        XCTAssertTrue(controller.isStreaming)
        XCTAssertEqual(output.lastEnable?.modeID, hd1080p24.id)
        return (controller, output)
    }

    override func tearDown() {
        if !suiteName.isEmpty {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        FakeOutput.devices = []
        FakeOutput.modesByDevice = [:]
        FakeOutput.dualLink = false
        FakeOutput.quadLink = false
        FakeOutput.levelA = false
        super.tearDown()
    }

    // MARK: The fault

    func testChangingOutputModeReopensTheCard() {
        let (controller, output) = makeStreamingController()
        let before = output.enables.count

        controller.selectedModeID = dci2K24.id

        XCTAssertEqual(output.enables.count, before + 1,
                       "Picking a new output mode must re-enable the card")
        XCTAssertEqual(output.lastEnable?.modeID, dci2K24.id)
        XCTAssertTrue(controller.isStreaming)
    }

    func testChangingPixelFormatReopensTheCard() {
        let (controller, output) = makeStreamingController()
        let before = output.enables.count

        controller.pixelFormat = .rgb10

        XCTAssertEqual(output.enables.count, before + 1,
                       "Picking a new pixel format must re-enable the card")
        XCTAssertEqual(output.lastEnable?.pixelFormat, .rgb10)
    }

    func testChangingColorSpaceReopensTheCard() {
        let (controller, output) = makeStreamingController()
        let before = output.enables.count

        controller.colorSpace = .p3d65

        XCTAssertEqual(output.enables.count, before + 1,
                       "Picking a new colour space must re-enable the card")
        XCTAssertEqual(output.lastEnable?.colorSpace, .p3d65)
    }

    /// The whole reported state in one go: mode and pixel format both changed,
    /// and the card ends up on both — not on one of them, and not on neither.
    func testModeAndPixelFormatBothReachTheCard() {
        let (controller, output) = makeStreamingController()

        controller.selectedModeID = dci2K24.id
        controller.pixelFormat = .rgb10

        XCTAssertEqual(output.lastEnable?.modeID, dci2K24.id)
        XCTAssertEqual(output.lastEnable?.pixelFormat, .rgb10)
    }

    // MARK: What must NOT re-open

    /// Re-assigning the same value is not a change. Without this the menu's
    /// own bindings, which write on every redraw, would tear the output down
    /// and build it back up for nothing.
    func testAssigningTheSameValuesDoesNotReopen() {
        let (controller, output) = makeStreamingController()
        let before = output.enables.count

        controller.selectedModeID = hd1080p24.id
        controller.pixelFormat = .yuv8
        controller.colorSpace = .rec709BT1886
        controller.selectedDeviceID = controller.selectedDeviceID

        XCTAssertEqual(output.enables.count, before)
    }

    /// Changing a setting while output is OFF must not start it. The settings
    /// are persisted and applied by the next `start()`.
    func testChangingSettingsWhileStoppedDoesNotStartOutput() {
        let (controller, output) = makeStreamingController()
        controller.stop()
        let before = output.enables.count

        controller.selectedModeID = dci2K24.id
        controller.pixelFormat = .rgb10

        XCTAssertFalse(controller.isStreaming)
        XCTAssertEqual(output.enables.count, before)

        // …and the next start uses both.
        controller.start()
        XCTAssertEqual(output.lastEnable?.modeID, dci2K24.id)
        XCTAssertEqual(output.lastEnable?.pixelFormat, .rgb10)
    }

    /// Picking a device reloads its mode list, which can replace the selected
    /// mode. That cascade must produce ONE re-open, on the settled selection —
    /// not one on the mode that is about to be discarded and another after.
    func testDeviceChangeReopensOnceOnTheSettledSelection() {
        let (controller, output) = makeStreamingController()

        let other = DeckLinkDeviceInfo(id: "other-device", name: "Other DeckLink")
        FakeOutput.devices = [FakeOutput.devices[0], other]
        // Only the 2K mode, so selecting this device must also replace the
        // HD mode id the controller is currently holding.
        FakeOutput.modesByDevice[other.id] = [dci2K24]

        let before = output.enables.count
        controller.selectedDeviceID = other.id

        XCTAssertEqual(output.enables.count, before + 1,
                       "The device/mode cascade must re-open exactly once")
        XCTAssertEqual(output.lastEnable?.modeID, dci2K24.id)
    }

    // MARK: SDI Output settings

    /// The wire format is a DEVICE setting applied before the output comes up,
    /// not something inferred from the pixel format. It must reach the card on
    /// every start — these settings persist across processes, so a card left in
    /// RGB by the last session has to be told 4:2:2 explicitly this time.
    func testSDISettingsAreAppliedOnEveryStart() {
        let (controller, output) = makeStreamingController()
        XCTAssertEqual(output.sdiApplies.count, 1)
        XCTAssertEqual(output.sdiApplies.last,
                       .init(colorSpace: .ycbcr422, link: .single, threeGig: .levelB))

        controller.stop()
        controller.start()
        XCTAssertEqual(output.sdiApplies.count, 2,
                       "every start must re-assert the device settings")
    }

    func testChangingSDIColourSpaceReopensAndReachesTheCard() {
        let (controller, output) = makeStreamingController()
        let before = output.enables.count

        controller.sdiColorSpace = .rgb444

        XCTAssertEqual(output.enables.count, before + 1)
        XCTAssertEqual(output.sdiApplies.last?.colorSpace, .rgb444)
    }

    func testChangingLinkAndThreeGigReachTheCard() {
        let (controller, output) = makeStreamingController()

        controller.sdiLink = .dual
        XCTAssertEqual(output.sdiApplies.last?.link, .dual)

        controller.sdi3GFormat = .levelA
        XCTAssertEqual(output.sdiApplies.last?.threeGig, .levelA)
        // …and the colour space chosen earlier is still carried, not reset.
        XCTAssertEqual(output.sdiApplies.last?.link, .dual)
    }

    /// A card that reports success and keeps its old setting is the fault this
    /// whole area turned out to be. When the device says no, the operator is
    /// told — the output still runs, so nothing else would say anything.
    func testARefusedSDISettingIsReported() {
        let (controller, output) = makeStreamingController()
        output.sdiFailure = "This device didn't accept RGB 4:4:4."

        controller.sdiColorSpace = .rgb444

        XCTAssertTrue(controller.isStreaming)
        XCTAssertEqual(controller.lastError, "This device didn't accept RGB 4:4:4.")
    }

    // MARK: Capability gating

    func testLinkMenuOffersOnlyWhatTheDeviceHas() {
        FakeOutput.dualLink = false
        FakeOutput.quadLink = false
        let (controller, _) = makeStreamingController()
        XCTAssertEqual(controller.availableSDILinks, [.single],
                       "a one-connector card must not be offered Dual or Quad Link")
    }

    func testLinkMenuGrowsWithTheDevice() {
        FakeOutput.dualLink = true
        FakeOutput.quadLink = true
        let (controller, _) = makeStreamingController()
        XCTAssertEqual(controller.availableSDILinks, [.single, .dual, .quad])
    }

    // MARK: The withdrawn 8-bit RGB option

    /// SDI has no 8-bit RGB mapping, so the option is gone. A stored choice of
    /// it must land on 10-bit RGB — the nearest thing that works — rather than
    /// falling back to the 4:2:2 default, which reads as the app forgetting.
    func testStoredEightBitRGBMigratesToTenBit() {
        XCTAssertEqual(DeckLinkPixelFormat.migrating(storedRawValue: 2), .rgb10)
        XCTAssertEqual(DeckLinkPixelFormat.migrating(storedRawValue: 0), .yuv8)
        XCTAssertEqual(DeckLinkPixelFormat.migrating(storedRawValue: 3), .rgb10)
        XCTAssertNil(DeckLinkPixelFormat.migrating(storedRawValue: 99))
    }

    // MARK: Fill Frame

    /// A Flat on 1080p letterboxes by 21 px when fitting; Fill Frame has to
    /// reach the card on every start and live, and be remembered.
    func testFillFrameReachesTheCardLiveAndOnEveryStart() {
        let (controller, output) = makeStreamingController()
        XCTAssertEqual(output.fillsFrame, false, "the card is told on start, fitting by default")
        controller.fillsFrame = true
        XCTAssertEqual(output.fillsFrame, true, "live, without reopening")
        controller.stop()
        controller.start()
        XCTAssertEqual(output.fillsFrame, true)
        let defaults = UserDefaults(suiteName: suiteName)!
        XCTAssertTrue(defaults.bool(forKey: "alphadcp.decklink.fillsFrame"))
        let reopened = DeckLinkOutputController(output: FakeOutput(), defaults: defaults)
        XCTAssertTrue(reopened.fillsFrame)
    }

    // MARK: Audio offset typed to the millisecond

    func testATypedOffsetIsKeptToTheMillisecondAndStored() {
        let (controller, _) = makeStreamingController()
        controller.audioOffsetMs = 37
        XCTAssertEqual(controller.audioOffsetMs, 37)
        let defaults = UserDefaults(suiteName: suiteName)!
        XCTAssertEqual(defaults.integer(forKey: "alphadcp.decklink.audioOffsetMs"), 37)
    }

    /// Past the one second the card's trim and the Mac's delay line can hold,
    /// the menu must not go on showing a value nobody applies.
    func testAnOffsetPastOneSecondIsClamped() {
        let (controller, _) = makeStreamingController()
        controller.audioOffsetMs = 5000
        XCTAssertEqual(controller.audioOffsetMs, 1000)
        controller.audioOffsetMs = -5000
        XCTAssertEqual(controller.audioOffsetMs, controller.embedAudio ? -1000 : 0)
    }

    /// Not embedding, the offset holds the Mac's own sound back, which cannot
    /// be brought forward: a −200 from an embedded session becomes 0, shown.
    func testLeavingEmbeddedAudioDropsANegativeOffset() {
        let (controller, _) = makeStreamingController()
        controller.embedAudio = true
        controller.audioOffsetMs = -200
        XCTAssertEqual(controller.audioOffsetMs, -200)
        controller.embedAudio = false
        XCTAssertEqual(controller.audioOffsetMs, 0)
        controller.audioOffsetMs = 37
        XCTAssertEqual(controller.audioOffsetMs, 37)
    }

    /// An out-of-range value left in the preferences is read back clamped.
    func testAStoredOffsetIsReadBackClamped() {
        suiteName = "DeckLinkOutputSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(false, forKey: "alphadcp.decklink.embedAudio")
        defaults.set(-300, forKey: "alphadcp.decklink.audioOffsetMs")
        let controller = DeckLinkOutputController(output: FakeOutput(), defaults: defaults)
        XCTAssertEqual(controller.audioOffsetMs, 0)
    }

    func testEightBitRGBIsNoLongerOffered() {
        XCTAssertFalse(DeckLinkPixelFormat.allCases.contains { $0.rawValue == 2 })
        XCTAssertFalse(DeckLinkPixelFormat.allCases.contains { $0.label.contains("RGB 8") })
    }
}
