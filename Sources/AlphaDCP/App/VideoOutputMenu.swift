import SwiftUI
import AlphaSubUI
import AlphaSubVideo
import AlphaSubDCPPlayback
import AlphaSubDCPRead
import AlphaDCPKit

// The Video Output menu.
//
// One rule, shared with AlphaSUB: every SETTING lives in this menu, and the
// button at the bottom of the player is on/off and nothing else. Settings that
// hide behind a button on the picture are settings nobody finds, and a button
// that opens a sheet is a button you cannot use while watching — which is the
// only time output settings matter.

// Conforms to `Commands`, not `View`. A custom View placed inside a
// `.commands` block compiles and then renders NOTHING: SwiftUI expands only the
// menu primitives it recognises, so the whole menu silently disappears from the
// menu bar — which is exactly what happened the first time this was written.
struct VideoOutputCommands: Commands {
    @ObservedObject var model: AlphaDCPModel
    /// Observed separately: the model owns the controller but does not
    /// republish it, so the streaming state and the mismatch warning would
    /// never refresh.
    @ObservedObject var deckLink: DeckLinkOutputController
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var playerWindows = DCPPlayerWindowsHub.shared

    init(model: AlphaDCPModel) {
        self.model = model
        self.deckLink = model.deckLink
    }

    var body: some Commands {
        CommandMenu("Video Output") {
        Toggle("Send to SDI Output", isOn: Binding(
            get: { deckLink.isStreaming },
            set: { on in on ? deckLink.start() : deckLink.stop() }))
            .disabled(deckLink.devices.isEmpty || deckLink.selectedModeID == nil)

        // The other answer to "where is the picture going". Its button left
        // the transport row: the menu is enough (owner, 2026-11-17).
        Toggle("Play on Second Display", isOn: Binding(
            get: { playerWindows.windows?.isSecondDisplayActive ?? false },
            set: { _ in playerWindows.windows?.toggleSecondDisplay() }))
            .disabled(playerWindows.windows == nil)

        if !deckLink.runtimeAvailable {
            Text("No Blackmagic Desktop Video — install it to output over SDI")
        } else if deckLink.devices.isEmpty {
            Text("No DeckLink device connected")
        }

        Divider()

        Menu("Device") {
            if deckLink.devices.isEmpty {
                Text("No device — install Blackmagic Desktop Video")
            } else {
                ForEach(deckLink.devices) { device in
                    Button {
                        deckLink.selectedDeviceID = device.id
                    } label: {
                        if deckLink.selectedDeviceID == device.id {
                            Label(device.name, systemImage: "checkmark")
                        } else {
                            Text(device.name)
                        }
                    }
                }
            }
        }
        Button("Refresh Devices") { deckLink.refreshDevices() }

        Divider()

        Menu("Output Mode") {
            if deckLink.modes.isEmpty {
                Text("No modes — select a device")
            } else {
                ForEach(deckLink.modes) { mode in
                    Button {
                        deckLink.selectedModeID = mode.id
                    } label: {
                        if deckLink.selectedModeID == mode.id {
                            Label(mode.label, systemImage: "checkmark")
                        } else {
                            Text(mode.label)
                        }
                    }
                }
            }
        }
        // The picture drifts against the sound for as long as these two
        // disagree, silently, until someone watches a monitor. Name both.
        if let mismatch = deckLink.rateMismatch {
            Text("\u{26A0}\u{FE0E} Output is \(DeckLinkRateMatch.format(fps: mismatch.outputFPS)) fps, picture is \(DeckLinkRateMatch.format(fps: mismatch.sourceFPS)) fps")
        }

        Menu("Pixel Format") {
            ForEach(DeckLinkPixelFormat.allCases, id: \.rawValue) { format in
                Button {
                    deckLink.pixelFormat = format
                } label: {
                    if deckLink.pixelFormat == format {
                        Label(format.label, systemImage: "checkmark")
                    } else {
                        Text(format.label)
                    }
                }
            }
        }
        Menu("Colour Space") {
            ForEach(DeckLinkColorSpace.allCases, id: \.rawValue) { space in
                Button {
                    deckLink.colorSpace = space
                } label: {
                    if deckLink.colorSpace == space {
                        Label(space.label, systemImage: "checkmark")
                    } else {
                        Text(space.label)
                    }
                }
            }
        }

        // MARK: SDI Output
        //
        // Device settings, laid out the way Blackmagic's own control panel
        // lays them out — an operator who already knows Desktop Video Setup
        // finds the same four things under the same names. They are separate
        // from Pixel Format above on purpose: that one is the frame buffer the
        // card is handed, these decide what it puts on the wire.

        Divider()

        Menu("SDI Colour Space") {
            ForEach(DeckLinkSDIColorSpace.allCases, id: \.rawValue) { space in
                Button {
                    deckLink.sdiColorSpace = space
                } label: {
                    // "Video is converted to …", as the card's own panel says
                    // it — the wording carries the fact that this is a
                    // conversion applied to whatever it is fed.
                    let title = Text("Video is converted to \(space.label)")
                    if deckLink.sdiColorSpace == space {
                        Label { title } icon: { Image(systemName: "checkmark") }
                    } else {
                        title
                    }
                }
            }
        }

        // Single is always there; dual and quad only on cards that have them.
        // A card with one SDI connector offered "Quad Link" is a menu telling
        // the operator something untrue about their own hardware.
        Menu("SDI Connector") {
            ForEach(deckLink.availableSDILinks, id: \.rawValue) { link in
                Button {
                    deckLink.sdiLink = link
                } label: {
                    if deckLink.sdiLink == link {
                        Label(LocalizedStringKey(link.label), systemImage: "checkmark")
                    } else {
                        Text(LocalizedStringKey(link.label))
                    }
                }
            }
        }

        if deckLink.supportsSMPTELevelA {
            Menu("3G-SDI Format") {
                ForEach(DeckLinkSDI3GFormat.allCases, id: \.rawValue) { format in
                    Button {
                        deckLink.sdi3GFormat = format
                    } label: {
                        let formatName = Bundle.main.localizedString(forKey: format.label, value: nil, table: nil)
                        let title = Text("Are output as \(formatName)")
                        if deckLink.sdi3GFormat == format {
                            Label { title } icon: { Image(systemName: "checkmark") }
                        } else {
                            title
                        }
                    }
                }
            }
        }

        Divider()

        Toggle("Clean Feed (no subtitles)", isOn: $deckLink.cleanFeed)
        DeckLinkFillFrameToggle(isOn: $deckLink.fillsFrame)
        Toggle("Embed Audio", isOn: $deckLink.embedAudio)
            .help(String(localized: "Send the sound in the SDI stream, and mute this Mac's own output while it is on. Two copies of the same soundtrack — one from the card, one from the desk — is heard as the picture running late, because the desk is not waiting for the card or the monitor."))
        // The round values, then Custom… to the millisecond: AlphaShared's
        // menu, the same in AlphaSUB. Which values depend on where the sound
        // comes from — see `DeckLinkAudioOffset.range(embedded:)`.
        DeckLinkAudioOffsetMenu(milliseconds: $deckLink.audioOffsetMs, embedded: deckLink.embedAudio)
        .help(deckLink.embedAudio
              ? String(localized: "Moves the sound the card is sending, relative to its own picture. Positive delays it.")
              : String(localized: "Moves this Mac's own sound — a USB interface, or the built-in output — to meet the SDI picture, which arrives late by the card's buffering plus whatever the projector adds. Positive delays the sound. The card's audio is not involved: nothing is listening to it."))

        // Which channel goes to which of the card's outputs — and how many it
        // carries — is the SDI routing, in the Audio Routing window.
        Button("Audio Routing…") { openWindow(id: AlphaDCPApp.audioRoutingWindowID) }
            .help(String(localized: "Which package channel is heard on which output, for this Mac and for SDI."))

        Divider()

        Toggle("Playback Statistics", isOn: $model.showPlaybackStats)

        // Next to the statistics deliberately: this is the setting you change
        // and then watch that panel to see whether it helped.
        Menu("Picture Decoding") {
            Button {
                model.decodeThreads = DCPDecodePolicy.automatic
            } label: {
                if model.decodeThreads == DCPDecodePolicy.automatic {
                    Label("Automatic", systemImage: "checkmark")
                } else {
                    Text("Automatic")
                }
            }
            Divider()
            ForEach(DCPDecodePolicy.choices(cores: ProcessInfo.processInfo.activeProcessorCount),
                    id: \.self) { count in
                Button {
                    model.decodeThreads = count
                } label: {
                    if model.decodeThreads == count {
                        Label("\(count) frames at once", systemImage: "checkmark")
                    } else {
                        Text("\(count) frames at once")
                    }
                }
            }
            Divider()
            // Said out loud because the obvious reading of a low number here
            // is "the app is slow at everything", and it is not.
            Text("Applies to playback, from the next composition. Export always uses every performance core.")
        }

        if let error = deckLink.lastError {
            Divider()
            Text(error)
        }
        }
    }
}
