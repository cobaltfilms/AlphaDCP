import Foundation
import AlphaSubDCPRead

// MARK: - Sound (ST 429-2 Annex A, ST 429-16, RDD 52 §10.3)
//
// Everything a package says about its audio that only the sound track file can
// confirm. Nothing else in the package states a channel count: the CPL's
// `MainSoundConfiguration` *claims* a layout and the MXF's descriptor *has*
// one, and until those two are compared a package can say 5.1 over an
// eight-channel 7.1 mix — which is exactly what shipped, alongside a package
// name reading `71`.
//
// The rules need `ValidationOptions.inspectSoundEssence`, which reads each
// sound file's MXF header. That is a few kilobytes whatever the file's size,
// but it is essence, so the structure-only `.quick` preset leaves it off and
// these rules then stay silent rather than guessing.

enum SoundRules {
    static var all: [ValidationRule] {
        [
            SoundTrackDeclaresChannelAssignment(),
            SoundConfigurationNamesRealChannels(),
            SoundConfigurationMatchesEssence(),
            ImmersiveAudioAccompaniesPCM(),
        ]
    }

    /// ST 429-16 §6: every slot of `MainSoundConfiguration` names an ST 428-12
    /// tag symbol. A slot naming something else describes no speaker at all.
    ///
    /// The failure this exists for: a DaVinci Resolve DCP export writes a 5.1
    /// mix as `51/L,R,C,LFE,LsLss,RsRss` — each surround slot carrying its
    /// 5.1 symbol run together with the 7.1 symbol for the same speaker.
    /// ClairMeta does not check this element at all (its XSD types it as a
    /// bare `xs:string`, though ST 429-16 §6 defines what it may hold), and easyDCP passed
    /// the reference specimen, so such a package clears every QC pass on the
    /// market and reaches a lab before anyone reads the two characters that
    /// are wrong.
    struct SoundConfigurationNamesRealChannels: ValidationRule {
        let id = "ST429-16-SOUND-CONFIG-SYMBOLS"
        let clause = "SMPTE ST 429-16 §6"
        let name = "MainSoundConfiguration names defined channel symbols"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.cpls.contains {
                DCPSoundConfiguration.repair($0.metadata.mainSoundConfiguration) != nil
            }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.cpls.compactMap { cpl -> Finding? in
                guard let repair = DCPSoundConfiguration
                    .repair(cpl.metadata.mainSoundConfiguration) else { return nil }
                return Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "\(cplName(cpl)) declares MainSoundConfiguration \(quoted(repair.original)), in which \(list(repair.statedSymbols)) \(repair.defects.count == 1 ? "is not an" : "are not") SMPTE channel symbol\(repair.defects.count == 1 ? "" : "s").",
                    detail: detail(repair),
                    assetPath: cpl.url.lastPathComponent, cplID: cpl.id)
            }
        }

        private func detail(_ repair: DCPSoundConfiguration.Repair) -> String {
            let cause = "This is the signature of a DaVinci Resolve DCP export, through version 20: each surround slot carries its 5.1 symbol run together with the 7.1 symbol for the same speaker, so \"Ls\" and \"Lss\" become \"LsLss\". The CPL's own Creator element will not tell you — the package this was first seen in names Fraunhofer easyDCP Creator+."
            let stakes = "MainSoundConfiguration is the only place a CPL says which speaker each channel feeds, so a slot naming no defined symbol leaves that channel undescribed to anything reading the composition rather than the essence."
            let reassurance = "The mix itself is correct — this is the CPL's description of it, and the audio essence is untouched."
            if repair.isComplete {
                return "\(cause) \(stakes) \(reassurance) It should read \(quoted(repair.corrected)); "
                    + "AlphaDCP corrects it on import and writes the corrected value on export."
            }
            return "\(stakes) \(reassurance) The intended channels cannot be derived from the group's layout, "
                + "so this one has to be corrected by hand in the Metadata tab."
        }

        private func quoted(_ s: String) -> String { "\u{201C}\(s)\u{201D}" }

        /// "“LsLss” and “RsRss”" — the malformed symbols named individually,
        /// because "the configuration is invalid" sends an operator hunting
        /// through a string where only two characters are wrong.
        private func list(_ symbols: [String]) -> String {
            let quoted = symbols.map(self.quoted)
            guard let last = quoted.last else { return "" }
            guard quoted.count > 1 else { return last }
            return quoted.dropLast().joined(separator: ", ") + " and " + last
        }
    }

    /// ST 429-2 Annex A: a sound track file declares one of the defined
    /// channel assignments. "Not Labeled" is not one of them.
    ///
    /// The failure this exists for: rewrapping a sound file used to blank its
    /// assignment, so a package built from a perfectly good source shipped a
    /// file every validator rejects — easyDCP with "Audio Channel Format (Not
    /// Labeled) not supported by specification", which names the symptom and
    /// not the cause. This says the cause.
    struct SoundTrackDeclaresChannelAssignment: ValidationRule {
        let id = "ST429-2-SOUND-CHANNEL-ASSIGNMENT"
        let clause = "SMPTE ST 429-2 Annex A"
        let name = "Sound track file declares a channel assignment"
        let scope = RuleScope.asset
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.isSMPTE && ctx.soundFacts.contains { !$0.isImmersive }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.soundFacts
                .filter { !$0.isImmersive && $0.channelAssignment == nil }
                .map { fact in
                    Finding(
                        ruleID: id, clause: clause, severity: .error,
                        message: "\(fact.relativePath) declares no channel assignment, so a server cannot tell which speaker each channel feeds.",
                        detail: "A \(fact.channelCount)-channel file should declare "
                            + (expected(fact.channelCount).map { "Configuration \($0.rawValue) (\($0.displayName))" }
                               ?? "an ST 429-2 Annex A configuration, or carry ST 377-4 MCA labels")
                            + ". Rewrapping the file through this app now preserves — or supplies — the assignment.",
                        assetPath: fact.relativePath)
                }
        }

        private func expected(_ channels: Int) -> DCPChannelAssignmentConfig? {
            DCPChannelAssignmentConfig.forChannelCount(channels)
        }
    }

    /// ST 429-16: `MainSoundConfiguration` describes the main sound track
    /// file. It is a statement about the essence, so it has to agree with it.
    ///
    /// Counted after the RDD 52 Table 3 padding is stripped: a Bv2.1 package
    /// writes a 5.1 mix as "51/L,R,C,LFE,Ls,Rs,-,-,…" in a 16-channel
    /// container, and the dashes are container slots, not mix channels.
    struct SoundConfigurationMatchesEssence: ValidationRule {
        let id = "ST429-16-SOUND-CONFIG-MATCHES"
        let clause = "SMPTE ST 429-16 §6"
        let name = "MainSoundConfiguration matches the sound track file"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.isSMPTE && !ctx.soundFacts.isEmpty
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            var out: [Finding] = []
            let factByID = Dictionary(
                ctx.soundFacts.filter { !$0.isImmersive }.compactMap { fact in
                    fact.assetID.map { ($0, fact) }
                }, uniquingKeysWith: { a, _ in a })

            for cpl in ctx.cpls {
                guard let stated = cpl.metadata.mainSoundConfiguration,
                      let statedChannels = DCPSoundConfiguration.channelCount(stated) else { continue }
                // The composition's own sound file, not "some file in the
                // package": a VF and its OV can carry different mixes.
                let sounds = cpl.reels.compactMap { $0.sound?.id }.compactMap { factByID[$0] }
                guard let fact = sounds.first else { continue }
                guard fact.channelCount > 0, statedChannels != fact.channelCount else { continue }
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "\(cplName(cpl)) declares \(stated) — \(statedChannels) channels — but its sound track file has \(fact.channelCount).",
                    detail: "MainSoundConfiguration describes the essence; a server and a lab both read it to lay the mix onto the room. "
                        + (DCPSoundConfiguration.string(channels: fact.channelCount)
                            .map { "For \(fact.channelCount) channels it should read \($0)." } ?? ""),
                    assetPath: cpl.url.lastPathComponent, cplID: cpl.id))
            }
            return out
        }
    }

    /// An immersive (Dolby Atmos) track rides alongside the PCM bed; it never
    /// replaces it. A composition carrying Atmos and no PCM plays silent in
    /// every room that is not Atmos-equipped, which is most of them.
    struct ImmersiveAudioAccompaniesPCM: ValidationRule {
        let id = "DCP-IMMERSIVE-NEEDS-PCM"
        let clause = "SMPTE ST 429-18"
        let name = "Immersive audio accompanies a PCM sound track"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.soundFacts.contains { $0.isImmersive }
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            let immersive = Set(ctx.soundFacts.filter(\.isImmersive).compactMap(\.assetID))
            let pcm = Set(ctx.soundFacts.filter { !$0.isImmersive }.compactMap(\.assetID))
            var out: [Finding] = []
            for cpl in ctx.cpls {
                let ids = Set(cpl.reels.flatMap { reel in
                    [reel.sound?.id].compactMap { $0 }
                } + cpl.trackFileAssets.compactMap { $0.1.id })
                guard !ids.isDisjoint(with: immersive), ids.isDisjoint(with: pcm) else { continue }
                out.append(Finding(
                    ruleID: id, clause: clause, severity: .error,
                    message: "\(cplName(cpl)) carries an immersive audio track but no PCM sound track.",
                    detail: "Atmos is an addition to the 5.1 or 7.1 bed, not a replacement for it — a room without Atmos has nothing to play.",
                    assetPath: cpl.url.lastPathComponent, cplID: cpl.id))
            }
            return out
        }
    }
}
