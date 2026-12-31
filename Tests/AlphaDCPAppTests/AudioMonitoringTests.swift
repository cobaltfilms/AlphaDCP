import XCTest
import AlphaSubCore
import AlphaSubVideo
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// The audio meters' panel and what it controls (GitHub issues
/// cobaltfilms/AlphaDCP#24, #27, #28): solo for listening only and what
/// reaches each output, the source labels, where the meters sit and how big
/// they get, when they run, and the routing command. Nothing here opens an
/// audio device: the Mac's output is an offline one.
@MainActor
final class AudioMonitoringTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var model: AlphaDCPModel!

    override func setUp() async throws {
        suiteName = "AudioMonitoringTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        model = nil
    }

    private func mix(_ matrix: AudioRoutingMatrix, _ frame: [Float]) -> [Float] {
        var out = [Float](repeating: .nan, count: matrix.outputs)
        frame.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d in
                matrix.apply(source: s.baseAddress!, sourceChannels: frame.count, frameCount: 1,
                             into: d.baseAddress!)
            }
        }
        return out
    }

    // MARK: Solo

    func testSoloLetsTheSoloedChannelsThroughAndSilencesTheRest() {
        let solo = MonitorSolo()
        let direct = AudioRoutingMatrix.direct(outputs: 6, sources: 6)
        XCTAssertEqual(solo.applied(to: direct), direct, "no solo: the routing as it is")

        solo.toggle(2)
        XCTAssertEqual(mix(solo.applied(to: direct), [1, 1, 1, 1, 1, 1]), [0, 0, 1, 0, 0, 0])
        solo.toggle(4)
        XCTAssertEqual(mix(solo.applied(to: direct), [1, 1, 1, 1, 1, 1]), [0, 0, 1, 0, 1, 0])
        solo.toggle(2)
        XCTAssertEqual(solo.channels, [4], "a second click takes the solo off")
    }

    func testOptionClickSolosOnlyThatChannelAndAgainClearsIt() {
        let solo = MonitorSolo()
        solo.toggle(0); solo.toggle(1)
        solo.toggle(2, exclusive: true)
        XCTAssertEqual(solo.channels, [2])
        solo.toggle(2, exclusive: true)
        XCTAssertFalse(solo.isActive)
    }

    func testAnotherCompositionClearsTheSoloAndTheSameOneKeepsIt() {
        let solo = MonitorSolo()
        let first = UUID(), second = UUID()
        solo.follow(first)
        solo.toggle(2)
        solo.follow(first)
        XCTAssertTrue(solo.isSoloed(2), "the same composition reloaded (a reel edit) keeps it")
        solo.follow(second)
        XCTAssertFalse(solo.isActive, "another composition starts with nothing soloed")
        solo.toggle(1)
        solo.follow(nil)
        XCTAssertFalse(solo.isActive, "closing what was playing clears it")
    }

    func testStoppingPlaybackClearsTheSolo() {
        model = AlphaDCPModel()
        model.monitorSolo.follow(UUID())
        model.monitorSolo.toggle(3)
        model.stopDCPPlayback()
        XCTAssertFalse(model.monitorSolo.isActive)
    }

    /// A model playing an 8-channel package through `applyAudioRouting`
    /// itself — the function every routing, device, trim and solo change
    /// calls — with an offline output standing in for the interface (it is
    /// the one `applyAudioRouting` keeps: same device, width and rate), and a
    /// spy where the re-read of the sound would be.
    private func playingModel(decoded: (Int) -> Int = { $0 },
                              prepare: (AlphaDCPModel) -> Void = { _ in }) throws -> (output: MultichannelMonitorOutput, reads: () -> [Int]) {
        model = AlphaDCPModel()
        // Before the sound is in: a new project takes it out of the player.
        prepare(model)
        // The offline output is kept only if it matches the chosen device;
        // with an interface chosen in Settings a real one would be opened.
        try XCTSkipIf(model.availableOutputUID != nil, "an interface is chosen in Settings on this Mac")
        let url = URL(fileURLWithPath: "/nowhere/composition.wav")
        model.referenceMediaURL = url
        model.referenceSampleRate = (url, 48_000)
        model.playingPackageChannels = 8
        model.decodedSourceChannels = decoded(model.requiredSourceChannels(packageChannels: 8))
        let output = MultichannelMonitorOutput.offline(
            outputs: model.macOutputChannelCount,
            matrix: AudioRoutingMatrix.direct(outputs: model.macOutputChannelCount, sources: 8))
        model.playbackEngine.monitorOutput = output
        var reads: [Int] = []
        model.reextractAudio = { reads.append($0) }
        model.applyAudioRouting()
        return (output, { reads })
    }

    /// Lets the routing observer, which runs on the next turn of the main
    /// run loop, see a change.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// The solo is applied to what an output is handed, never to what is
    /// kept: the destination's stored routing, the project, and with them
    /// everything an export, a hash or a QC measurement reads.
    func testASoloChangesNeitherTheStoredRoutingNorTheProject() throws {
        let (output, _) = try playingModel(prepare: {
            $0.createProject(title: "Solo", profile: .smpte422, fps: 25)
        })
        let project = try XCTUnwrap(model.project)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(project)
        let stored = try XCTUnwrap(model.currentMacMatrix())
        let settingsKeys = UserDefaults.standard.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("alphadcp.") }.mapValues { "\($0)" }

        model.monitorSolo.toggle(0)
        model.applyAudioRouting()
        settle()

        XCTAssertEqual(output.currentMatrix.heardSources.subtracting([0]), [],
                       "the interface is handed the solo")
        XCTAssertEqual(model.currentMacMatrix(), stored, "the stored routing is not")
        XCTAssertEqual(UserDefaults.standard.dictionaryRepresentation()
                        .filter { $0.key.hasPrefix("alphadcp.") }.mapValues { "\($0)" }, settingsKeys,
                       "nothing about the solo is written to the settings")
        XCTAssertEqual(try encoder.encode(XCTUnwrap(model.project)), encoded,
                       "the project — what is exported and hashed — does not know about the solo")
        XCTAssertFalse(model.isDirty, "a solo is not an edit")
        model.playbackEngine.monitorOutput = nil
    }

    // MARK: A solo never re-reads the sound

    /// Whatever the channel, a solo click only swaps a matrix: the re-read
    /// is never called, the item is never replaced.
    func testASoloClickNeverReReadsTheSoundOrReplacesTheItem() throws {
        let (output, reads) = try playingModel()
        let url = model.referenceMediaURL
        let readable = model.monitorSolo.readableChannels
        for channel in 0..<8 {
            model.monitorSolo.toggle(channel, exclusive: true)
            settle()
            model.applyAudioRouting()
            model.monitorSolo.toggle(channel)
            model.monitorSolo.toggle(channel)
            settle()
        }
        model.monitorSolo.clear()
        settle()
        XCTAssertEqual(reads(), [], "no solo click re-reads the sound")
        XCTAssertEqual(model.referenceMediaURL, url, "the player's item is the one it was")
        XCTAssertTrue(model.playbackEngine.monitorOutput === output, "the output is the same one")
        XCTAssertEqual(model.monitorSolo.readableChannels, readable)
        model.playbackEngine.monitorOutput = nil
    }

    /// A channel the decode for this routing did not read cannot be soloed;
    /// Read All Channels is the operator's own act, through the same re-read
    /// a routing that needs more channels uses.
    func testAChannelThatWasNotReadCannotBeSoloedUntilReadAllChannels() throws {
        let (_, reads) = try playingModel(decoded: { _ in 6 })
        XCTAssertEqual(model.monitorSolo.readableChannels, 6)
        model.monitorSolo.toggle(6)
        XCTAssertFalse(model.monitorSolo.isActive, "HI was not read: no solo, and nothing read")
        settle()
        XCTAssertTrue(reads().allSatisfy { $0 == model.requiredSourceChannels(packageChannels: 8) },
                      "only the routing's own needs, never the solo's")
        let before = reads().count

        model.readAllChannels()
        XCTAssertEqual(reads().count, before + 1)
        XCTAssertEqual(reads().last, 8, "every channel of the package")

        // Read: the next routing pass makes every channel soloable.
        model.decodedSourceChannels = 8
        model.applyAudioRouting()
        XCTAssertNil(model.monitorSolo.readableChannels.flatMap { $0 < 8 ? $0 : nil })
        model.monitorSolo.toggle(6)
        XCTAssertTrue(model.monitorSolo.isSoloed(6))
        model.readAllChannels()
        XCTAssertEqual(reads().count, before + 1, "nothing more to read")
        model.playbackEngine.monitorOutput = nil
    }

    /// A routing change made while the next composition extracts must not
    /// run the previous composition's re-read (it would load that sound
    /// under the new picture) — but the sound still loaded keeps its
    /// package's width until the new one replaces it.
    func testANewCompositionForgetsThePreviousReReadButNotTheLoadedSound() throws {
        let (_, reads) = try playingModel(decoded: { _ in 6 })
        let baseline = reads().count
        let width = try XCTUnwrap(model.currentMacMatrix()).sources
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Next", reels: [])
        for _ in 0..<2 {   // another composition, then the same one again
            model.startDCPPlayback(composition: composition)
            XCTAssertNil(model.reextractAudio, "the previous re-read cannot be called")
            XCTAssertEqual(model.routedSourceChannels, 8, "the loaded sound is still the package's")
            XCTAssertEqual(model.decodedSourceChannels, 6)
            XCTAssertEqual(model.currentMacMatrix()?.sources, width)
            model.applyAudioRouting()
            model.readAllChannels()
            XCTAssertEqual(model.monitorSolo.unreadChannels, 6..<8)
        }
        XCTAssertEqual(reads().count, baseline, "nothing re-read under the new id")
        model.stopDCPPlayback()
        model.playbackEngine.monitorOutput = nil
    }

    /// A narrower reload (a reel edit after Read All Channels) drops a solo
    /// on a channel it no longer carries, and says so to the outputs.
    func testASoloOnAChannelNoLongerReadIsDropped() throws {
        let (output, _) = try playingModel(decoded: { _ in 8 })
        model.monitorSolo.toggle(6)
        model.applyAudioRouting()
        XCTAssertEqual(output.currentMatrix.heardSources.subtracting([6]), [])

        model.decodedSourceChannels = 6
        model.applyAudioRouting()
        XCTAssertFalse(model.monitorSolo.isActive, "HI is no longer read: its solo goes")
        settle()   // the observer re-applies the routing with no solo
        XCTAssertEqual(output.currentMatrix, model.currentMacMatrix().map { m in
            var fitted = m
            fitted.resize(outputs: output.outputChannels, sources: m.sources)
            return fitted
        })
        XCTAssertEqual(model.deckLink.soloedSources, [])
        XCTAssertEqual(model.monitorSolo.listening.auditioned, [])
        model.playbackEngine.monitorOutput = nil
    }

    func testSetReadableChannelsKeepsOnlyTheSolosStillRead() {
        let solo = MonitorSolo()
        solo.toggle(1); solo.toggle(6); solo.toggle(7)
        solo.setReadableChannels(7, of: 8)
        XCTAssertEqual(solo.channels, [1, 6])
        XCTAssertEqual(solo.unreadChannels, 7..<8, "from the package's count, not from the bars")
        solo.setReadableChannels(nil, of: nil)
        XCTAssertEqual(solo.unreadChannels, 0..<0)
    }

    /// Read All Channels waits during shuttle and reverse, and is pressed
    /// once while a re-read runs.
    func testReadAllChannelsWaitsForShuttleAndForARereadUnderWay() throws {
        let (_, reads) = try playingModel(decoded: { _ in 6 })
        let before = reads().count
        model.monitorSolo.setShuttling(true)
        model.readAllChannels()
        XCTAssertEqual(reads().count, before, "not during shuttle or reverse")
        model.monitorSolo.setShuttling(false)

        model.isReloadingAudio = true
        XCTAssertTrue(model.monitorSolo.isReadingChannels, "the button shows it is busy")
        model.readAllChannels()
        XCTAssertEqual(reads().count, before, "not twice")
        model.isReloadingAudio = false
        XCTAssertFalse(model.monitorSolo.isReadingChannels)
        model.readAllChannels()
        XCTAssertEqual(reads().count, before + 1)
        model.playbackEngine.monitorOutput = nil
    }

    /// The card is listened to as well: it is handed the same solo, and its
    /// routing hears nothing else.
    func testTheSDIOutputIsHandedTheSolo() {
        model = AlphaDCPModel()
        let deckLink = model.deckLink
        deckLink.packageChannels = 6
        let unsoloed = deckLink.sdiMatrix
        XCTAssertEqual(unsoloed, deckLink.sdiRouting)
        deckLink.soloedSources = [2]
        XCTAssertTrue(deckLink.sdiMatrix.heardSources.isSubset(of: [2]))
        deckLink.soloedSources = []
        XCTAssertEqual(deckLink.sdiMatrix, unsoloed)
    }

    // MARK: What reaches each output — through the function the app calls

    /// 8 channels (5.1 + HI + VI-N) folded to stereo: HI is in no output.
    private func stereoFold() -> AudioRoutingMatrix {
        var m = AudioRoutingMatrix(outputs: 2, sources: 8)
        m.setGain(1, output: 0, source: 0)
        m.setGain(1, output: 1, source: 1)
        m.setGainDB(-3, output: 0, source: 2)
        m.setGainDB(-3, output: 1, source: 2)
        m.setGainDB(-3, output: 0, source: 4)
        m.setGainDB(-3, output: 1, source: 5)
        return m
    }

    func testTheMacOutputIsHandedTheSoloAndAnUnroutedSoloIsAuditioned() {
        model = AlphaDCPModel()
        model.playingPackageChannels = 8
        let fold = stereoFold()
        let output = MultichannelMonitorOutput.offline(outputs: 2, matrix: fold)

        model.handOverMonitoring(macRouting: fold, to: output)
        XCTAssertEqual(output.currentMatrix, fold, "no solo: the routing as stored")

        model.monitorSolo.toggle(2)
        model.handOverMonitoring(macRouting: fold, to: output)
        XCTAssertEqual(output.currentMatrix, fold.soloing([2]), "a routed solo is solo in place")
        XCTAssertEqual(model.monitorSolo.listening.auditioned, [])

        // HI alone: the stereo fold sends it nowhere.
        model.monitorSolo.toggle(6, exclusive: true)
        model.handOverMonitoring(macRouting: fold, to: output)
        XCTAssertEqual(output.currentMatrix.heardSources, [6])
        let c = Float(pow(10, -3.0 / 20))
        let heard = mix(output.currentMatrix, [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.5, 0.1])
        XCTAssertEqual(heard[0], 0.5 * c, accuracy: 0.0001, "heard on outputs 1 and 2 at −3 dB, and nothing else")
        XCTAssertEqual(heard[1], 0.5 * c, accuracy: 0.0001)
        XCTAssertEqual(model.monitorSolo.listening.path, .mac)
        XCTAssertEqual(model.monitorSolo.listening.auditioned, [6])
        XCTAssertTrue(model.monitorSolo.listening.isApplied, "paused: the next play hears it")

        // The card is handed the same solo, never the audition.
        let deckLink = model.deckLink
        XCTAssertEqual(deckLink.packageChannels, 8)
        XCTAssertEqual(deckLink.soloedSources, [6])
        XCTAssertEqual(deckLink.sdiMatrix, deckLink.sdiRouting.soloing([6]))
        XCTAssertEqual(deckLink.sdiMatrix.heardSources, deckLink.sdiRouting.heardSources.intersection([6]),
                       "on the card an unrouted solo stays silent")

        // The meters' solo buttons know what the routing reaches.
        XCTAssertEqual(model.audioMeters.routing?.heardSources, fold.heardSources)

        model.monitorSolo.clear()
        model.handOverMonitoring(macRouting: fold, to: output)
        XCTAssertEqual(output.currentMatrix, fold)
        XCTAssertEqual(deckLink.sdiMatrix, deckLink.sdiRouting)
    }

    /// A channel routed past the interface's last output reaches nothing,
    /// and is auditioned like any other.
    func testARoutingWiderThanTheInterfaceIsFittedBeforeTheAudition() {
        model = AlphaDCPModel()
        model.playingPackageChannels = 6
        let direct = AudioRoutingMatrix.direct(outputs: 6, sources: 6)
        let output = MultichannelMonitorOutput.offline(outputs: 2, matrix: direct)
        model.monitorSolo.toggle(3)
        model.handOverMonitoring(macRouting: direct, to: output)
        XCTAssertEqual(model.monitorSolo.listening.auditioned, [3])
        let c = Float(pow(10, -3.0 / 20))
        let heard = mix(output.currentMatrix, [0, 0, 0, 0.25, 0, 0])
        XCTAssertEqual(heard[0], 0.25 * c, accuracy: 0.0001)
        XCTAssertEqual(heard[1], 0.25 * c, accuracy: 0.0001)
    }

    func testAnAuditionIntoMutedOutputsSaysSo() {
        var fold = stereoFold()
        fold.mutedOutputs = [0, 1]
        let listening = MonitorSolo.listening(soloed: [6], cardCarriesSound: false, macRouting: fold,
                                              cardRouting: nil, direction: .forward, rate: 1)
        XCTAssertEqual(listening.auditioned, [6])
        XCTAssertTrue(listening.auditionMuted, "outputs 1–2 are muted: the panel says so")
        fold.mutedOutputs = []
        XCTAssertFalse(MonitorSolo.listening(soloed: [6], cardCarriesSound: false, macRouting: fold,
                                             cardRouting: nil, direction: .forward, rate: 1).auditionMuted)
    }

    // MARK: Whether the solo is heard

    func testASoloIsNotAppliedInShuttleOrReverseOnTheMac() {
        func heard(_ direction: PlaybackDirection, _ rate: Float) -> Bool {
            MonitorSolo.listening(soloed: [2], cardCarriesSound: false, macRouting: stereoFold(),
                                  cardRouting: nil, direction: direction, rate: rate).isApplied
        }
        XCTAssertTrue(heard(.forward, 1))
        XCTAssertTrue(heard(.paused, 0), "paused: it is what the next play hears")
        XCTAssertFalse(heard(.forwardFast, 2), "shuttle plays the player's own full mix")
        XCTAssertFalse(heard(.forward, 1.5))
        XCTAssertFalse(heard(.reverse, -1))
        XCTAssertFalse(heard(.reverseFast, -2))
    }

    func testASoloWithNoRoutedOutputIsNotApplied() {
        let none = MonitorSolo.listening(soloed: [2], cardCarriesSound: false, macRouting: nil,
                                         cardRouting: nil, direction: .forward, rate: 1)
        XCTAssertEqual(none.path, .player)
        XCTAssertFalse(none.isApplied, "the interface did not open: the player's own sound is heard")
        let nothingSoloed = MonitorSolo.listening(soloed: [], cardCarriesSound: false, macRouting: nil,
                                                  cardRouting: nil, direction: .reverse, rate: -1)
        XCTAssertTrue(nothingSoloed.isApplied, "no solo is never shown as not applied")
    }

    /// The card carries the sound: its routing decides what a solo reaches,
    /// at any speed, and an unrouted solo is silent there, never auditioned.
    func testOnTheCardTheSDIRoutingDecides() {
        var card = AudioRoutingMatrix.direct(outputs: 8, sources: 8)
        card.setGain(0, output: 3, source: 3)  // LFE not sent to SDI
        let listening = MonitorSolo.listening(soloed: [2, 3], cardCarriesSound: true,
                                              macRouting: stereoFold(), cardRouting: card,
                                              direction: .reverse, rate: -1)
        XCTAssertEqual(listening.path, .card)
        XCTAssertTrue(listening.isApplied)
        XCTAssertEqual(listening.silentOnCard, [3])
        XCTAssertEqual(listening.auditioned, [], "the card's routing is not bent")
    }

    /// Through the model, as the transport and the routing call it.
    func testTheModelPublishesWhetherTheSoloIsHeard() {
        model = AlphaDCPModel()
        model.playingPackageChannels = 8
        model.monitorSolo.toggle(2)
        model.refreshSoloListening()
        XCTAssertEqual(model.monitorSolo.listening.path, .player)
        XCTAssertFalse(model.monitorSolo.listening.isApplied)

        model.playbackEngine.monitorOutput = .offline(outputs: 2, matrix: stereoFold())
        model.refreshSoloListening()
        XCTAssertEqual(model.monitorSolo.listening.path, .mac)
        XCTAssertTrue(model.monitorSolo.listening.isApplied, "paused, with a routed output")
        model.playbackEngine.monitorOutput = nil
    }

    // MARK: Source labels

    func testSourceLabelsFollowTheRoutingWindowsLayout() {
        func labels(_ n: Int, _ layout: DCPChannelLayout? = nil) -> [String] {
            AudioMeterBridge.sourceLabels(channelCount: n, layout: layout ?? .likely(channelCount: n))
        }
        XCTAssertEqual(labels(6), ["L", "R", "C", "LFE", "Ls", "Rs"])
        XCTAssertEqual(labels(8), ["L", "R", "C", "LFE", "Ls", "Rs", "HI", "VI-N"],
                       "D-Cinema order, accessibility after the bed")
        XCTAssertEqual(labels(2), ["L", "R"])
        XCTAssertEqual(labels(3, DCPChannelLayout(name: "x", channels: [.left, .unused, .centre])),
                       ["L", "2", "C"], "a channel the layout does not name keeps its number")
        XCTAssertEqual(labels(20).suffix(2), ["19", "20"])
    }

    // MARK: Placement

    func testAFoldedInspectorPutsTheMetersBesideTheViewer() {
        XCTAssertEqual(AudioMeterPlacement.default, .viewer, "a station that never chose keeps today's place")
        XCTAssertEqual(AudioMeterPlacement.effective(chosen: .inspector, inspectorFolded: false), .inspector)
        XCTAssertEqual(AudioMeterPlacement.effective(chosen: .inspector, inspectorFolded: true), .viewer,
                       "a lit toggle never means meters nowhere")
        XCTAssertEqual(AudioMeterPlacement.effective(chosen: .viewer, inspectorFolded: true), .viewer)
        XCTAssertEqual(AudioMeterPlacement.effective(chosen: .viewer, inspectorFolded: false), .viewer)
    }

    func testTheInspectorUnfoldsForTheMetersAndFoldsBackAsItWasFound() {
        var fold = InspectorMeterFold()
        // Folded; the meters are turned on at the bottom of the inspector.
        XCTAssertEqual(fold.metersChanged(shown: true, placement: .inspector, inspectorFolded: true), false)
        fold.inspectorFoldChanged(to: false)
        XCTAssertTrue(fold.unfoldedForMeters)
        // Off again: folded back.
        XCTAssertEqual(fold.metersChanged(shown: false, placement: .inspector, inspectorFolded: false), true)
        fold.inspectorFoldChanged(to: true)
        XCTAssertFalse(fold.unfoldedForMeters)

        // On, then the place switched back beside the viewer: folded back too.
        XCTAssertEqual(fold.metersChanged(shown: true, placement: .inspector, inspectorFolded: true), false)
        fold.inspectorFoldChanged(to: false)
        XCTAssertEqual(fold.metersChanged(shown: true, placement: .viewer, inspectorFolded: false), true)
        fold.inspectorFoldChanged(to: true)

        // Choosing the inspector while the meters are on unfolds it as well.
        XCTAssertEqual(fold.metersChanged(shown: true, placement: .inspector, inspectorFolded: true), false)
    }

    func testAnInspectorTheOperatorTouchedIsTheirs() {
        var fold = InspectorMeterFold()
        XCTAssertEqual(fold.metersChanged(shown: true, placement: .inspector, inspectorFolded: true), false)
        fold.inspectorFoldChanged(to: false)
        // Folded and unfolded again by hand.
        fold.inspectorFoldChanged(to: true)
        fold.inspectorFoldChanged(to: false)
        XCTAssertNil(fold.metersChanged(shown: false, placement: .inspector, inspectorFolded: false),
                     "not folded behind the operator's back")

        // Found unfolded: never folded by the meters.
        var open = InspectorMeterFold()
        XCTAssertNil(open.metersChanged(shown: true, placement: .inspector, inspectorFolded: false))
        XCTAssertNil(open.metersChanged(shown: false, placement: .inspector, inspectorFolded: false))
        XCTAssertNil(open.metersChanged(shown: true, placement: .viewer, inspectorFolded: true),
                     "beside the viewer, the inspector's fold is not the meters' business")
    }

    func testResetLayoutPutsTheMetersBackBesideTheViewer() {
        let store = WindowLayoutStore(defaults: defaults, notifications: NotificationCenter())
        defaults.set(AudioMeterPlacement.inspector.rawValue, forKey: PanelVisibilityKey.audioMetersPlacement)
        store.reset()
        XCTAssertNil(defaults.object(forKey: PanelVisibilityKey.audioMetersPlacement))
    }

    // MARK: Size

    func testBesideTheViewerTheBanksNarrowThenScrollAndNeverPushTheViewer() {
        typealias P = AudioMeterPanel
        let full = AudioMeterBridge.Shape(sources: 16, outputs: 16)
        let roomy = P.verticalLayout(for: full, maxWidth: 2000)
        XCTAssertEqual(roomy.band, P.idealColumn)
        XCTAssertFalse(roomy.scrolls)
        for room in [600, 450, 380, 300, 200, 90] as [CGFloat] {
            let layout = P.verticalLayout(for: full, maxWidth: room)
            XCTAssertLessThanOrEqual(layout.extent, max(P.minimumVerticalWidth, room), "room \(room)")
            XCTAssertGreaterThanOrEqual(layout.band, P.minimumColumn)
            XCTAssertLessThanOrEqual(layout.band, P.idealColumn)
        }
        XCTAssertFalse(P.verticalLayout(for: full, maxWidth: 400).scrolls, "narrower columns first")
        XCTAssertTrue(P.verticalLayout(for: full, maxWidth: 300).scrolls, "then scrolling")
        XCTAssertEqual(P.verticalLayout(for: .init(sources: 2, outputs: 2), maxWidth: 2000).extent,
                       P.minimumVerticalWidth, "never under its own minimum")
        XCTAssertLessThanOrEqual(P.verticalWidth(for: full, playerWidth: 1000), 400,
                                 "at most 40 % of the player")
    }

    func testInTheInspectorTheRowsNarrowThenScrollAndLeaveThePaneItsContent() {
        typealias P = AudioMeterPanel
        let full = AudioMeterBridge.Shape(sources: 16, outputs: 16)
        XCTAssertEqual(P.horizontalLayout(for: full, maxHeight: 2000).band, P.idealRow)
        for room in [500, 400, 340, 250, 150, 60] as [CGFloat] {
            let layout = P.horizontalLayout(for: full, maxHeight: room)
            XCTAssertLessThanOrEqual(layout.extent, max(P.minimumHorizontalHeight, room), "room \(room)")
            XCTAssertGreaterThanOrEqual(layout.band, P.minimumRow)
        }
        XCTAssertFalse(P.horizontalLayout(for: full, maxHeight: 340).scrolls)
        XCTAssertTrue(P.horizontalLayout(for: full, maxHeight: 250).scrolls)
        XCTAssertEqual(P.horizontalLimit(paneHeight: 900), 405, "45 % of the pane")
        XCTAssertEqual(P.horizontalLimit(paneHeight: 200), P.minimumHorizontalHeight)
    }

    // MARK: Running only while seen

    func testTheMetersAreReadOnlyWhileOneIsOnScreen() {
        let engine = PlaybackEngine()
        let bridge = AudioMeterBridge()
        bridge.attach(to: engine)
        XCTAssertFalse(bridge.isRunning, "attached, but nothing on screen: no timer, no pull")
        XCTAssertNotNil(engine.audioMeterSink, "the tap's sink stays: no change to the audio graph")
        let inViewer = UUID(), tornOff = UUID()
        bridge.addViewer(inViewer)
        XCTAssertTrue(bridge.isRunning)
        bridge.addViewer(tornOff)
        bridge.removeViewer(inViewer)
        XCTAssertTrue(bridge.isRunning, "one meter still on screen")
        bridge.removeViewer(tornOff)
        XCTAssertFalse(bridge.isRunning)
        bridge.removeViewer(tornOff)
        XCTAssertFalse(bridge.isRunning, "a second disappearance is harmless")
        bridge.addViewer(inViewer)
        XCTAssertTrue(bridge.isRunning, "back on screen: running again")
        bridge.detach()
        XCTAssertFalse(bridge.isRunning)
        XCTAssertNil(engine.audioMeterSink)
    }

    // MARK: Routing from the meters

    /// A torn-off meters window holds its registration until it closes,
    /// whatever its view does.
    func testATornOffMetersWindowStopsTheTimerWhenItCloses() throws {
        model = AlphaDCPModel()
        model.audioMeters.attach(to: model.playbackEngine)
        let panels = DetachedPanelController()
        let tearOff = try XCTUnwrap(AudioMeterPanel.detachAction(panels: panels, model: model, openRouting: {}))
        XCTAssertFalse(model.audioMeters.isRunning)
        tearOff()
        XCTAssertTrue(panels.isDetached(PlayerArea.metersPanelID))
        XCTAssertTrue(model.audioMeters.isRunning, "registered by the window")
        panels.reattach(id: PlayerArea.metersPanelID)
        XCTAssertFalse(panels.isDetached(PlayerArea.metersPanelID))
        XCTAssertFalse(model.audioMeters.isRunning, "the window's close ends it")
        model.audioMeters.detach()
    }

    func testTheMetersOpenTheAudioRoutingWindow() {
        var opened: [String] = []
        AudioMeterCommands.openRouting { opened.append($0) }
        XCTAssertEqual(opened, [AlphaDCPApp.audioRoutingWindowID],
                       "the window the Window menu's Audio Routing opens, not a second one")
    }
}
