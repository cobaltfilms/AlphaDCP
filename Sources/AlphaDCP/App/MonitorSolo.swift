import Foundation
import Combine
import AlphaSubCore
import AlphaSubVideo

// MARK: - Solo, for listening only (#27)
//
// Which of the package's channels the operator has soloed. A solo is a
// MONITORING state: it is applied to the routing handed to the outputs that
// are listened to — the Mac's interface and the card's SDI — as
// `AudioRoutingMatrix.soloing`, and to nothing else. It is not in the project,
// not in the routing a destination keeps, not in an export, a hash or a QC
// measurement: those read the package and the project, never this.
//
// It does not outlive what it was set on. Opening another composition, a
// video, or another project clears it: a solo left on from the last reel is
// exactly the "where has the dialogue gone" an operator must never have to
// debug. While one is on, the meters light up and say so (AudioMeterPanel),
// and the meters' toggle in the transport bar lights too, so a solo cannot
// hide behind closed meters.
//
// What the operator hears of it is published too (`listening`), because a
// solo is not always heard as set:
//
//   * On the Mac's own output, a soloed channel the routing sends nowhere (HI,
//     VI-N or LFE on a stereo monitor) is AUDITIONED on outputs 1–2 at −3 dB,
//     as the old single-channel listening mode did — rather than a lit solo
//     and silence. Never by unmuting: with 1–2 muted, the panel says so.
//   * A channel the decode for this routing did not read cannot be soloed
//     at all (`readableChannels`).
//   * On the SDI card the routing is never bent: such a channel stays silent
//     there, and the panel says "not sent to SDI".
//   * In shuttle or reverse, or with no routed output (the interface did not
//     open), the player's own full mix is heard: the solo is shown as NOT
//     APPLIED, in another colour than the amber of a solo being heard.

@MainActor
final class MonitorSolo: ObservableObject {

    /// Zero-based source channels, in the package's order.
    @Published private(set) var channels: Set<Int> = []

    /// The composition (or other material) the solo was made on.
    private var material: UUID?

    var isActive: Bool { !channels.isEmpty }

    func isSoloed(_ channel: Int) -> Bool { channels.contains(channel) }

    /// How many of the channels the sound being played carries — a package
    /// decoded for its routing has only the ones that routing listens to.
    /// Nil: all of them. A solo ONLY ever swaps a matrix: a channel that was
    /// not read cannot be soloed (its key says so, and Read All Channels is
    /// the operator's own act), because reading it would mean extracting
    /// the sound again and replacing the player's item under the picture.
    @Published private(set) var readableChannels: Int?
    /// How many channels the package has; nil for a file played as such.
    @Published private(set) var packageChannels: Int?
    /// The sound is being read again (Read All Channels, or a routing that
    /// needs more channels).
    @Published private(set) var isReadingChannels = false
    /// Shuttle or reverse: a re-read now would come back as forward play,
    /// so Read All Channels waits.
    @Published private(set) var isShuttling = false

    /// What the sound being played carries. A solo on a channel it no longer
    /// carries (a narrower reload after a reel edit) is dropped, and the drop
    /// is published like any solo change: the panel, the transport's toggle
    /// and the card follow.
    func setReadableChannels(_ count: Int?, of package: Int? = nil) {
        if package != packageChannels { packageChannels = package }
        if count != readableChannels { readableChannels = count }
        if let count {
            let kept = channels.filter { $0 < count }
            if kept != channels { channels = kept }
        }
    }

    /// Channels of the package that were not read: `readableChannels` up to
    /// `packageChannels`.
    var unreadChannels: Range<Int> {
        guard let readable = readableChannels, let package = packageChannels, readable < package else {
            return 0..<0
        }
        return readable..<package
    }

    func setReadingChannels(_ reading: Bool) {
        if reading != isReadingChannels { isReadingChannels = reading }
    }

    func setShuttling(_ shuttling: Bool) {
        if shuttling != isShuttling { isShuttling = shuttling }
    }

    /// The channel can be soloed with what is being played.
    func canSolo(_ channel: Int) -> Bool {
        channel >= 0 && channel < AudioRoutingMatrix.maximumChannels
            && channel < (readableChannels ?? .max)
    }

    /// A click adds or removes one channel; `exclusive` (an Option-click, as
    /// on a desk) makes it the only one, or clears it if it already was. A
    /// channel that was not read is refused (`canSolo`).
    func toggle(_ channel: Int, exclusive: Bool = false) {
        guard canSolo(channel) else { return }
        if exclusive {
            channels = channels == [channel] ? [] : [channel]
        } else if channels.contains(channel) {
            channels.remove(channel)
        } else {
            channels.insert(channel)
        }
    }

    func clear() {
        if !channels.isEmpty { channels = [] }
    }

    /// Told what is being listened to; anything else clears the solo.
    func follow(_ id: UUID?) {
        guard id != material else { return }
        material = id
        clear()
    }

    /// The routing an output is handed: `matrix` with the solo applied —
    /// and, for the Mac's own output (`auditioning`), any soloed channel the
    /// routing sends nowhere heard on outputs 1–2.
    func applied(to matrix: AudioRoutingMatrix, auditioning: Bool = false) -> AudioRoutingMatrix {
        matrix.soloing(channels, auditioningUnrouted: auditioning)
    }

    // MARK: What is heard of it

    /// What the operator hears of the solo now. Set by the model when the
    /// routing, the transport or the card changes — never at meter rate.
    @Published private(set) var listening = Listening()

    struct Listening: Equatable {
        enum Path: Equatable {
            /// The routed output on the Mac's interface.
            case mac
            /// The SDI card carries the sound; the Mac is muted.
            case card
            /// Nothing routed: the player's own output, which no solo reaches.
            case player
        }
        var path: Path = .player
        /// The solo is what is heard now (a paused transport counts: it will
        /// be on the next play).
        var isApplied = true
        /// Soloed channels the Mac's routing sends nowhere, heard on 1–2.
        var auditioned: Set<Int> = []
        /// Soloed channels the card's routing sends nowhere: silent on SDI.
        var silentOnCard: Set<Int> = []
        /// An audition has nowhere to go: the routing mutes outputs 1–2.
        var auditionMuted = false
    }

    func setListening(_ new: Listening) {
        if new != listening { listening = new }
    }

    /// What is heard of `soloed`. `macRouting` is the Mac's routing as the
    /// output plays it, before the solo (nil: no routed output); `cardRouting`
    /// the card's, before the solo. The routed Mac output plays only forward
    /// at normal speed — the player's own sound is heard otherwise; the card
    /// applies its routing to whatever it is sent.
    static func listening(soloed: Set<Int>, cardCarriesSound: Bool,
                          macRouting: AudioRoutingMatrix?, cardRouting: AudioRoutingMatrix?,
                          direction: PlaybackDirection, rate: Float) -> Listening {
        var result = Listening()
        if cardCarriesSound {
            result.path = .card
            result.silentOnCard = cardRouting?.auditionedSources(soloing: soloed) ?? []
        } else if let macRouting {
            result.path = .mac
            result.isApplied = direction == .paused || (direction == .forward && rate == 1)
            result.auditioned = macRouting.auditionedSources(soloing: soloed)
            result.auditionMuted = !result.auditioned.isEmpty && macRouting.auditionOutputs.isEmpty
        } else {
            result.path = .player
            result.isApplied = false
        }
        if soloed.isEmpty {
            result.isApplied = true
            result.auditioned = []
            result.silentOnCard = []
            result.auditionMuted = false
        }
        return result
    }
}
