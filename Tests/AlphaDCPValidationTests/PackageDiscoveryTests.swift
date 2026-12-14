import XCTest
@testable import AlphaDCPValidation

/// Discovery is the capability the old reader simply did not have: it required
/// you to already know where the DCP was. The realistic QC input is a delivery
/// drive, so the property under test throughout is "point it at the top and it
/// finds every package below, and nothing that is not one".
final class PackageDiscoveryTests: XCTestCase {

    func testFindsEveryPackageInATree() throws {
        let tmp = TempDir()
        let drive = tmp.url.appendingPathComponent("DELIVERY", isDirectory: true)
        let nested = drive.appendingPathComponent("VFs", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        _ = try SyntheticPackage.make(named: "FILM_OV", in: drive)
        _ = try SyntheticPackage.make(named: "FILM_VF_FR", in: nested)

        // Junk that must not be mistaken for a package.
        try "not a dcp".write(to: drive.appendingPathComponent("notes.txt"),
                              atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: drive.appendingPathComponent("empty"), withIntermediateDirectories: true)

        let found = PackageDiscovery.discover(at: drive)
        XCTAssertEqual(found.map(\.name).sorted(), ["FILM_OV", "FILM_VF_FR"])
    }

    func testInventoriesXMLByRootElementNotFilename() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)
        // A CPL named like anything else must still be found as a CPL — real
        // packages name them CPL_<uuid>.xml, <uuid>_cpl.xml, or <uuid>.xml.
        let cpl = try XCTUnwrap(try FileManager.default
            .contentsOfDirectory(atPath: pkg.root.path)
            .first { $0.hasPrefix("CPL_") })
        try FileManager.default.moveItem(
            at: pkg.root.appendingPathComponent(cpl),
            to: pkg.root.appendingPathComponent("something_else.xml"))

        let found = try XCTUnwrap(PackageDiscovery.discover(at: pkg.root).first)
        XCTAssertEqual(found.cplURLs.map { $0.lastPathComponent }, ["something_else.xml"])
        XCTAssertEqual(found.pklURLs.count, 1)
    }

    func testDoesNotDescendIntoAPackage() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(named: "OUTER", in: tmp.url)
        // A stray XML in a subfolder of a package is an asset, not a second DCP.
        let sub = pkg.root.appendingPathComponent("extras", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        _ = try SyntheticPackage.make(named: "INNER", in: sub)

        XCTAssertEqual(PackageDiscovery.discover(at: tmp.url).map(\.name), ["OUTER"])
    }

    func testPointingAtAFileInsideAPackageStillFindsIt() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)
        let assetMap = pkg.root.appendingPathComponent("ASSETMAP.xml")

        XCTAssertEqual(PackageDiscovery.discover(at: assetMap).map(\.rootURL.lastPathComponent),
                       [pkg.root.lastPathComponent])
    }

    func testClassifiesOVAndVFStructurallyNotByName() throws {
        let tmp = TempDir()
        // Named OV, but a track file is missing from the PKL — structurally a
        // VF, and the structure is what a server acts on.
        let liar = try SyntheticPackage.make(named: "MISLEADING_OV", in: tmp.url) {
            $0.omitFromPackage = ["picture"]
        }
        let ctx = PackageContextBuilder.build(
            PackageDiscovery.inventory(root: liar.root,
                                       assetMapURL: liar.root.appendingPathComponent("ASSETMAP.xml")))
        XCTAssertEqual(ctx.package.kind, .vf)

        let honest = try SyntheticPackage.make(named: "REAL_OV", in: tmp.url)
        let ovCtx = PackageContextBuilder.build(
            PackageDiscovery.inventory(root: honest.root,
                                       assetMapURL: honest.root.appendingPathComponent("ASSETMAP.xml")))
        XCTAssertEqual(ovCtx.package.kind, .ov)
    }
}
