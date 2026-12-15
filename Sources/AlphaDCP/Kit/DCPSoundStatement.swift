import Foundation
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - What a CPL states about its sound
//
// MainSoundConfiguration and MainSoundSampleRate describe the sound track file,
// so the file decides them whenever it can be read (#14). The export panel,
// Update DCP, the planner and the Metadata tab all hand the same inputs
// (`DCPSoundInputs`) to `DCPExportPlanner.compositionMetadata`, which asks this
// one rule — so the tab cannot show one thing and the CPL say another.
//
// Nothing is copied into the project: a value nobody stated follows the file,
// and a value someone typed, or that an imported CPL declared, stays as it is
// stored. The one exception predates this: a configuration whose channel count
// the file contradicts is not written, because the CPL has to describe the
// essence. A configuration that has the file's channel count does describe it
// (5.1 + HI/VI or SDDS in an 8-channel file), and it stands.

/// What the sound of one composition is measured as, by whoever can open it.
public struct DCPSoundInputs: Equatable, Sendable {
    /// Channel count of the composition's sound track file.
    public var measuredChannels: Int?
    /// Its sample rate.
    public var measuredSampleRateHz: Int?
    /// Channels of the silent track an export adds, when it adds one (only to
    /// a composition with no sound of its own).
    public var silentTrackChannels: Int?

    public init(measuredChannels: Int? = nil, measuredSampleRateHz: Int? = nil,
                silentTrackChannels: Int? = nil) {
        self.measuredChannels = measuredChannels
        self.measuredSampleRateHz = measuredSampleRateHz
        self.silentTrackChannels = silentTrackChannels
    }

    /// The sound track file every reader of a composition's sound probes: the
    /// first reel's that has one. The export panel used the first reel's
    /// only, the tab and Update DCP the first that had a file.
    public static func soundFilePath(of composition: DCPComposition?) -> String? {
        composition?.reels.compactMap { $0.sound?.filePath }.first { !$0.isEmpty }
    }

    /// Whether an export's silent track goes into `composition`: only when it
    /// has no sound of its own (its first reel's, as the export panel asks).
    public static func addsSilentTrack(to composition: DCPComposition?) -> Bool {
        composition?.reels.first?.sound == nil
    }

    /// Reads the header of `composition`'s sound track file. Opens a file:
    /// off the main thread where it matters.
    public static func probe(_ composition: DCPComposition?,
                             silentTrackChannels: Int? = nil) -> DCPSoundInputs {
        var inputs = DCPSoundInputs(silentTrackChannels: silentTrackChannels)
        if let path = soundFilePath(of: composition),
           let layout = SMPTEMXFWriter.probePCM(URL(fileURLWithPath: path)),
           layout.channelCount > 0 {
            inputs.measuredChannels = layout.channelCount
            inputs.measuredSampleRateHz = layout.sampleRateHz > 0 ? layout.sampleRateHz : nil
        }
        return inputs
    }
}

public struct DCPSoundStatement: Equatable, Sendable {

    /// How many channels a layout string addresses, the unused ones (`-`)
    /// included: `51/L,R,C,LFE,Ls,Rs,-,-` describes an 8-channel file.
    /// (`DCPSoundConfiguration.channelCount` leaves the dashes out, which
    /// counts what is heard, not what the file carries.)
    public static func slotCount(_ configuration: String) -> Int? {
        guard let slash = configuration.firstIndex(of: "/") else {
            return DCPSoundConfiguration.channelCount(configuration)
        }
        let slots = configuration[configuration.index(after: slash)...]
            .split(separator: ",", omittingEmptySubsequences: false)
        return slots.isEmpty ? nil : slots.count
    }

    /// Whether a layout can be stated for a file of `channels` channels: the
    /// choices the Metadata tab offers once the file is read.
    public static func describes(_ configuration: String, channels: Int?) -> Bool {
        guard let channels else { return true }
        return slotCount(configuration) == channels
    }

    public enum Origin: Equatable, Sendable {
        /// The project's audio routing (RDD 52 §10.3.1 makes it the invariant).
        case routing
        /// Read from the composition's sound track file.
        case soundTrackFile
        /// Typed in the Metadata tab, or declared by the imported CPL.
        case stated
        /// The silent track the export adds.
        case silentTrack
        /// Nothing states it: the configuration is left to the writer, the
        /// sample rate is the DCP norm, 48000.
        case unstated
    }

    public var configuration: String?
    public var configurationOrigin: Origin
    /// A stated configuration that is not written because its channel count
    /// is not the file's.
    public var overriddenConfiguration: String?
    /// What the CPL will say: never nil, the element is required.
    public var sampleRateHz: Int
    public var sampleRateOrigin: Origin
    /// The file's rate, when a stated rate says something else.
    public var mismatchedFileSampleRateHz: Int?

    public static func resolve(project: DCPProject,
                               metadata: DCPCPLMetadata,
                               inputs: DCPSoundInputs) -> DCPSoundStatement {
        let stated = metadata.mainSoundConfiguration.flatMap { $0.isEmpty ? nil : $0 }
        // The silent track is measured as much as a file is: it is what the
        // package will carry.
        let measured = inputs.measuredChannels ?? inputs.silentTrackChannels
        let measuredOrigin: Origin = inputs.measuredChannels != nil ? .soundTrackFile : .silentTrack
        let measuredConfiguration = measured.flatMap(DCPSoundConfiguration.string(channels:))

        var statement = DCPSoundStatement(configuration: nil, configurationOrigin: .unstated,
                                          overriddenConfiguration: nil,
                                          sampleRateHz: 48000, sampleRateOrigin: .unstated,
                                          mismatchedFileSampleRateHz: nil)
        if let routing = project.audioRouting {
            statement.configuration = routing.mainSoundConfiguration(for: project.profile)
            statement.configurationOrigin = .routing
        } else if let stated, measured == nil
                    || slotCount(stated) == measured
                    || measuredConfiguration == nil {
            statement.configuration = stated
            statement.configurationOrigin = .stated
        } else if let measuredConfiguration {
            statement.configuration = measuredConfiguration
            statement.configurationOrigin = measuredOrigin
            statement.overriddenConfiguration = stated
        }

        if let rate = metadata.mainSoundSampleRateHz, rate > 0 {
            statement.sampleRateHz = rate
            statement.sampleRateOrigin = .stated
            if let file = inputs.measuredSampleRateHz, file != rate {
                statement.mismatchedFileSampleRateHz = file
            }
        } else if let file = inputs.measuredSampleRateHz, file > 0 {
            statement.sampleRateHz = file
            statement.sampleRateOrigin = .soundTrackFile
        }
        return statement
    }
}
