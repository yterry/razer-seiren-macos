import Foundation
import SeirenKit
import XCTest

final class DriverInstallerTests: XCTestCase {
    func testCopiesTheWholeSignedBundleFromAPathWithQuotesSpacesAndBackslashes() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root.appendingPathComponent("Seiren's \"test\" \\ folder"))
        let destination = root.appendingPathComponent("Mac's \"test\" \\ HAL")

        try DriverInstallation.install(source: source, destinationDirectory: destination,
                                       privileged: false, signingIdentity: .adHoc)

        try run("/usr/bin/diff", arguments: ["-r", source.path,
                                              destination.appendingPathComponent(source.lastPathComponent).path])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["SeirenFX.driver"])
    }

    func testRejectsADriverChangedAfterThePreflightCheckAndKeepsThePreviousInstall() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root.appendingPathComponent("App"))
        let destination = root.appendingPathComponent("HAL")
        let previous = destination.appendingPathComponent("SeirenFX.driver/previous.txt")
        try FileManager.default.createDirectory(at: previous.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("previous driver".utf8).write(to: previous)

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: destination, privileged: false,
            signingIdentity: .adHoc, execute: { arguments in
                try Data("swapped after the check".utf8)
                    .write(to: source.appendingPathComponent("Contents/Resources/test.txt"))
                return try DriverInstallation.runAppleScript(arguments)
            }
        )) { error in
            XCTAssertEqual(error as? DriverInstallation.Failure, .invalidDriverSignature)
        }
        XCTAssertEqual(try String(contentsOf: previous, encoding: .utf8), "previous driver")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["SeirenFX.driver"])
    }

    func testReplacesThePreviousDriverAndLeavesNothingElseBehind() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root.appendingPathComponent("App"), resource: "new driver")
        let destination = root.appendingPathComponent("HAL")
        let installed = try makeSignedDriver(in: destination, resource: "previous driver")

        try DriverInstallation.install(source: source, destinationDirectory: destination,
                                       privileged: false, signingIdentity: .adHoc)

        try assertCompleteDriver(at: installed)
        XCTAssertEqual(try resourceText(of: installed), "new driver")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["SeirenFX.driver"])
    }

    func testLeavesACompleteDriverWhenAPreviousFileCannotBeDeleted() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root.appendingPathComponent("App"), resource: "new driver")
        let destination = root.appendingPathComponent("HAL")
        let installed = try makeSignedDriver(in: destination, resource: "previous driver")
        // Unlock the whole directory: the locked file may have moved. Runs before the block that removes it.
        addTeardownBlock {
            try Process.run(URL(fileURLWithPath: "/usr/bin/chflags"),
                            arguments: ["-R", "nouchg", root.path]).waitUntilExit()
        }
        try run("/usr/bin/chflags", arguments: ["uchg", resourceFile(of: installed).path])

        // Either result is fine as long as a complete driver is installed.
        _ = try? DriverInstallation.install(source: source, destinationDirectory: destination,
                                            privileged: false, signingIdentity: .adHoc)

        try assertCompleteDriver(at: installed)
        XCTAssertTrue(["previous driver", "new driver"].contains(try resourceText(of: installed)))
        // A .SeirenFX.* directory may remain here, because the locked file inside it cannot be deleted.
    }

    func testPutsThePreviousDriverBackWhenTheNewOneCannotBeMovedIntoPlace() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root.appendingPathComponent("App"), resource: "new driver")
        let destination = root.appendingPathComponent("HAL")
        let installed = try makeSignedDriver(in: destination, resource: "previous driver")
        let copy = root.appendingPathComponent("copy.driver")
        try FileManager.default.copyItem(at: installed, to: copy)

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: destination, privileged: false,
            signingIdentity: .adHoc, execute: { arguments in
                let parts = arguments[2].components(separatedBy: #"/bin/mv "$staged" "$3""#)
                XCTAssertEqual(parts.count, 2, "Expected one command that moves the new driver into place")
                var failing = arguments
                failing[2] = parts.joined(separator: "/usr/bin/false")
                return try DriverInstallation.runAppleScript(failing)
            }
        )) { error in
            guard case .scriptFailed = error as? DriverInstallation.Failure else {
                return XCTFail("Expected scriptFailed, got \(error)")
            }
        }

        try assertCompleteDriver(at: installed)
        try run("/usr/bin/diff", arguments: ["-r", copy.path, installed.path])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["SeirenFX.driver"])
    }

    func testRejectsAChangedSealedResourceBeforeRunningThePrivilegedCommand() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root)
        try Data("changed after signing".utf8).write(to: source.appendingPathComponent("Contents/Resources/test.txt"))

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: root.appendingPathComponent("HAL"), privileged: true,
            signingIdentity: .adHoc, execute: { _ in
                XCTFail("Signature validation must finish before starting osascript")
                return (0, "")
            }
        )) { error in
            XCTAssertEqual(error as? DriverInstallation.Failure, .invalidDriverSignature)
        }
    }

    func testRefusesASymlinkedDriverBeforeRunningThePrivilegedCommand() throws {
        let root = try makeTemporaryDirectory()
        let target = try makeSignedDriver(in: root.appendingPathComponent("Elsewhere"))
        let source = root.appendingPathComponent("App/SeirenFX.driver")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: root.appendingPathComponent("HAL"), privileged: true,
            signingIdentity: .adHoc, execute: { _ in
                XCTFail("A symlinked driver must not reach osascript")
                return (0, "")
            }
        )) { error in
            XCTAssertEqual(error as? DriverInstallation.Failure, .invalidDriverSignature)
        }
    }

    func testRefusesADriverReplacedByASymlinkAfterThePreflightCheck() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root.appendingPathComponent("App"))
        let target = try makeSignedDriver(in: root.appendingPathComponent("Elsewhere"))
        let destination = root.appendingPathComponent("HAL")

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: destination, privileged: false,
            signingIdentity: .adHoc, execute: { arguments in
                try FileManager.default.removeItem(at: source)
                try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
                return try DriverInstallation.runAppleScript(arguments)
            }
        )) { error in
            XCTAssertEqual(error as? DriverInstallation.Failure, .invalidDriverSignature)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testRequiresATeamSignatureWhenTheAppHasADeveloperTeam() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root)

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: root.appendingPathComponent("HAL"), privileged: true,
            signingIdentity: .developerTeam("ABCDE12345"), execute: { _ in
                XCTFail("An ad-hoc driver must not reach osascript when a team is required")
                return (0, "")
            }
        )) { error in
            XCTAssertEqual(error as? DriverInstallation.Failure, .invalidDriverSignature)
        }
    }

    func testPrivilegedInstallRequestsAuthorizationOnceAndReportsCancellation() throws {
        let root = try makeTemporaryDirectory()
        let source = try makeSignedDriver(in: root)
        let destination = root.appendingPathComponent("HAL")
        var invocations = 0

        XCTAssertThrowsError(try DriverInstallation.install(
            source: source, destinationDirectory: destination, privileged: true,
            signingIdentity: .adHoc, execute: { arguments in
                invocations += 1
                let script = try XCTUnwrap(arguments.dropFirst().first)
                XCTAssertFalse(script.contains(source.path))
                XCTAssertTrue(arguments.contains(source.path))
                let shell = try XCTUnwrap(arguments.dropFirst(2).first)
                try run("/bin/sh", arguments: ["-n", "-c", shell])
                try run("/usr/bin/osacompile", arguments: ["-o", root.appendingPathComponent("install.scpt").path,
                                                            "-e", script])
                return (1, "0:42: execution error: User canceled. (-128)\n")
            }
        )) { error in
            XCTAssertEqual(error as? DriverInstallation.Failure, .cancelled)
        }
        XCTAssertEqual(invocations, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testUninstallRemovesOnlyTheBundleAtTheQuotedPath() throws {
        let root = try makeTemporaryDirectory()
        let installed = root.appendingPathComponent("Mac's \"test\" \\ HAL").appendingPathComponent("SeirenFX.driver")
        let sibling = installed.deletingLastPathComponent().appendingPathComponent("Other.driver")
        for path in [installed, sibling] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }

        try DriverInstallation.uninstall(at: installed, privileged: false)

        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeSignedDriver(in parent: URL, resource: String = "sealed driver resource") throws -> URL {
        let driver = parent.appendingPathComponent("SeirenFX.driver")
        let contents = driver.appendingPathComponent("Contents")
        let macOS = contents.appendingPathComponent("MacOS")
        let resources = contents.appendingPathComponent("Resources")
        for directory in [macOS, resources] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
                                         to: macOS.appendingPathComponent("SeirenFX"))
        let info = [
            "CFBundleExecutable": "SeirenFX",
            "CFBundleIdentifier": "com.yterry.seiren-driver-test",
            "CFBundlePackageType": "BNDL",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data(resource.utf8).write(to: resourceFile(of: driver))
        try run("/usr/bin/codesign", arguments: ["--force", "--sign", "-", driver.path])
        return driver
    }

    private func resourceFile(of driver: URL) -> URL {
        driver.appendingPathComponent("Contents/Resources/test.txt")
    }

    private func resourceText(of driver: URL) throws -> String {
        try String(contentsOf: resourceFile(of: driver), encoding: .utf8)
    }

    private func assertCompleteDriver(at driver: URL) throws {
        let directory = driver.deletingLastPathComponent()
        let files = try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted()
        try run("/usr/bin/codesign", arguments: ["--verify", "--strict", driver.path],
                context: "\(directory.lastPathComponent) holds \(files)")
    }

    private func run(_ executable: String, arguments: [String], context: String = "") throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(executable): \(message)\(context)")
    }
}
