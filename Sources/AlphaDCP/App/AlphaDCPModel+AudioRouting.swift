import Foundation
import Combine
import AVFoundation
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubVideo
import AlphaDCPKit

// MARK: - The routing, applied to what is playing
//
// The sound of a composition is decoded with as many of its channels as any
// routing wants to hear, and played on the chosen interface through
// `MultichannelMonitorOutput` with the Mac's routing; the SDI output applies
// its own routing to the same channels (DeckLinkOutputController). Changing a
// crosspoint is heard at once. Asking for a channel that was not decoded
// re-reads the sound, keeping the position.
//
// A solo (`MonitorSolo`) is applied here, to the matrix each output is handed,
// and only there: the routing each destination keeps and everything an export
// reads stay as they were. On the Mac's output a soloed channel the routing
// sends nowhere is auditioned on outputs 1–2. A solo ONLY swaps a matrix: it
// never decides what is decoded, never re-reads the sound, never replaces the
// player's item. A channel the decode did not read cannot be soloed; Read All
// Channels (`readAllChannels`) is the operator's own act, through the same
// re-read a routing that needs more channels uses.

extension AlphaDCPModel {

    /// The Mac's destination: the interface chosen in Settings if it is
    /// connected, otherwise the system's default output.
    var macRoutingDestination: DCPAudioRoutingSettings.Destination {
        .mac(availableOutputUID)
    }

    var availableOutputUID: String? {
        DCPMonitoringSettings.shared.audioOutputDeviceUID.flatMap {
            DCPAudioDevices.isAvailable($0) ? $0 : nil
        }
    }

    /// How many outputs the Mac's destination has.
    var macOutputChannelCount: Int {
        let uid = availableOutputUID ?? AudioOutputDevices.defaultOutputUID()
        return uid.flatMap(AudioOutputDevices.device(uid:))?.outputChannels ?? 2
    }

    /// The SDI output carries sound — or is set up to, so a composition
    /// opened before the card starts is decoded wide enough for it.
    var sdiCarriesSound: Bool {
        deckLink.embedAudio && deckLink.selectedDeviceID != nil
    }

    /// How many of the package's channels have to be decoded so that every
    /// routing in use hears what it asks for.
    func requiredSourceChannels(packageChannels: Int) -> Int {
        let routing = DCPAudioRoutingSettings.shared
        let mac = routing.matrix(for: macRoutingDestination, outputs: macOutputChannelCount,
                                 sourceChannels: packageChannels).requiredSourceChannels
        let sdi = sdiCarriesSound
            ? routing.matrix(for: .sdi, outputs: routing.sdiChannels,
                             sourceChannels: packageChannels).requiredSourceChannels
            : 0
        return max(1, min(packageChannels, max(mac, sdi)))
    }

    /// How many channels what is playing has: the package's, or — for a
    /// video or a sound file opened as such — the file's own.
    var routedSourceChannels: Int? {
        if let playingPackageChannels { return playingPackageChannels }
        let own = playbackEngine.audioChannelCount
        return own > 0 ? own : nil
    }

    /// The Mac's routing for what is playing now.
    func currentMacMatrix() -> AudioRoutingMatrix? {
        guard let packageChannels = routedSourceChannels else { return nil }
        return DCPAudioRoutingSettings.shared.matrix(for: macRoutingDestination,
                                                     outputs: macOutputChannelCount,
                                                     sourceChannels: packageChannels)
    }

    /// Opens, updates or replaces the routed output for what is loaded.
    /// Called after every load and whenever a routing, the device or the trim
    /// changes.
    func applyAudioRouting() {
        observeAudioRouting()
        guard let url = referenceMediaURL, let matrix = currentMacMatrix() else {
            playbackEngine.monitorOutput = nil
            audioMeters.setRouting(nil)
            // Nothing that can be soloed or read again: no sound (a silent
            // transport, an emptied player).
            monitorSolo.setReadableChannels(nil, of: nil)
            publishSoloListening(macRouting: nil)
            return
        }
        // What is handed to the interface carries the solo; what is kept
        // does not (`handOverMonitoring`).
        let heard = monitorSolo.applied(to: matrix, auditioning: true)
        let uid = availableOutputUID
        let outputs = macOutputChannelCount
        // The output is opened at the file's own rate: the tap hands over
        // samples at that rate, and one opened at another would refuse them
        // (AVPlayer's own output is heard then). Read once per file — this
        // runs for every step of the trim slider.
        let rate: Double
        if let cached = referenceSampleRate, cached.url == url {
            rate = cached.rate
        } else {
            rate = (try? AVAudioFile(forReading: url).fileFormat.sampleRate) ?? 48_000
            referenceSampleRate = (url, rate)
        }
        if let current = playbackEngine.monitorOutput,
           current.deviceUID == uid,
           current.outputChannels == outputs,
           current.openedSampleRate == rate {
            // Handed over below.
        } else {
            do {
                playbackEngine.monitorOutput = try MultichannelMonitorOutput(
                    deviceUID: uid, outputs: outputs, matrix: heard, sampleRate: rate)
                audioRoutingError = nil
            } catch {
                // AVPlayer's own output is what is heard then — a fold, but
                // sound, rather than silence with a reason nobody sees.
                playbackEngine.monitorOutput = nil
                let message = error.localizedDescription
                if audioRoutingError != message {
                    audioRoutingError = message
                    warn(message, duration: 8)
                }
            }
        }
        playbackEngine.monitorOutput?.setMasterGainDB(DCPMonitoringSettings.shared.monitorGainDB)
        handOverMonitoring(macRouting: matrix, to: playbackEngine.monitorOutput,
                           deviceName: (uid ?? AudioOutputDevices.defaultOutputUID())
                               .flatMap(AudioOutputDevices.device(uid:))?.name)

        // A routing that now listens to a channel that was not decoded.
        if let packageChannels = playingPackageChannels,
           let decoded = decodedSourceChannels,
           requiredSourceChannels(packageChannels: packageChannels) > decoded {
            reextractAudio?(requiredSourceChannels(packageChannels: packageChannels))
        }
    }

    /// Hands each listened output what it plays, from the stored Mac routing
    /// `macRouting`: the Mac's `output` that routing with the solo in it, and
    /// any soloed channel it sends nowhere auditioned on outputs 1–2; the
    /// card its own routing with the solo and no audition. Then tells the
    /// meters and the solo what is heard. `applyAudioRouting` calls it on
    /// every change; a test hands it an offline output.
    func handOverMonitoring(macRouting: AudioRoutingMatrix, to output: MultichannelMonitorOutput?,
                            deviceName: String? = nil) {
        // Fitted to the interface first: a channel routed past its last
        // output reaches nothing, and is auditioned like any other.
        var fitted = macRouting
        if let output { fitted.resize(outputs: output.outputChannels, sources: macRouting.sources) }
        output?.setMatrix(monitorSolo.applied(to: fitted, auditioning: true))

        // What can be soloed: the channels the sound being played carries.
        monitorSolo.setReadableChannels(playingPackageChannels == nil ? nil : decodedSourceChannels,
                                        of: playingPackageChannels)

        deckLink.packageChannels = routedSourceChannels
        // The card is listened to as well — when it carries the sound, the
        // Mac's own output is muted — so it is handed the same solo.
        deckLink.soloedSources = monitorSolo.channels
        deckLink.applyRouting()

        let onCard = deckLink.carriesSound
        audioMeters.setRouting(output.map { output in
            AudioMeterBridge.Routing(
                activeOutputs: fitted.activeOutputs.filter { $0 < output.outputChannels }.sorted(),
                // What a solo button can reach: through the card's routing
                // when the card is what is heard.
                heardSources: onCard ? deckLink.sdiRouting.heardSources : fitted.heardSources,
                deviceName: deviceName,
                sourceLayout: routedSourceChannels.map {
                    DCPAudioRoutingSettings.shared.packageLayout(channelCount: $0)
                })
        })
        publishSoloListening(macRouting: output == nil ? nil : fitted)
    }

    /// Read All Channels: the operator asks for every channel of the
    /// package, to solo one the routing does not use. The same re-read a
    /// routing that needs more channels triggers — same function, same
    /// notice — and nothing else; never called by a solo.
    func readAllChannels() {
        guard let packageChannels = playingPackageChannels,
              let decoded = decodedSourceChannels, decoded < packageChannels,
              !isReloadingAudio, !monitorSolo.isShuttling else { return }
        reextractAudio?(packageChannels)
    }

    /// What is heard of the solo, for the panel, the transport's toggle and
    /// the routing window. Cheap: called on every transport change.
    func refreshSoloListening() {
        var mac: AudioRoutingMatrix?
        if let output = playbackEngine.monitorOutput, let stored = currentMacMatrix() {
            mac = stored
            mac?.resize(outputs: output.outputChannels, sources: stored.sources)
        }
        publishSoloListening(macRouting: mac)
    }

    /// `macRouting`: the Mac's routing as its output plays it, before the
    /// solo; nil when no routed output is open.
    private func publishSoloListening(macRouting: AudioRoutingMatrix?) {
        let direction = playbackEngine.direction
        monitorSolo.setShuttling(!(direction == .paused || (direction == .forward && playbackEngine.rate == 1)))
        let onCard = deckLink.carriesSound
        monitorSolo.setListening(MonitorSolo.listening(
            soloed: monitorSolo.channels, cardCarriesSound: onCard,
            macRouting: macRouting, cardRouting: onCard ? deckLink.sdiRouting : nil,
            direction: playbackEngine.direction, rate: playbackEngine.rate))
    }

    /// Once: every later change to the routing, the device or the trim
    /// re-applies it. On the next turn of the run loop, because
    /// `objectWillChange` fires before the new value is stored.
    private func observeAudioRouting() {
        guard audioRoutingObserver == nil else { return }
        // The card starting, or starting to carry sound, can ask for channels
        // that were not decoded. Its two flags only: the controller publishes
        // its statistics many times a second.
        let card = deckLink.$isStreaming.removeDuplicates().map { _ in () }
            .merge(with: deckLink.$embedAudio.removeDuplicates().map { _ in () })
            .dropFirst(2)
        // A file opened as such reports its channel count after it loads.
        let fileChannels = playbackEngine.$audioChannelCount.removeDuplicates()
            .dropFirst().map { _ in () }
        // The solo's channels, not the whole object: what is heard of it is
        // published on it too, by this very function.
        let soloed = monitorSolo.$channels.removeDuplicates().dropFirst().map { _ in () }
        let routing = DCPAudioRoutingSettings.shared.objectWillChange
            .merge(with: DCPMonitoringSettings.shared.objectWillChange)
            .merge(with: soloed)
            .merge(with: card)
            .merge(with: fileChannels)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyAudioRouting() }
        // Shuttle, reverse and back: whether the solo is heard. Transport
        // presses only, never the clock.
        let transport = playbackEngine.$direction.removeDuplicates()
            .combineLatest(playbackEngine.$rate.removeDuplicates())
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshSoloListening() }
        audioRoutingObserver = AnyCancellable {
            routing.cancel()
            transport.cancel()
        }
    }
}
