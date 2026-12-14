import XCTest
import AVFoundation
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubJ2K
import AlphaSubColor
@testable import AlphaDCPKit

/// The picture data rate lives on the project, so a re-export makes the same
/// picture — and a project saved before the setting existed still opens.
final class PictureBitRateTests: XCTestCase {

    func testAProjectWithoutTheSettingOpensAtTheCeiling() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(DCPPackagingOptions())) as! [String: Any]
        json.removeValue(forKey: "pictureBitRateMbps")
        let options = try JSONDecoder().decode(DCPPackagingOptions.self,
                                               from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(options.pictureBitRateMbps)
        XCTAssertEqual(options.pictureBitRate, 250_000_000)
    }

    func testAChosenRateIsHeldInsideDCIsRange() {
        var options = DCPPackagingOptions()
        options.pictureBitRateMbps = 125
        XCTAssertEqual(options.pictureBitRate, 125_000_000)
        options.pictureBitRateMbps = 0
        XCTAssertEqual(options.pictureBitRate, 1_000_000, "no picture is made of nothing")
        options.pictureBitRateMbps = 400
        XCTAssertEqual(options.pictureBitRate, 250_000_000, "DCI's ceiling")
    }

    func testTheRateSurvivesSaving() throws {
        var options = DCPPackagingOptions()
        options.pictureBitRateMbps = 80
        let back = try JSONDecoder().decode(DCPPackagingOptions.self, from: JSONEncoder().encode(options))
        XCTAssertEqual(back.pictureBitRateMbps, 80)
    }
}
