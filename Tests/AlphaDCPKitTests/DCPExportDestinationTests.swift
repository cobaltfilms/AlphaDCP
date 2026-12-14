import XCTest
@testable import AlphaDCPKit

/// An export never writes into a package folder that is already there: the
/// writer would do it without a word, and a cancelled job cannot clean up a
/// folder it did not make. These pin the decision — what counts as taken, and
/// which name is offered instead.
final class DCPExportDestinationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("destination-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func folder(_ name: String, holding files: [String] = []) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for file in files { try Data("x".utf8).write(to: url.appendingPathComponent(file)) }
        return url
    }

    // MARK: Occupied

    func testNothingThereIsNotOccupied() {
        XCTAssertFalse(DCPExportDestination.isOccupied(root.appendingPathComponent("Film")))
    }

    func testAnEmptyFolderIsNotOccupied() throws {
        XCTAssertFalse(DCPExportDestination.isOccupied(try folder("Film")))
    }

    func testAFolderTheFinderOnlyLookedAtIsNotOccupied() throws {
        XCTAssertFalse(DCPExportDestination.isOccupied(try folder("Film", holding: [".DS_Store"])))
    }

    func testAFolderHoldingAnythingIsOccupied() throws {
        XCTAssertTrue(DCPExportDestination.isOccupied(try folder("Film", holding: ["ASSETMAP"])))
        XCTAssertTrue(DCPExportDestination.isOccupied(try folder("Partial", holding: [".DS_Store", "a_video.mxf"])))
        try folder("Outer/Inner")
        XCTAssertTrue(DCPExportDestination.isOccupied(root.appendingPathComponent("Outer")),
                      "a subfolder is something")
    }

    func testAFileOfThatNameIsOccupied() throws {
        let file = root.appendingPathComponent("Film")
        try Data("x".utf8).write(to: file)
        XCTAssertTrue(DCPExportDestination.isOccupied(file))
    }

    // MARK: Empty, and what was in it
    //
    // The same answer the job queue takes a folder over on: whatever is not
    // occupied and is there, a job can claim.

    func testAnEmptyFolderReportsWhatItHeld() throws {
        XCTAssertEqual(DCPExportDestination.emptyFolderLeftovers(at: try folder("Film")), [])
        XCTAssertEqual(DCPExportDestination.emptyFolderLeftovers(
            at: try folder("Seen", holding: [".DS_Store"])), [".DS_Store"])
    }

    func testOnlyAnEmptyFolderHasLeftovers() throws {
        XCTAssertNil(DCPExportDestination.emptyFolderLeftovers(at: root.appendingPathComponent("Nothing")))
        XCTAssertNil(DCPExportDestination.emptyFolderLeftovers(
            at: try folder("Partial", holding: [".DS_Store", "a_video.mxf"])))
        let file = root.appendingPathComponent("AFile")
        try Data("x".utf8).write(to: file)
        XCTAssertNil(DCPExportDestination.emptyFolderLeftovers(at: file))
    }

    /// Every existing path is one or the other, never both and never neither.
    func testAnExistingPathIsEitherOccupiedOrAnEmptyFolder() throws {
        let file = root.appendingPathComponent("File")
        try Data("x".utf8).write(to: file)
        try folder("Outer/Inner")
        let paths = [try folder("Empty"), try folder("Seen", holding: [".DS_Store"]),
                     try folder("Held", holding: ["ASSETMAP"]),
                     root.appendingPathComponent("Outer"), file]
        for path in paths {
            XCTAssertNotEqual(DCPExportDestination.isOccupied(path),
                              DCPExportDestination.emptyFolderLeftovers(at: path) != nil,
                              path.lastPathComponent)
        }
    }

    // MARK: The next free name

    func testTheFirstFreeNameIsTwo() throws {
        try folder("Film", holding: ["ASSETMAP"])
        XCTAssertEqual(DCPExportDestination.freeName(for: "Film", in: root), "Film 2")
    }

    func testTakenNumbersAreSkippedEvenWhenEmpty() throws {
        try folder("Film", holding: ["ASSETMAP"])
        try folder("Film 2", holding: ["ASSETMAP"])
        // Empty, but somebody's: a new name is a path with nothing at it.
        try folder("Film 3")
        try Data("x".utf8).write(to: root.appendingPathComponent("Film 4"))
        XCTAssertEqual(DCPExportDestination.freeName(for: "Film", in: root), "Film 5")
    }

    func testNamesToAvoidAreSkippedWhateverTheirCase() throws {
        XCTAssertEqual(DCPExportDestination.freeName(for: "Film", in: root,
                                                     avoiding: ["film 2", "Film 3"]), "Film 4")
    }

    // MARK: A whole export

    func testAFreeDestinationChangesNothing() throws {
        try folder("Film")   // empty: written into as it is
        let resolution = DCPExportDestination.resolve(names: ["Film"], in: root)
        XCTAssertEqual(resolution.names, ["Film"])
        XCTAssertTrue(resolution.renames.isEmpty)
    }

    func testAnOccupiedFolderIsRenamedBesideIt() throws {
        try folder("Film", holding: ["ASSETMAP", "a_video.mxf"])
        let resolution = DCPExportDestination.resolve(names: ["Film"], in: root)
        XCTAssertEqual(resolution.names, ["Film 2"])
        XCTAssertEqual(resolution.renames,
                       [.init(original: "Film", replacement: "Film 2", existsOnDisk: true)])
        // Nothing was touched to decide it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["Film"])
    }

    func testOnlyTheVersionFilesThatCollideAreRenamed() throws {
        try folder("Film_VF-2", holding: ["ASSETMAP"])
        let resolution = DCPExportDestination.resolve(
            names: ["Film_VF-1", "Film_VF-2", "Film_VF-3"], in: root)
        XCTAssertEqual(resolution.names, ["Film_VF-1", "Film_VF-2 2", "Film_VF-3"])
        XCTAssertEqual(resolution.renames.map(\.original), ["Film_VF-2"])
    }

    func testAReplacementNeverLandsOnAnotherPackageOfTheSameExport() throws {
        try folder("Film", holding: ["ASSETMAP"])
        // "Film 2" is free on disk, but this export writes it too.
        let resolution = DCPExportDestination.resolve(names: ["Film", "Film 2"], in: root)
        XCTAssertEqual(resolution.names, ["Film 3", "Film 2"])
        XCTAssertEqual(Set(resolution.names).count, 2)
    }

    func testTheSameNameTwiceInOneExportIsTwoFolders() {
        let resolution = DCPExportDestination.resolve(names: ["Film", "Film"], in: root)
        XCTAssertEqual(resolution.names, ["Film", "Film 2"])
        XCTAssertEqual(resolution.renames,
                       [.init(original: "Film", replacement: "Film 2", existsOnDisk: false)])
    }

    func testANameAnExportInTheQueueWillWriteIsTaken() throws {
        // Not on disk yet — the first export has not started.
        let resolution = DCPExportDestination.resolve(names: ["Film"], in: root,
                                                      reserved: ["Film", "Film 2"])
        XCTAssertEqual(resolution.names, ["Film 3"])
        XCTAssertEqual(resolution.renames,
                       [.init(original: "Film", replacement: "Film 3", existsOnDisk: false)])
    }

    /// The open panel reopens inside the package that was just imported.
    func testAFolderInsideAPackageIsRecognised() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("enclosing-\(UUID().uuidString)")
        let package = root.appendingPathComponent("FILM_OV")
        let inner = package.appendingPathComponent("sub")
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        XCTAssertNil(DCPExportDestination.enclosingPackage(of: package))
        try Data().write(to: package.appendingPathComponent("ASSETMAP.xml"))
        XCTAssertEqual(DCPExportDestination.enclosingPackage(of: package)?.lastPathComponent, "FILM_OV")
        XCTAssertEqual(DCPExportDestination.enclosingPackage(of: inner)?.lastPathComponent, "FILM_OV")
        XCTAssertNil(DCPExportDestination.enclosingPackage(of: root))
    }
}
