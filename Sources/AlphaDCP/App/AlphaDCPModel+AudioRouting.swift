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
            return
        }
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
            current.setMatrix(matrix)
        } else {
            do {
                playbackEngine.monitorOutput = try MultichannelMonitorOutput(
                    deviceUID: uid, outputs: outputs, matrix: matrix, sampleRate: rate)
                audioRoutingError = nil
            } catch {
                // AVPlayer's own output is what is heard then — a fold, but
                // sound, rather than silence with a reason nobody sees.
                playbackEngine.monitorOutput = nil
                let message = error.localizedDescription
                if audioRoutingError != message {
                    audioRoutingError = message
                    show(message, duration: 8)
                }
            }
        }
        playbackEngine.monitorOutput?.setMasterGainDB(DCPMonitoringSettings.shared.monitorGainDB)
        deckLink.packageChannels = routedSourceChannels
        deckLink.applyRouting()

        // A routing that now listens to a channel that was not decoded.
        if let packageChannels = playingPackageChannels,
           let decoded = decodedSourceChannels,
           requiredSourceChannels(packageChannels: packageChannels) > decoded {
            reextractAudio?(requiredSourceChannels(packageChannels: packageChannels))
        }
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
        audioRoutingObserver = DCPAudioRoutingSettings.shared.objectWillChange
            .merge(with: DCPMonitoringSettings.shared.objectWillChange)
            .merge(with: card)
            .merge(with: fileChannels)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyAudioRouting() }
    }
}
