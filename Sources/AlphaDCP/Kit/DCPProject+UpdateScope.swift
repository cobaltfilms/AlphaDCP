import Foundation

// MARK: - What "Update DCP" saves
//
// Update DCP writes the project's compositions — their CPL metadata and
// markers — back into the package they came from. It does not write the
// project file, so anything else edited since the project was last saved or
// opened (the packaging options, encryption among them, the Bin, the naming
// fields) is still unsaved afterwards and must keep the edited mark.

extension DCPProject {

    /// The project with what Update DCP writes into a package set aside, so
    /// two projects compare on the rest alone.
    public var outsideUpdateDCPScope: DCPProject {
        var copy = self
        copy.compositions = []
        copy.cplMetadata = DCPCPLMetadata()
        copy.compositionMetadata = nil
        copy.markers = []
        return copy
    }

    /// True when, after Update DCP, this project still holds changes since
    /// `baseline` (the project as last saved or opened) that it did not write.
    public func hasChangesUpdateDCPDoesNotSave(since baseline: DCPProject) -> Bool {
        outsideUpdateDCPScope != baseline.outsideUpdateDCPScope
    }

    /// `baseline` with what Update DCP has just written taken from this
    /// project: the new reference for the next question.
    public func absorbingUpdateDCPScope(into baseline: DCPProject) -> DCPProject {
        var next = baseline
        next.compositions = compositions
        next.cplMetadata = cplMetadata
        next.compositionMetadata = compositionMetadata
        next.markers = markers
        return next
    }
}
