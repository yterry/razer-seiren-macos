import XCTest
@testable import SeirenKit

final class SeirenKitTests: XCTestCase {
    func testV3ProRegistered() {
        let model = DeviceRegistry.builtins.first { $0.pid == 0x058E }
        XCTAssertNotNil(model)
        XCTAssertEqual(model?.name, "Razer Seiren V3 Pro")
        XCTAssertEqual(model?.hidUsagePage, 0xFF53)   // Razer audio vendor page
    }

    func testV3ProMonitorNotYetCaptured() {
        // Honest pre-capture state: the transport is known, the bytes are not.
        let model = DeviceRegistry.builtins.first { $0.pid == 0x058E }
        XCTAssertEqual(model?.monitorSupported, false)
    }

    func testV3ProHasChromaLighting() {
        let model = DeviceRegistry.builtins.first { $0.pid == 0x058E }
        XCTAssertEqual(model?.chromaLighting, true)
    }

    func testV3ChromaRegisteredWithSoundReactiveWave() {
        // The V3 Chroma takes the V3 Pro's lighting commands, but its effect 4
        // reacts to sound. The V3 Pro's does not.
        let model = DeviceRegistry.builtins.first { $0.pid == 0x056F }
        XCTAssertNotNil(model)
        XCTAssertEqual(model?.name, "Razer Seiren V3 Chroma")
        XCTAssertEqual(model?.hidUsagePage, 0xFF53)
        XCTAssertEqual(model?.chromaLighting, true)
        XCTAssertEqual(model?.waveReactsToSound, true)
        XCTAssertEqual(model?.monitorSupported, false)
        XCTAssertEqual(DeviceRegistry.builtins.first { $0.pid == 0x058E }?.waveReactsToSound, false)
    }

    func testV3MiniRegisteredWithoutChromaLighting() {
        // The V3 Mini: input-only audio, a red/green mute LED, and a Razer
        // control report on a different vendor page (0xFF07) that nothing in
        // the app may write to.
        let model = DeviceRegistry.builtins.first { $0.pid == 0x056A }
        XCTAssertNotNil(model)
        XCTAssertEqual(model?.name, "Razer Seiren V3 Mini")
        XCTAssertEqual(model?.hidUsagePage, 0xFF07)
        XCTAssertEqual(model?.chromaLighting, false)
        XCTAssertEqual(model?.monitorSupported, false)
    }

    func testV2XRegisteredWithoutChromaLighting() {
        // The V2 X: its only HID interface is Consumer Control (the volume
        // keys), which nothing in the app may write to.
        let model = DeviceRegistry.builtins.first { $0.pid == 0x0543 }
        XCTAssertNotNil(model)
        XCTAssertEqual(model?.name, "Razer Seiren V2 X")
        XCTAssertEqual(model?.hidUsagePage, 0x000C)
        XCTAssertEqual(model?.chromaLighting, false)
        XCTAssertEqual(model?.monitorSupported, false)
    }

    func testChromaLightingDefaultsToFalseWhenAbsentFromJSON() throws {
        // A contributed devices/*.json that predates the capability flag must
        // not silently opt its model into the lighting send path.
        let legacy = """
        {"name": "Razer Seiren Something", "pid": 1234, "hidUsagePage": 65363,
         "commands": {"monitorOn": null, "monitorOff": null, "handshake": null}}
        """
        let model = try JSONDecoder().decode(DeviceModel.self, from: Data(legacy.utf8))
        XCTAssertFalse(model.chromaLighting)
        XCTAssertFalse(model.waveReactsToSound)
        XCTAssertEqual(model.commands, CommandTable())

        let explicit = """
        {"name": "X", "pid": 1, "hidUsagePage": 2, "chromaLighting": true}
        """
        XCTAssertTrue(try JSONDecoder().decode(DeviceModel.self, from: Data(explicit.utf8)).chromaLighting)
    }

    func testChromaLightingRoundTripsThroughJSON() throws {
        for pid: UInt16 in [0x056A, 0x056F] {
            let original = try XCTUnwrap(DeviceRegistry.builtins.first { $0.pid == pid })
            let data = try JSONEncoder().encode(original)
            XCTAssertEqual(try JSONDecoder().decode(DeviceModel.self, from: data), original)
        }
    }

    func testBuiltinsAreTheRepoDeviceFiles() throws {
        // devices/*.json is the one source of the built-in models; the Swift
        // list is generated from it by scripts/generate-device-registry.sh.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("devices")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty)
        let regenerate = "run: bash scripts/generate-device-registry.sh"
        XCTAssertEqual(DeviceRegistry.builtinFiles.map(\.name), files.map(\.lastPathComponent), regenerate)
        var models: [DeviceModel] = []
        for file in files {
            do {
                models.append(try DeviceRegistry.decodeModel(from: Data(contentsOf: file)))
            } catch {
                XCTFail("devices/\(file.lastPathComponent) does not decode: \(error)")
            }
        }
        var generated: [DeviceModel] = []
        for (name, text) in DeviceRegistry.builtinFiles {
            do {
                generated.append(try DeviceRegistry.decodeModel(from: Data(text.utf8)))
            } catch {
                XCTFail("the generated text of devices/\(name) does not decode: \(error)")
            }
        }
        XCTAssertEqual(DeviceRegistry.builtins, generated)
        XCTAssertEqual(generated, models, regenerate)
        XCTAssertEqual(Set(models.map(\.pid)).count, models.count, "two devices/*.json files share a pid")
        XCTAssertEqual(Set(models.map(\.name)).count, models.count, "two devices/*.json files share a name")
    }

    func testHexParseSpaced() {
        XCTAssertEqual(Hex.parse("02 80 07 00 00 50 41"),
                       [0x02, 0x80, 0x07, 0x00, 0x00, 0x50, 0x41])
    }

    func testHexParsePrefixedAndCommas() {
        XCTAssertEqual(Hex.parse("0x02, 0x80, 0xE1"), [0x02, 0x80, 0xE1])
    }

    func testHexParseRunTogether() {
        XCTAssertEqual(Hex.parse("028007"), [0x02, 0x80, 0x07])
    }

    func testCommandFrameBytesExcludeReportID() {
        let f = CommandFrame(reportID: 0x07, type: .feature, hex: "50 41 0E")
        XCTAssertEqual(f.bytes, [0x50, 0x41, 0x0E])
    }
}
