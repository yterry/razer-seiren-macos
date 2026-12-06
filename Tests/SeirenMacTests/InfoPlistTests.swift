import Foundation
import SeirenKit
import XCTest

final class InfoPlistTests: XCTestCase {
    /// A build from source reports the version in the source tree's Info.plist,
    /// since the packaging script stamps a release's version only into its copy.
    /// If that literal were a release version, a source build would run the
    /// update check against it and say an older release is available.
    func testSourceVersionIsNotAReleaseVersion() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/seiren-mac/Info.plist")
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
                                     as? [String: Any])
        let version = try XCTUnwrap(info["CFBundleShortVersionString"] as? String)
        XCTAssertNil(ReleaseVersion(version), "Sources/seiren-mac/Info.plist reports the release version \(version)")
    }
}
