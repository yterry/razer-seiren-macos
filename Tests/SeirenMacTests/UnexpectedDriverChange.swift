import AppKit
import XCTest
@testable import seiren_mac

// For apps whose test changes no driver: each of these fails the test when it
// is called, and none of them asks for a password, shows a dialog or waits.

extension DriverInstaller.Actions {
    @MainActor static let unexpected = Self(install: {
        XCTFail("the driver installer ran")
        return .cancelled
    }, uninstall: {
        XCTFail("the driver uninstaller ran")
        return .cancelled
    })
}

@MainActor
func unexpectedAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
    XCTFail("a dialog was shown: \(alert.messageText)")
    return .abort
}

@MainActor
func unexpectedSleep(_ duration: Duration) async {
    XCTFail("the app waited \(duration)")
}
