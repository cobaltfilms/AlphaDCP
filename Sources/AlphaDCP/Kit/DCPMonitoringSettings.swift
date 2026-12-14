import Foundation
import Combine
import AlphaSubDCPRead
import AlphaSubColor
import AlphaSubDCPPlayback

// MARK: - Monitoring preferences
//
// What the operator sees and hears while checking a package — as distinct from
// what gets written into one. Nothing here reaches an exported DCP, which is
// the whole reason it can be a preference rather than project state: changing
// it must never make yesterday's package come out different today.
//
// Backed by UserDefaults so it survives relaunch without belonging to any
// document. It lives in the Kit rather than the app target so the defaulting
// and the change-notification behaviour can be tested headlessly — the part
// that actually breaks is "did picking a new value invalidate the right
// cache", and that is not something you can see by looking at the window.

@MainActor
public final class DCPMonitoringSettings: ObservableObject {

    public static let shared = DCPMonitoringSettings()

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.audioMode = Self.readMode(defaults)
        self.soloChannel = Self.read(defaults, Key.soloChannel, default: 3)
        self.monitorGainDB = Self.read(defaults, Key.gainDB, default: 0)
        self.audioOutputDeviceUID = defaults.string(forKey: Key.audioDevice)
        self.colorManagedVideo = Self.readBool(defaults, Key.colorManaged, default: true)
        self.monitoringColorSpace = (defaults.string(forKey: Key.monitoringColorSpace)
            .flatMap(ColorSpace.init(rawValue:))) ?? .rec709
        self.monitoringAdaptation = (defaults.string(forKey: Key.monitoringAdaptation)
            .flatMap(ChromaticAdaptation.init(rawValue:))) ?? .none
        self.videoRange = (defaults.string(forKey: Key.videoRange)
            .flatMap(ColorRange.init(rawValue:))) ?? .full
        self.secondDisplayUUID = defaults.string(forKey: Key.secondDisplay)
        self.keepMainPlayerLive = Self.readBool(defaults, Key.keepMainLive, default: true)
        self.discreteOutput = Self.readBool(defaults, Key.discreteOutput, default: false)
        // A 5.1 package into a 5.1 room is the shape most rooms start from;
        // everything else is one menu away.
        self.inputLayout = Self.layout(defaults, Key.inputLayout,
                                       default: .fiveOneAccessibility)
        self.outputLayout = Self.layout(defaults, Key.outputLayout, default: .fiveOne)
        self.swapCentreLFEAtOutput = Self.readBool(defaults, Key.swapCentreLFE, default: false)
        if let data = defaults.data(forKey: Key.outputMap),
           let stored = try? JSONDecoder().decode(DCPOutputChannelMap.self, from: data) {
            self.outputMapOverride = stored
        } else {
            self.outputMapOverride = nil
        }
    }

    // MARK: Keys
    //
    // `colorManaged` deliberately reuses AlphaSUB's key. The two apps share a
    // machine and a user, and a colour-management choice that meant one thing
    // in one window and the opposite in the other would be a bug reported as
    // "the picture looks different in AlphaDCP".

    private enum Key {
        static let audioMode     = "alphadcp.monitor.audioMode"
        static let soloChannel   = "alphadcp.monitor.soloChannel"
        static let gainDB        = "alphadcp.monitor.gainDB"
        static let audioDevice   = "alphadcp.monitor.audioDeviceUID"
        static let colorManaged  = "alphasub.colorManagedVideo"     // shared, see above
        static let monitoringColorSpace = "alphadcp.monitoringColorSpace"
        static let monitoringAdaptation = "alphadcp.monitor.adaptation"
        static let videoRange    = "alphadcp.monitor.videoRange"
        static let secondDisplay = "alphadcp.monitor.secondDisplayUUID"
        static let keepMainLive  = "alphadcp.monitor.keepMainPlayerLive"
        static let discreteOutput = "alphadcp.monitor.discreteOutput"
        static let inputLayout   = "alphadcp.monitor.inputChannelLayout"
        static let outputLayout  = "alphadcp.monitor.outputChannelLayout"
        static let swapCentreLFE = "alphadcp.monitor.swapCentreLFE"
        static let outputMap     = "alphadcp.monitor.outputChannelMapOverride"
    }

    // MARK: Audio

    @Published public var audioMode: DCPAudioMonitor.Mode {
        didSet { defaults.set(audioMode.rawValue, forKey: Key.audioMode) }
    }

    @Published public var soloChannel: Int {
        didSet { defaults.set(soloChannel, forKey: Key.soloChannel) }
    }

    /// Monitoring trim only. A DCP is mastered against a fixed reference
    /// level, so this exists to make a quiet passage audible on laptop
    /// speakers — never to "fix" a mix.
    @Published public var monitorGainDB: Double {
        didSet { defaults.set(monitorGainDB, forKey: Key.gainDB) }
    }

    /// Core Audio device UID, or nil for the system default.
    @Published public var audioOutputDeviceUID: String? {
        didSet {
            if let audioOutputDeviceUID {
                defaults.set(audioOutputDeviceUID, forKey: Key.audioDevice)
            } else {
                defaults.removeObject(forKey: Key.audioDevice)
            }
        }
    }

    /// The value the extractor needs. Everything that decides what is heard
    /// is folded into one struct so a caller cannot use the mode and forget
    /// the gain — which would extract the right routing at the wrong level
    /// and cache it under the trimmed name.
    public var audioMonitor: DCPAudioMonitor {
        DCPAudioMonitor(mode: audioMode, soloChannel: soloChannel, gainDB: monitorGainDB)
    }

    // MARK: Discrete output

    /// Play the package's own channels rather than a stereo fold of them, so
    /// an SDI embedder can carry 5.1 or 7.1.
    ///
    /// Off by default, and deliberately: the discrete WAV is one file per
    /// channel-width and three times the size of the stereo one at 5.1. A
    /// machine with no multichannel output should not pay for it.
    @Published public var discreteOutput: Bool {
        didSet { defaults.set(discreteOutput, forKey: Key.discreteOutput) }
    }

    /// What the PACKAGE's channels are.
    @Published public var inputLayout: DCPChannelLayout {
        didSet { store(inputLayout, forKey: Key.inputLayout) }
    }

    /// What the ROOM's outputs are.
    @Published public var outputLayout: DCPChannelLayout {
        didSet { store(outputLayout, forKey: Key.outputLayout) }
    }

    /// Exchange the outputs carrying centre and LFE.
    ///
    /// Sits on top of a correct patch rather than inside the layouts, because
    /// it describes the CHAIN and not either end of it: HDMI's 5.1 carries LFE
    /// in slot 3 and centre in slot 4, so a room fed over HDMI needs this and
    /// the same room fed over analogue does not.
    @Published public var swapCentreLFEAtOutput: Bool {
        didSet { defaults.set(swapCentreLFEAtOutput, forKey: Key.swapCentreLFE) }
    }

    /// A patch typed by hand, which overrides everything above. Nil means the
    /// layouts decide — and editing a row is what sets it, so a hand edit is
    /// never silently undone by a later layout change.
    @Published public var outputMapOverride: DCPOutputChannelMap? {
        didSet {
            guard let outputMapOverride,
                  let data = try? JSONEncoder().encode(outputMapOverride) else {
                defaults.removeObject(forKey: Key.outputMap)
                return
            }
            defaults.set(data, forKey: Key.outputMap)
        }
    }

    /// Which package channel leaves by which output. Applied at the embedder,
    /// NOT at the extraction — so changing the patch takes effect at once,
    /// while changing how many channels are wanted needs the sound re-read.
    public var outputChannelMap: DCPOutputChannelMap {
        if let outputMapOverride { return outputMapOverride }
        let derived = DCPOutputChannelMap.matchingRoles(from: inputLayout, to: outputLayout)
        return swapCentreLFEAtOutput ? derived.swappingCentreAndLFE(in: outputLayout) : derived
    }

    /// How many package channels have to be decoded for the current patch, or
    /// nil when the stereo fold is all anybody wants.
    public var discreteChannelsNeeded: Int? {
        guard discreteOutput else { return nil }
        let needed = outputChannelMap.requiredSourceChannels
        return needed > 0 ? needed : nil
    }

    /// Roles the room asks for that the package has not got.
    public var unmatchedOutputRoles: [DCPSoundChannel] {
        guard outputMapOverride == nil else { return [] }
        return DCPOutputChannelMap.unmatchedRoles(from: inputLayout, to: outputLayout)
    }

    /// Programme channels the package carries that no output will play.
    public var droppedProgrammeChannels: [DCPSoundChannel] {
        guard outputMapOverride == nil else { return [] }
        return DCPOutputChannelMap.droppedProgramme(from: inputLayout, to: outputLayout)
    }

    private func store(_ layout: DCPChannelLayout, forKey key: String) {
        guard let data = try? JSONEncoder().encode(layout) else { return }
        defaults.set(data, forKey: key)
    }

    private static func layout(_ defaults: UserDefaults, _ key: String,
                               default fallback: DCPChannelLayout) -> DCPChannelLayout {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode(DCPChannelLayout.self, from: data)
        else { return fallback }
        return stored
    }

    // MARK: Video

    @Published public var colorManagedVideo: Bool {
        didSet { defaults.set(colorManagedVideo, forKey: Key.colorManaged) }
    }

    /// The display space the DCP's X'Y'Z' is decoded into for monitoring.
    ///
    /// Rec.709 is the default because it is what the picture path has always
    /// produced, and it is right for an ordinary SDR monitor. A calibrated P3
    /// projector or reference display wants DCI P3 instead — which is also the
    /// conversion that touches the picture least, since the DCDM and DCI P3
    /// share a white point and no chromatic adaptation is needed.
    ///
    /// Applies to the picture on screen as soon as it changes — the frame
    /// source rebuilds its conversion and drops its cache. It used to be read
    /// once at init and documented as "takes effect on the next composition
    /// opened", which an operator changing it mid-check reads as a control
    /// that does nothing.
    @Published public var monitoringColorSpace: ColorSpace {
        didSet { defaults.set(monitoringColorSpace.rawValue, forKey: Key.monitoringColorSpace) }
    }

    /// How the DCP's white is carried to the monitoring space's white.
    ///
    /// A package does not say how it was made, so this cannot be read from
    /// it: the decode has to mirror the encode. Bradford is right for a
    /// package whose white is DCI white — made with Bradford, or graded on a
    /// cinema projector. A package made with no adaptation still has a D65
    /// white, and decoding it with Bradford moves that white a second time:
    /// mid-grey comes out R 0.78 / G 0.73 / B 0.80, a magenta-blue cast that
    /// looks like a fault in the package and is not (a real short film,
    /// 2026-10-05). This was fixed at Bradford until then.
    ///
    /// None is the default, matching Import Video's: the player shows the
    /// package's colour as a projector would, absolutely, so a D65 grade made
    /// with None looks like its source and one made with Bradford shows the
    /// DCI white a projector will give it. Bradford is for a package whose
    /// white was moved to DCI and is to be judged as if it had not been.
    @Published public var monitoringAdaptation: ChromaticAdaptation {
        didSet { defaults.set(monitoringAdaptation.rawValue, forKey: Key.monitoringAdaptation) }
    }

    /// The code-value window the decoded picture is encoded into.
    ///
    /// Full range (0–255) is the honest choice for judging a DCP on a computer
    /// display: the DCDM's own code values map straight through and nothing is
    /// clipped. Legal/video range (16–235) matches what an SDI monitor or a
    /// broadcast chain expects, and is the setting to use when comparing this
    /// picture against a downstream device — a full-range signal sent to a
    /// legal-range monitor shows crushed blacks and clipped highlights that
    /// are in the display, not the package.
    @Published public var videoRange: ColorRange {
        didSet { defaults.set(videoRange.rawValue, forKey: Key.videoRange) }
    }

    /// Everything the frame source needs to convert a frame, assembled from
    /// the four properties above so no caller can apply one and forget
    /// another.
    public var colorTreatment: DCPFrameSource.ColorTreatment {
        DCPFrameSource.ColorTreatment(
            target: monitoringColorSpace,
            adaptation: monitoringAdaptation,
            range: videoRange,
            isColorManaged: colorManagedVideo)
    }

    // There is deliberately NO HDR switch here. DCP picture on this path is
    // decoded X'Y'Z' → an SDR display space, and requesting extended dynamic
    // range for it is what produced the second-display brightness pulsing.
    // `PlayerWindows` documents the same conclusion at its decision 3. A
    // preference offering to turn that back on would be a control whose only
    // effect is a known bug.

    /// Preferred screen for full-screen playback, by `NSScreen` device UUID.
    /// Nil means "ask each time / use the screen the window is on".
    @Published public var secondDisplayUUID: String? {
        didSet {
            if let secondDisplayUUID {
                defaults.set(secondDisplayUUID, forKey: Key.secondDisplay)
            } else {
                defaults.removeObject(forKey: Key.secondDisplay)
            }
        }
    }

    /// Keep drawing in the main window while a second display or floating
    /// window has the picture.
    @Published public var keepMainPlayerLive: Bool {
        didSet { defaults.set(keepMainPlayerLive, forKey: Key.keepMainLive) }
    }

    // MARK: Reading

    private static func readMode(_ defaults: UserDefaults) -> DCPAudioMonitor.Mode {
        guard let raw = defaults.string(forKey: Key.audioMode),
              let mode = DCPAudioMonitor.Mode(rawValue: raw)
        else { return .stereoDownmix }
        return mode
    }

    /// `UserDefaults` cannot tell "absent" from "zero"/"false", so an unset
    /// key must fall through to the documented default rather than to the
    /// type's. Getting this wrong turns colour management off on first launch.
    private static func readBool(_ defaults: UserDefaults, _ key: String, default fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    private static func read(_ defaults: UserDefaults, _ key: String, default fallback: Int) -> Int {
        defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
    }

    private static func read(_ defaults: UserDefaults, _ key: String, default fallback: Double) -> Double {
        defaults.object(forKey: key) == nil ? fallback : defaults.double(forKey: key)
    }
}
