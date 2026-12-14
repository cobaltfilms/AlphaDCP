//
//  AlphaDCPModel+UpdatePackage.swift
//
//  "Update DCP": writing a corrected CPL back into the package it came from,
//  instead of exporting a new one beside it.
//
//  Most corrections after an import — a distributor, a rating, a marker, the
//  luminance the grade was made for — change nothing but XML. A full export
//  copies the essence to change forty characters and, because every export
//  mints new asset ids, hands back a DIFFERENT package that has to be
//  re-delivered rather than corrected.
//

import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubUI
import AlphaDCPKit

extension AlphaDCPModel {

    /// Whether this project can be written back into the package it was opened
    /// from, and what stands in the way when it cannot.
    var packageUpdateEligibility: DCPPackageUpdater.Eligibility {
        guard let store else {
            return DCPPackageUpdater.eligibility(DCPPackageUpdater.Situation())
        }
        let project = store.project
        let packageURL = project.sourcePackagePath.map { URL(fileURLWithPath: $0) }
        let writable = packageURL.map {
            FileManager.default.isWritableFile(atPath: $0.path)
        } ?? false

        // Essence changes are the thing an update must never attempt: an
        // authored subtitle has no track file yet, and a re-assigned asset
        // points at essence this package does not contain.
        let authored = project.compositions.contains { composition in
            composition.reels.contains { reel in
                reel.subtitle?.isReelEditorSubtitle == true
                    || reel.picture?.packagePath == nil
                    || reel.sound?.packagePath == nil
            }
        }

        return DCPPackageUpdater.eligibility(DCPPackageUpdater.Situation(
            packageURL: packageURL,
            packageIsWritable: writable,
            packageIsSigned: packageIsSigned,
            signerAvailable: (try? DCPSigner.shared()) != nil,
            essenceWouldChange: authored,
            cplNameChanged: false,
            reelStructureChanged: false))
    }

    /// True when a CPL in the opened package carries a `<Signature>`.
    ///
    /// Read from disk rather than remembered: the question is what the package
    /// says now, and a project that has been open for an hour is not evidence.
    var packageIsSigned: Bool {
        guard let path = store?.project.sourcePackagePath else { return false }
        let root = URL(fileURLWithPath: path)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.lowercased().hasSuffix(".xml") {
            guard let text = try? String(contentsOf: root.appendingPathComponent(name),
                                         encoding: .utf8) else { continue }
            if text.contains("<Signature") || text.contains(":Signature") { return true }
        }
        return false
    }

    var canUpdatePackage: Bool {
        store != nil && !isExporting && packageUpdateEligibility.canUpdate
    }

    /// Rewrite the opened package's CPLs from the project, in place.
    func updatePackage() {
        guard let store else { return }
        let eligibility = packageUpdateEligibility
        guard eligibility.canUpdate else {
            show(eligibility.blockers.joined(separator: "\n\n"), duration: 12)
            return
        }
        guard let path = store.project.sourcePackagePath else { return }
        let packageURL = URL(fileURLWithPath: path)

        // Writing into a delivered package is not undoable, so it is confirmed
        // — with the package named, because "are you sure" answers nothing.
        let alert = NSAlert()
        alert.messageText = String(localized: "Update “\(packageURL.lastPathComponent)” in place?")
        alert.informativeText = String(localized: "The composition playlist, the packing list and the asset map are rewritten with this project's metadata and markers. Picture, sound and subtitle files are not touched, and the package keeps its identity.\n\nThis writes over the files in that folder and cannot be undone.")
        if packageIsSigned {
            // Rewriting a signed CPL means signing it again, and the only
            // signer there is to sign with is this Mac's. Said before, not
            // discovered by whoever checks the signature next.
            alert.informativeText += "\n\n" + String(localized: "This package is signed. Its composition playlist and packing list will be signed again with this Mac's signer, which replaces the signature of whoever made it.")
        }
        alert.addButton(withTitle: String(localized: "Update"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let updates = try compositionCPLUpdates(project: store.project)
            guard !updates.isEmpty else {
                show(String(localized: "There is nothing to write back — this project holds no composition from that package."), duration: 8)
                return
            }
            let signer = packageIsSigned ? try? DCPSigner.shared() : nil
            let result = try DCPPackageUpdater.update(packageURL: packageURL,
                                                      cpls: updates,
                                                      signer: signer)
            exportWarnings = result.warnings
            let names = result.updated.map(\.lastPathComponent).joined(separator: ", ")
            show(String(localized: "Updated \(packageURL.lastPathComponent): \(names)."), duration: 10)
            isDirty = false
        } catch {
            show(error.localizedDescription, duration: 12)
        }
    }

    /// One rebuilt CPL per composition, each keeping the Id and reel Ids it was
    /// imported with — that identity is the whole point of updating in place.
    private func compositionCPLUpdates(project: DCPProject) throws -> [DCPPackageUpdater.CPLUpdate] {
        var updates: [DCPPackageUpdater.CPLUpdate] = []
        for composition in project.compositions {
            let request = DCPExportPlanner.updateRequest(
                project: project,
                composition: composition,
                fallbackAspectField: namingAspectField,
                soundChannels: Self.soundChannelCount(of: composition))
            let xml = DCPPackageWriter.buildCPL(
                request: request,
                // The name on disk, not one derived from the naming fields: a
                // renamed CPL is a different package and `eligibility` refuses
                // it, so here the existing identity is preserved.
                cplName: composition.title,
                cplUUID: composition.uuid,
                subtitleRefs: composition.reels.map(\.subtitle),
                subtitleLanguage: composition.reels.compactMap { $0.subtitle?.language }.first,
                firstReelDuration: composition.reels.first?.durationEditUnits ?? 0,
                reelUUIDs: composition.reels.map(\.uuid))
            updates.append(DCPPackageUpdater.CPLUpdate(cplID: composition.uuid,
                                                        xml: Data(xml.utf8)))
        }
        return updates
    }
}

// MARK: - What the sound track file holds

extension AlphaDCPModel {

    /// The channel count of the composition's sound track file, read from its
    /// header — the same probe the export panel makes, and the only place the
    /// answer lives. nil when there is no sound or the file cannot be read.
    nonisolated static func soundChannelCount(of composition: DCPComposition) -> Int? {
        guard let path = composition.reels.compactMap({ $0.sound?.filePath }).first,
              let layout = SMPTEMXFWriter.probePCM(URL(fileURLWithPath: path)),
              layout.channelCount > 0 else { return nil }
        return layout.channelCount
    }
}

// MARK: - One answer for the picture areas

extension AlphaDCPModel {

    /// The naming helper's aspect field (`F-137`), for a composition whose own
    /// title states none — see `DCPExportPlanner.resolvedPictureAreas`.
    var namingAspectField: String? {
        let field = naming.aspectRatio.trimmingCharacters(in: .whitespaces)
        return field.isEmpty ? nil : field
    }

    /// The stored and active picture areas of `composition` as the Metadata
    /// tab shows them and as its CPL is written — the one question the player,
    /// the detached windows, the SDI feed and the video export all ask.
    func pictureAreas(for composition: DCPComposition?) -> (stored: CGSize, active: CGSize)? {
        store?.project.pictureAreas(for: composition, fallbackAspectField: namingAspectField)
    }
}
