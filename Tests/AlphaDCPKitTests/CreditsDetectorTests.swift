import XCTest
import CoreGraphics
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// The decisions: which samples are credits, where the end-credit block
/// starts and ends, and which frame each marker settles on.
final class CreditsDetectorTests: XCTestCase {

    private let fps = 24.0
    private let stride = 12

    private enum Shot { case picture, black, card, roll, textOverPicture }

    private func sample(_ shot: Shot, frame: Int, speech: Float? = nil, music: Float? = nil) -> CreditsSample {
        let mid = CGRect(x: 0.3, y: 0.45, width: 0.4, height: 0.05)
        switch shot {
        case .picture:
            return CreditsSample(frame: frame, features: CreditsFrameFeatures(
                meanLuma: 0.2, darkFraction: 0.1, litFraction: 0.9, dominantBinShare: 0.3),
                ncc: 0.4, planeHeight: 214, speech: speech, music: music)
        case .black:
            return CreditsSample(frame: frame, features: CreditsFrameFeatures(),
                                 planeHeight: 214, speech: speech, music: music)
        case .card:
            return CreditsSample(frame: frame, features: CreditsFrameFeatures(
                meanLuma: 0.02, darkFraction: 0.95, litFraction: 0.05, dominantBinShare: 0.96,
                textBoxes: [mid], textCoverage: 0.02),
                dy: 0, ncc: 1, planeHeight: 214, speech: speech, music: music)
        case .roll:
            let lines = (0..<4).map { CGRect(x: 0.3, y: 0.15 + 0.2 * Double($0), width: 0.4, height: 0.04) }
            return CreditsSample(frame: frame, features: CreditsFrameFeatures(
                meanLuma: 0.04, darkFraction: 0.9, litFraction: 0.1, dominantBinShare: 0.92,
                textBoxes: lines, textCoverage: 0.064),
                dy: 0.5, ncc: 0.95, planeHeight: 214, speech: speech, music: music)
        case .textOverPicture:
            return CreditsSample(frame: frame, features: CreditsFrameFeatures(
                meanLuma: 0.2, darkFraction: 0.1, litFraction: 0.9, dominantBinShare: 0.3,
                textBoxes: [mid], textCoverage: 0.02),
                ncc: 0.4, planeHeight: 214, speech: speech, music: music)
        }
    }

    /// A sample every half second through a script of shots and durations.
    private func film(_ script: [(Shot, Double)], start: Int = 0,
                      sound: (Shot) -> (Float, Float)? = { _ in nil }) -> [CreditsSample] {
        var result: [CreditsSample] = []
        var frame = start
        for (shot, seconds) in script {
            let end = frame + Int(seconds * fps)
            while frame < end {
                let scores = sound(shot)
                result.append(sample(shot, frame: frame, speech: scores?.0, music: scores?.1))
                frame += stride
            }
        }
        return result
    }

    private func block(_ samples: [CreditsSample]) -> (EndCreditsBlock?, [CreditsSampleKind]) {
        let kinds = CreditsDetector.classify(samples, fps: fps)
        return (CreditsDetector.endCreditsBlock(samples, kinds: kinds, fps: fps), kinds)
    }

    private func boundaries(_ samples: [CreditsSample]) -> [DCPMarkerLabel: CreditsBoundary] {
        let (found, kinds) = block(samples)
        guard let found else { return [:] }
        return Dictionary(uniqueKeysWithValues: CreditsDetector
            .endBoundaries(found, samples: samples, kinds: kinds, fps: fps).map { ($0.label, $0) })
    }

    // MARK: Classification

    func testEachShotIsRecognised() {
        let kinds = CreditsDetector.classify(film([(.picture, 5), (.black, 5), (.card, 5), (.roll, 5),
                                                   (.textOverPicture, 5)]), fps: fps)
        XCTAssertEqual(CreditsDetector.spans(kinds).map(\.kind),
                       [.picture, .black, .cardCredits, .rollingCredits, .textOverPicture])
    }

    /// The numbers measured on two real packages: dark footage is not a card.
    func testDarkFootageIsNotACardBackground() {
        let tuning = CreditsTuning.default
        // ASC StEM-2's low-key car scenes, which pulled FFEC into the film.
        XCTAssertFalse(tuning.isCardBackground(dominantShare: 0.84, litFraction: 0.245))
        XCTAssertFalse(tuning.isCardBackground(dominantShare: 0.90, litFraction: 0.225))
        XCTAssertFalse(tuning.isCardBackground(dominantShare: 0.53, litFraction: 0.552))
        // Real cards and a roll, StEM-2 and a real short film.
        XCTAssertTrue(tuning.isCardBackground(dominantShare: 0.92, litFraction: 0.087))
        XCTAssertTrue(tuning.isCardBackground(dominantShare: 0.99, litFraction: 0.013))
        XCTAssertTrue(tuning.isCardBackground(dominantShare: 0.95, litFraction: 0.055))
        // A white card with black text.
        XCTAssertTrue(tuning.isCardBackground(dominantShare: 0.98, litFraction: 0.97))
    }

    func testOneOddSampleNeitherStartsNorBreaksARun() {
        var samples = film([(.card, 10)])
        samples[8] = sample(.black, frame: samples[8].frame)
        XCTAssertEqual(CreditsDetector.spans(CreditsDetector.classify(samples, fps: fps)).map(\.kind), [.cardCredits])
    }

    /// A flat, lit picture climbing steadily is a roll even when no words were
    /// found in it; black climbing is still black.
    func testARollIsFoundByItsMotionAlone() {
        var samples = film([(.picture, 10), (.roll, 10), (.black, 5)])
        for i in samples.indices where samples[i].features.hasText {
            samples[i].features.textBoxes = []
            samples[i].features.textCoverage = 0
        }
        XCTAssertTrue(CreditsDetector.classify(samples, fps: fps).contains(.rollingCredits))

        var black = film([(.black, 10)])
        for i in black.indices { black[i].dy = 0.5; black[i].ncc = 0.95 }
        XCTAssertFalse(CreditsDetector.classify(black, fps: fps).contains(.rollingCredits))
    }

    /// One feature's densest wall of names: a quarter of the frame lit, no card
    /// background, no text found — but rising as one rigid sheet.
    func testADenseWallOfNamesStillRolls() {
        var samples = film([(.picture, 10), (.roll, 20), (.black, 5)])
        for i in samples.indices where samples[i].features.hasText {
            samples[i].features = CreditsFrameFeatures(meanLuma: 0.1, darkFraction: 0.78, litFraction: 0.23,
                                                       dominantBinShare: 0.8)
            samples[i].ncc = 1
        }
        let kinds = CreditsDetector.classify(samples, fps: fps)
        XCTAssertEqual(CreditsDetector.spans(kinds).map(\.kind), [.picture, .rollingCredits, .black])
    }

    /// One odd sample — the black a roll ends on, folded into its span — must
    /// not demote a hundred seconds of steady roll to cards.
    func testOneOddSpeedDoesNotUnmakeARoll() {
        var samples = film([(.picture, 10), (.roll, 100)])
        samples[samples.count - 1].dy = -6
        XCTAssertFalse(CreditsDetector.classify(samples, fps: fps).contains(.cardCredits))
    }

    /// Two seconds of moving text is a card that moved, not a roll.
    func testAShortRollIsACard() {
        let kinds = CreditsDetector.classify(film([(.picture, 10), (.roll, 2), (.picture, 10)]), fps: fps)
        XCTAssertFalse(kinds.contains(.rollingCredits))
        XCTAssertTrue(kinds.contains(.cardCredits))
    }

    // MARK: The end-credit block

    func testCardsThenRollThenBlack() throws {
        let samples = film([(.picture, 120), (.card, 12), (.roll, 60), (.black, 5)])
        let b = boundaries(samples)
        let cardStart = 120 * 24, rollStart = 132 * 24, rollEnd = 192 * 24

        let ffec = try XCTUnwrap(b[.ffec])
        XCTAssertEqual(ffec.insideFrame, cardStart)
        XCTAssertEqual(ffec.outsideKind, .picture)
        XCTAssertFalse(ffec.isMotionEdge)

        let ffmc = try XCTUnwrap(b[.ffmc])
        XCTAssertEqual(ffmc.insideFrame, rollStart)
        XCTAssertNil(ffmc.sameAs)
        XCTAssertTrue(ffmc.isMotionEdge, "a card followed by a roll: the edge is where it starts moving")

        let lfec = try XCTUnwrap(b[.lfec])
        XCTAssertEqual(lfec.insideFrame, rollStart - stride, "LFEC ends the CARDS, before the roll")
        XCTAssertTrue(lfec.isMotionEdge)

        let lfmc = try XCTUnwrap(b[.lfmc])
        XCTAssertEqual(lfmc.insideFrame, rollEnd - stride)
        XCTAssertEqual(lfmc.outsideKind, .black)
        XCTAssertGreaterThanOrEqual(ffmc.confidence, CreditsTuning.default.preselectConfidence)
    }

    /// RDD 52's note: no cards, so FFEC is the roll's first frame too, and
    /// LFEC borrows LFMC.
    func testARollAloneStartsBothAndLendsItsEnd() throws {
        let b = boundaries(film([(.picture, 120), (.roll, 90), (.black, 5)]))
        XCTAssertEqual(b[.ffec]?.insideFrame, b[.ffmc]?.insideFrame)
        XCTAssertEqual(try XCTUnwrap(b[.lfec]).sameAs, .lfmc)
        XCTAssertNil(b[.lfmc]?.sameAs)
    }

    /// No roll: FFMC borrows FFEC — legitimate, and also what a missed roll
    /// looks like, so it never starts ticked.
    func testCardsAloneLendFFMC() throws {
        let b = boundaries(film([(.picture, 120), (.card, 40), (.black, 5)]))
        let ffmc = try XCTUnwrap(b[.ffmc])
        XCTAssertEqual(ffmc.sameAs, .ffec)
        XCTAssertLessThan(ffmc.confidence, CreditsTuning.default.preselectConfidence)
        XCTAssertEqual(b[.lfmc]?.sameAs, .lfec)
    }

    func testAMidCreditSceneIsCrossed() {
        let samples = film([(.picture, 300), (.card, 30), (.picture, 60), (.roll, 90), (.black, 5)],
                           sound: { $0 == .picture ? (0.8, 0.1) : (0.05, 0.9) })
        XCTAssertEqual(boundaries(samples)[.ffec]?.insideFrame, 300 * 24)
    }

    func testAPostCreditSceneIsSteppedOver() {
        let samples = film([(.picture, 300), (.card, 20), (.roll, 60), (.black, 3), (.picture, 50), (.black, 2)])
        let b = boundaries(samples)
        XCTAssertEqual(b[.ffec]?.insideFrame, 300 * 24)
        XCTAssertEqual(b[.lfmc]?.insideFrame, 380 * 24 - stride, "LFMC is the roll's end, not the scene's")
    }

    /// "Three years later" on black before the last scene is not the start
    /// of the credits.
    func testAShortCardBeforeTheLastSceneIsNotTheCredits() {
        let samples = film([(.picture, 300), (.card, 3), (.picture, 90), (.roll, 120), (.black, 5)])
        XCTAssertEqual(boundaries(samples)[.ffec]?.insideFrame, 393 * 24)
    }

    /// A dark film with a text-like blip every minute: each gap is short, but
    /// together they are the film, not the credits.
    func testManyShortGapsDoNotChainIntoTheFilm() {
        var script: [(Shot, Double)] = [(.picture, 300)]
        for _ in 0..<5 { script += [(.card, 12), (.picture, 60)] }
        script += [(.card, 30), (.roll, 60), (.black, 5)]
        let firstCredits = (300 + 5 * 72) * 24
        let ffec = boundaries(film(script))[.ffec]?.insideFrame ?? 0
        XCTAssertGreaterThanOrEqual(ffec, firstCredits - 3 * 72 * 24,
                                    "at most the picture budget's worth of blips may join")
    }

    func testALongSceneEndsTheBlock() {
        let samples = film([(.picture, 300), (.card, 20), (.picture, 150), (.card, 30), (.roll, 60), (.black, 5)])
        XCTAssertEqual(boundaries(samples)[.ffec]?.insideFrame, 470 * 24)
    }

    /// Text beside footage joins the credits only when the sound agrees:
    /// music, nobody speaking.
    func testTextBesideFootageNeedsTheSoundToJoin() {
        let script: [(Shot, Double)] = [(.picture, 300), (.textOverPicture, 30), (.roll, 90), (.black, 5)]
        let silent = film(script)
        XCTAssertEqual(boundaries(silent)[.ffec]?.insideFrame, 330 * 24, "no sound: left out")

        let scored = film(script, sound: { $0 == .picture ? (0.7, 0.2) : (0.05, 0.9) })
        XCTAssertEqual(boundaries(scored)[.ffec]?.insideFrame, 300 * 24)

        let talking = film(script, sound: { _ in (0.8, 0.5) })
        XCTAssertEqual(boundaries(talking)[.ffec]?.insideFrame, 330 * 24, "dialogue: it is a scene")
    }

    func testNoCreditsAndTooLittleCreditsFindNothing() {
        XCTAssertNil(block(film([(.picture, 600), (.black, 5)])).0)
        XCTAssertNil(block(film([(.picture, 600), (.card, 8), (.black, 5)])).0)
    }

    func testCreditsAtTheWindowStartAskForAWiderWindow() throws {
        let (found, _) = block(film([(.card, 30), (.roll, 60), (.black, 5)]))
        XCTAssertTrue(try XCTUnwrap(found).reachesWindowStart)
        let (closed, _) = block(film([(.picture, 400), (.card, 30), (.roll, 60), (.black, 5)]))
        XCTAssertFalse(try XCTUnwrap(closed).reachesWindowStart)
    }

    func testTheSoundRaisesAndLowersConfidence() throws {
        let script: [(Shot, Double)] = [(.picture, 300), (.card, 30), (.black, 5)]
        let plain = try XCTUnwrap(boundaries(film(script))[.ffec]).confidence
        let music = try XCTUnwrap(boundaries(film(script, sound: { _ in (0.05, 0.9) }))[.ffec]).confidence
        let speech = try XCTUnwrap(boundaries(film(script, sound: { _ in (0.9, 0.1) }))[.ffec]).confidence
        XCTAssertGreaterThan(music, plain)
        XCTAssertLessThan(speech, plain)
    }

    // MARK: Title credits

    func testTitleCreditsSpanTheOpeningText() throws {
        let samples = film([(.black, 5), (.card, 4), (.picture, 30), (.textOverPicture, 3), (.picture, 200),
                            (.textOverPicture, 3), (.picture, 60)])
        let kinds = CreditsDetector.classify(samples, fps: fps)
        let found = CreditsDetector.titleBoundaries(samples, kinds: kinds, fps: fps)
        let fftc = try XCTUnwrap(found.first { $0.label == .fftc })
        let lftc = try XCTUnwrap(found.first { $0.label == .lftc })
        XCTAssertEqual(fftc.insideFrame, 5 * 24)
        XCTAssertEqual(lftc.insideFrame, 42 * 24 - stride, "the gap of 200 s ends the titles")
        XCTAssertLessThan(fftc.confidence, CreditsTuning.default.preselectConfidence)

        let start = try XCTUnwrap(CreditsDetector.titleCandidates(samples, kinds: kinds, fps: fps).first).samples.lowerBound
        let worded = CreditsDetector.titleBoundaries(
            samples, kinds: kinds, readings: [start: CreditsTextReading(lines: ["Un film de Jeanne Dupont"])], fps: fps)
        XCTAssertGreaterThan(worded[0].confidence, fftc.confidence)
        XCTAssertLessThan(worded[0].confidence, CreditsTuning.default.preselectConfidence,
                          "title credits never start ticked")
    }

    /// One feature's opening: credit cards, then a prose intertitle, then the
    /// film — with lamps in the party scenes that Vision boxes as text.
    func testTitlesStopAtProseAndIgnoreUnreadableText() throws {
        let samples = film([(.black, 5), (.card, 60), (.black, 3), (.card, 18), (.black, 3),
                            (.picture, 45), (.textOverPicture, 3), (.picture, 30), (.textOverPicture, 5),
                            (.picture, 200)])
        let kinds = CreditsDetector.classify(samples, fps: fps)
        let candidates = CreditsDetector.titleCandidates(samples, kinds: kinds, fps: fps)
        XCTAssertEqual(candidates.count, 4)
        let readings: [Int: CreditsTextReading] = [
            candidates[0].samples.lowerBound: CreditsTextReading(lines: ["avec la participation de", "TÉLÉVISION EXEMPLE"]),
            candidates[1].samples.lowerBound: CreditsTextReading(lines: [
                "Au printemps, après un long hiver,", "la ville rouvre ses portes aux voyageurs du monde entier.",
                "Au nord, les ateliers reprennent lentement leur travail.",
                "Le conseil s'installe pour la saison dans la vieille halle."]),
            candidates[2].samples.lowerBound: CreditsTextReading(lines: ["I"]),
            candidates[3].samples.lowerBound: CreditsTextReading(lines: []),
        ]
        let found = CreditsDetector.titleBoundaries(samples, kinds: kinds, readings: readings, fps: fps)
        XCTAssertEqual(found.first { $0.label == .fftc }?.insideFrame, 5 * 24)
        XCTAssertEqual(found.first { $0.label == .lftc }?.insideFrame, 65 * 24 - stride,
                       "the titles end on the last card before the prose")

        // Without readings the prose and the lamps chain the titles on.
        let unread = CreditsDetector.titleBoundaries(samples, kinds: kinds, fps: fps)
        XCTAssertGreaterThan(try XCTUnwrap(unread.first { $0.label == .lftc }).insideFrame, 65 * 24)
    }

    /// The same feature: a logo reel, a black the majority filter folds away,
    /// then a "… présentent" card. FFTC is on that card.
    func testTitlesOpenOnThePresentsCardAfterTheLogos() throws {
        let samples = film([(.black, 3), (.card, 20), (.black, 1), (.card, 6), (.black, 1), (.card, 30),
                            (.picture, 300)])
        let kinds = CreditsDetector.classify(samples, fps: fps)
        let pieces = CreditsDetector.titleCandidates(samples, kinds: kinds, fps: fps)
        XCTAssertEqual(pieces.count, 3, "one piece per card, cut at the black between them")
        let readings: [Int: CreditsTextReading] = [
            pieces[0].samples.lowerBound: CreditsTextReading(lines: ["CANAL EXEMPLE"]),
            pieces[1].samples.lowerBound: CreditsTextReading(lines: ["ALPHA et BRAVO FILMS", "présentent"]),
            pieces[2].samples.lowerBound: CreditsTextReading(lines: ["un film de", "Jeanne Dupont"]),
        ]
        let found = CreditsDetector.titleBoundaries(samples, kinds: kinds, readings: readings, fps: fps)
        XCTAssertEqual(found.first { $0.label == .fftc }?.insideFrame, samples[pieces[1].samples.lowerBound].frame)
        XCTAssertEqual(found.first { $0.label == .lftc }?.insideFrame, samples[pieces[2].samples.upperBound - 1].frame)

        // No "presents" card: the first text, as before.
        let plain = CreditsDetector.titleBoundaries(samples, kinds: kinds, readings: [:], fps: fps)
        XCTAssertEqual(plain.first { $0.label == .fftc }?.insideFrame, samples[pieces[0].samples.lowerBound].frame)
    }

    func testPresentsIsAWholeWord() {
        XCTAssertTrue(CreditsTextReading(lines: ["ALPHA et BRAVO FILMS", "présentent"]).presents)
        XCTAssertTrue(CreditsTextReading(lines: ["BIG STUDIO PICTURES PRESENTS"]).presents)
        XCTAssertFalse(CreditsTextReading(lines: ["Presentation by the Belgian Tax Shelter"]).presents)
    }

    func testReadingTellsProseFromCredits() {
        XCTAssertTrue(CreditsTextReading(lines: ["Au printemps, après un long hiver,",
                                                 "la ville rouvre ses portes aux voyageurs du monde entier.",
                                                 "Au nord, les ateliers reprennent lentement leur travail."]).isProse)
        XCTAssertFalse(CreditsTextReading(lines: ["en association avec", "SOFICA EXEMPLE 4", "CINEFONDS 9"]).isProse)
        XCTAssertFalse(CreditsTextReading(lines: ["Jane Q. Doe", "John Smith Jr.", "Dr. Example"]).isProse,
                       "initials and abbreviations are not sentences")
        XCTAssertFalse(CreditsTextReading(lines: ["I", "·"]).isText)
        XCTAssertTrue(CreditsTextReading(lines: ["ALPHA et BRAVO FILMS", "présentent"]).isText)
    }

    func testCreditsVocabulary() {
        XCTAssertTrue(CreditsVocabulary.matches("Un film de Jeanne Dupont"))
        XCTAssertTrue(CreditsVocabulary.matches("DIRECTED BY JANE DOE"))
        XCTAssertFalse(CreditsVocabulary.matches("HOTEL DU NORD"))
    }

    // MARK: Refinement

    private func dense(_ from: Int, _ kinds: [(DenseShot, Int)]) -> [CreditsDenseFrame] {
        var result: [CreditsDenseFrame] = []
        var frame = from
        let pictureHistogram: [Float] = (0..<16).map { $0 >= 4 && $0 < 12 ? 0.125 : 0 }
        let darkHistogram: [Float] = (0..<16).map { $0 == 0 ? 0.97 : ($0 == 12 ? 0.03 : 0) }
        for (shot, count) in kinds {
            for _ in 0..<count {
                switch shot {
                case .picture:
                    result.append(CreditsDenseFrame(frame: frame, litFraction: 0.9, darkFraction: 0.1,
                                                    hasText: false, histogram: pictureHistogram, ncc: 0.9))
                case .black:
                    result.append(CreditsDenseFrame(frame: frame, litFraction: 0, darkFraction: 1,
                                                    hasText: false, histogram: [1] + [Float](repeating: 0, count: 15),
                                                    peak: 0))
                case .fadingIn:
                    result.append(CreditsDenseFrame(frame: frame, litFraction: 0.01, darkFraction: 0.99,
                                                    hasText: false, histogram: darkHistogram, ncc: 0.9, peak: 0.02))
                case .card:
                    result.append(CreditsDenseFrame(frame: frame, litFraction: 0.03, darkFraction: 0.97,
                                                    hasText: true, histogram: darkHistogram, dy: 0, ncc: 1))
                case .rollCut:
                    result.append(CreditsDenseFrame(frame: frame, litFraction: 0.05, darkFraction: 0.95,
                                                    hasText: true, histogram: darkHistogram, dy: 3, ncc: 0.1))
                case .rolling:
                    result.append(CreditsDenseFrame(frame: frame, litFraction: 0.05, darkFraction: 0.95,
                                                    hasText: true, histogram: darkHistogram, dy: 0.5, ncc: 0.95))
                }
                frame += 1
            }
        }
        return result
    }
    private enum DenseShot { case picture, black, fadingIn, card, rollCut, rolling }

    private func boundary(_ label: DCPMarkerLabel, _ edge: CreditsBoundary.Edge, inside: Int, outside: Int,
                          outsideKind: CreditsSampleKind, moves: Bool = false) -> CreditsBoundary {
        CreditsBoundary(label: label, edge: edge, insideFrame: inside, outsideFrame: outside,
                        outsideKind: outsideKind, insideMoves: moves, confidence: 0.8)
    }

    func testAHardCutIntoTheCredits() {
        let frames = dense(1000, [(.picture, 17), (.card, 20)])
        let r = CreditsDetector.refine(boundary(.ffec, .rise, inside: 1024, outside: 1012, outsideKind: .picture),
                                       dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 1017, reason: .cutToCredits, isClear: true))
    }

    /// "Any intensity": the first lit frame of the fade, not the first
    /// frame the text can be read on.
    func testAFadeFromBlackStartsAtItsFirstLitFrame() {
        let frames = dense(1000, [(.picture, 5), (.black, 10), (.fadingIn, 4), (.card, 20)])
        let r = CreditsDetector.refine(boundary(.ffec, .rise, inside: 1024, outside: 1012, outsideKind: .black),
                                       dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 1015, reason: .outOfBlack, isClear: true))
    }

    /// ASC StEM-2's director card fades in from black; its first frame is
    /// barely there, and it is the hand-placed FFEC.
    func testTheFaintestFirstFrameOfAFadeCounts() {
        var frames = dense(1000, [(.picture, 5), (.black, 10), (.fadingIn, 4), (.card, 20)])
        frames[15].litFraction = 0
        frames[15].peak = 0.0004
        let r = CreditsDetector.refine(boundary(.ffec, .rise, inside: 1024, outside: 1012, outsideKind: .black),
                                       dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 1015, reason: .outOfBlack, isClear: true))
    }

    func testACardThatStartsToRoll() {
        let frames = dense(1000, [(.card, 21), (.rolling, 20)])
        let r = CreditsDetector.refine(boundary(.ffmc, .rise, inside: 1024, outside: 1012,
                                                outsideKind: .cardCredits, moves: true), dense: frames)
        XCTAssertEqual(r.frame, 1021)
        XCTAssertEqual(r.reason, .rollStarts(secondsPerScreen: nil))
    }

    /// A roll that cuts in: its first frame matches nothing before it, so
    /// its motion starts being measured one frame late.
    func testARollThatCutsInStartsOnItsFirstFrame() {
        let frames = dense(1000, [(.card, 21), (.rollCut, 1), (.rolling, 20)])
        let ffmc = CreditsDetector.refine(boundary(.ffmc, .rise, inside: 1024, outside: 1012,
                                                   outsideKind: .cardCredits, moves: true), dense: frames)
        XCTAssertEqual(ffmc.frame, 1021)
        let lfec = CreditsDetector.refine(boundary(.lfec, .fall, inside: 1012, outside: 1024,
                                                   outsideKind: .rollingCredits), dense: frames)
        XCTAssertEqual(lfec, CreditsRefinement(frame: 1020, reason: .beforeRoll, isClear: true))
    }

    /// The roll's last sample was the black after it (one feature ends on
    /// seven black frames): LFMC is still the last frame with text.
    func testAnEdgeSampleInTheBlackStepsBackToTheLight() {
        let frames = dense(2000, [(.rolling, 19), (.black, 20)])
        let r = CreditsDetector.refine(boundary(.lfmc, .fall, inside: 2024, outside: 2036,
                                                outsideKind: .black, moves: true), dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 2018, reason: .intoBlack, isClear: true))
    }

    func testTheLastLitFrameBeforeBlack() {
        let frames = dense(2000, [(.rolling, 19), (.black, 20)])
        let r = CreditsDetector.refine(boundary(.lfmc, .fall, inside: 2012, outside: 2024,
                                                outsideKind: .black, moves: true), dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 2018, reason: .intoBlack, isClear: true))
    }

    /// A fade ends on its last trace of light: dim logos that no text finder
    /// reads and no fixed level calls lit are still the credits (a real short film,
    /// where a fixed level put LFEC inside the fade).
    func testAFadeToBlackEndsOnItsLastTraceOfLight() {
        var frames = dense(2000, [(.card, 13), (.black, 20)])
        for i in 13..<18 { frames[i].peak = 0.003 }
        let r = CreditsDetector.refine(boundary(.lfec, .fall, inside: 2012, outside: 2024, outsideKind: .black),
                                       dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 2017, reason: .intoBlack, isClear: true))
    }

    func testTheSearchReachesFurtherIntoBlack() {
        let b = boundary(.lfec, .fall, inside: 2012, outside: 2024, outsideKind: .black)
        XCTAssertEqual(b.searchRange(stride: 12), 2000...2084)
        let cut = boundary(.lfec, .fall, inside: 2012, outside: 2024, outsideKind: .picture)
        XCTAssertEqual(cut.searchRange(stride: 12), 2000...2036)
    }

    func testARollThatStopsOnACard() {
        let frames = dense(2000, [(.rolling, 17), (.card, 20)])
        let r = CreditsDetector.refine(boundary(.lfmc, .fall, inside: 2012, outside: 2024,
                                                outsideKind: .cardCredits, moves: true), dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 2016, reason: .rollStops, isClear: true))
    }

    func testNoClearEdgeFallsBackToTheTextAndSaysSo() {
        // Text over picture fading in with no cut: every frame looks alike.
        var frames = dense(1000, [(.picture, 36)])
        for i in 20..<36 { frames[i].hasText = true }
        let r = CreditsDetector.refine(boundary(.ffec, .rise, inside: 1024, outside: 1012, outsideKind: .picture),
                                       dense: frames)
        XCTAssertEqual(r, CreditsRefinement(frame: 1020, reason: .textAppears, isClear: false))
    }

    // MARK: Proposals

    func testProposalsKeepTheirOrderAndFindTheirReel() throws {
        let boundaries = [
            boundary(.ffec, .rise, inside: 1500, outside: 1488, outsideKind: .picture),
            boundary(.ffmc, .rise, inside: 1700, outside: 1688, outsideKind: .cardCredits, moves: true),
        ]
        let refinements: [DCPMarkerLabel: CreditsRefinement] = [
            .ffec: CreditsRefinement(frame: 1495, reason: .cutToCredits, isClear: true),
            // A refinement that slid the wrong way: FFMC can never precede FFEC.
            .ffmc: CreditsRefinement(frame: 1400, reason: .rollStarts(secondsPerScreen: 10), isClear: true),
        ]
        let proposals = CreditsDetector.proposals(for: boundaries, refinements: refinements,
                                                  options: .endCreditStarts, reelDurations: [1000, 2000])
        XCTAssertEqual(proposals.map(\.label), [.ffec, .ffmc])
        let ffec = try XCTUnwrap(proposals.first)
        XCTAssertEqual(ffec.compositionFrame, 1495)
        XCTAssertEqual(ffec.reel, 1)
        XCTAssertEqual(ffec.offset, 495)
        XCTAssertEqual(proposals[1].compositionFrame, 1495)
    }

    func testABorrowedMarkerTakesItsPartnersSettledFrame() {
        var ffmc = boundary(.ffmc, .rise, inside: 1500, outside: 1488, outsideKind: .picture)
        ffmc.sameAs = .ffec
        ffmc.confidence = 0.6
        let proposals = CreditsDetector.proposals(
            for: [boundary(.ffec, .rise, inside: 1500, outside: 1488, outsideKind: .picture), ffmc],
            refinements: [.ffec: CreditsRefinement(frame: 1497, reason: .cutToCredits, isClear: true)],
            options: [.endCreditStarts], reelDurations: [3000])
        XCTAssertEqual(proposals.last?.compositionFrame, 1497)
        XCTAssertEqual(proposals.last?.reason, .sameAs(.ffec))
    }

    func testOnlyTheRequestedLabelsComeBack() {
        let boundaries = [
            boundary(.ffec, .rise, inside: 100, outside: 88, outsideKind: .picture),
            boundary(.lfec, .fall, inside: 400, outside: 412, outsideKind: .black),
        ]
        let proposals = CreditsDetector.proposals(for: boundaries, refinements: [:],
                                                  options: .endCreditEnds, reelDurations: [1000])
        XCTAssertEqual(proposals.map(\.label), [.lfec])
    }

    func testTimebaseCrossesReels() throws {
        let place = try XCTUnwrap(CreditsTimebase.locate(2500, reelDurations: [1000, 1000, 1000]))
        XCTAssertEqual(place.reel, 2)
        XCTAssertEqual(place.offset, 500)
        XCTAssertNil(CreditsTimebase.locate(3000, reelDurations: [1000, 1000, 1000]))
        XCTAssertEqual(CreditsTimebase.compositionFrame(reel: 2, offset: 500, reelDurations: [1000, 1000, 1000]), 2500)
    }
}
