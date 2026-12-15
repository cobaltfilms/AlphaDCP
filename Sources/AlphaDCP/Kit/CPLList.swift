import Foundation
import AlphaSubDCPRead

// MARK: - The Composition pane as a list
//
// The Composition pane under the viewer shows one CPL at a time behind its
// tabs. Its list form shows every CPL of the project on its own line — the
// tab's short label, then the CPL's whole name — so the names of one
// package's versions can be read one under the other and checked against
// each other. Plain text, aligned: the names are not parsed, split or
// coloured here.
//
// Pure, so what the list shows is tested without a window.

public enum CPLList {

    /// One line of the list.
    public struct Row: Equatable, Identifiable, Sendable {
        public var id: UUID
        /// The CPL's place in the tab order, from 0.
        public var index: Int
        /// What its tab says: "2 · EN-FR", "CPL 3".
        public var label: CPLTabLabel.Label
        /// The CPL's whole name, as stored ("" when it has none).
        public var title: String
        /// The CPL the window is showing.
        public var isCurrent: Bool

        /// The title is the label a CPL is given when it is made ("CPL 2")
        /// or nothing: a place to name, said so on the line, as the
        /// navigator's outline did (`DCPPackageName.isUnnamedCPLTitle`).
        public var isUnnamed: Bool { DCPPackageName.isUnnamedCPLTitle(title) }
    }

    /// The list's lines, in tab order: one per CPL.
    ///
    /// - Parameters:
    ///   - labels: the tabs' labels, as the tab strip draws them
    ///     (`CPLTabLabel.labels`), so a line and its tab never disagree.
    ///   - currentID: the CPL the window shows. When it is none of these —
    ///     nothing selected yet — the first is current, as the tabs show it.
    public static func rows(compositions: [DCPComposition], labels: [CPLTabLabel.Label],
                            currentID: UUID?) -> [Row] {
        let current = compositions.contains(where: { $0.uuid == currentID })
            ? currentID : compositions.first?.uuid
        return compositions.enumerated().map { index, composition in
            let label = labels.indices.contains(index)
                ? labels[index]
                : CPLTabLabel.Label(ordinal: index + 1, text: CPLTabLabel.position(index),
                                    help: CPLTabLabel.position(index))
            return Row(id: composition.uuid, index: index, label: label,
                       title: composition.title, isCurrent: composition.uuid == current)
        }
    }
}
