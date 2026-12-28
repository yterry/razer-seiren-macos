import Foundation
import XCTest
import SeirenKit

@MainActor
final class SettingsTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        // A suite named by an absolute path is stored at <path>.plist, so each test keeps its suite in its own
        // temporary directory. A plain suite name would leave an empty plist in ~/Library/Preferences after
        // removePersistentDomain, written by the preferences daemon after the test finishes.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenKitTests.SettingsTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return defaults
    }

    func testFreshInstallDefaults() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        XCTAssertEqual(settings.mode, .off)
        XCTAssertEqual(settings.inputPreference, .automatic)
        XCTAssertNil(settings.inputSourceName)
        XCTAssertNil(settings.level)
        XCTAssertFalse(settings.eqEnabled)
        XCTAssertEqual(settings.eqPreset, .flat)
        XCTAssertEqual(settings.noiseSuppression, .off)
        XCTAssertFalse(settings.mixerEnabled)
        XCTAssertEqual(settings.mixerChannels, MixerEngine.defaultChannels)
        XCTAssertNil(settings.lightingState)
        XCTAssertTrue(settings.autoStandbyEnabled)
        XCTAssertTrue(settings.updateCheckEnabled)
        XCTAssertNil(settings.crashReportSeenAt)
        XCTAssertEqual(defaults.integer(forKey: "schemaVersion"), Settings.currentSchema)
    }

    func testFreshInstallOwesItsFirstRunUntilItIsRecorded() throws {
        let defaults = try makeDefaults()

        XCTAssertFalse(Settings(defaults).firstRunDone)
        // A launch that ended before the first run was recorded still owes it.
        XCTAssertFalse(Settings(defaults).firstRunDone)

        Settings(defaults).firstRunDone = true

        XCTAssertTrue(Settings(defaults).firstRunDone)
    }

    func testUpgradeFromAnEarlierVersionOwesNoFirstRun() throws {
        let earlierInstalls: [(String, [String: Any])] = [
            ("previous version with a saved mode", ["schemaVersion": 6, "monitorMode": "auto"]),
            ("previous version left in Off", ["schemaVersion": 6]),
            ("oldest schema with a saved mode", ["schemaVersion": 1, "monitorMode": "always"]),
            ("before schemas, mode saved", ["monitorMode": "off"]),
            ("before modes, monitoring on", ["monitoringEnabled": true]),
            ("before modes, monitoring off", ["monitoringEnabled": false]),
        ]
        for (name, stored) in earlierInstalls {
            let defaults = try makeDefaults()
            for (key, value) in stored { defaults.set(value, forKey: key) }

            XCTAssertTrue(Settings(defaults).firstRunDone, name)
        }
    }

    func testVersionZeroMigratesEnabledMonitoringToAlways() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: "monitoringEnabled")

        XCTAssertEqual(Settings(defaults).mode, .always)
        XCTAssertEqual(defaults.string(forKey: "monitorMode"), "always")
        XCTAssertEqual(defaults.integer(forKey: "schemaVersion"), Settings.currentSchema)
    }

    func testVersionZeroPreservesExistingMode() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: "monitoringEnabled")

        for mode in ["off", "auto", "always", "future-mode"] {
            defaults.set(0, forKey: "schemaVersion")
            defaults.set(mode, forKey: "monitorMode")

            _ = Settings(defaults)

            XCTAssertEqual(defaults.string(forKey: "monitorMode"), mode)
            XCTAssertEqual(defaults.integer(forKey: "schemaVersion"), Settings.currentSchema)
        }
    }

    func testVersionFourMigrationReplacesBrandGreenInAnyLetterCase() throws {
        let defaults = try makeDefaults()
        defaults.set(Int(ChromaEffect.static.rawValue), forKey: "lighting.effect")

        for color in ["44D62C", "44d62c", "44D62c", "44d62C"] {
            defaults.set(3, forKey: "schemaVersion")
            defaults.set(color, forKey: "lighting.color")

            let migrated = Settings(defaults).lightingState

            XCTAssertEqual(migrated, LightingState(effect: .static, color: RGB(0, 255, 0)), color)
            XCTAssertEqual(defaults.string(forKey: "lighting.color"), "00FF00", color)
            XCTAssertEqual(defaults.integer(forKey: "schemaVersion"), Settings.currentSchema)
        }
    }

    func testVersionFourMigrationPreservesOtherColors() throws {
        let defaults = try makeDefaults()

        for color in ["00FF00", "aBcDeF", "FF0000"] {
            defaults.set(3, forKey: "schemaVersion")
            defaults.set(color, forKey: "lighting.color")

            _ = Settings(defaults)

            XCTAssertEqual(defaults.string(forKey: "lighting.color"), color)
        }
    }

    func testVersionFourDoesNotRepeatColorMigration() throws {
        let defaults = try makeDefaults()
        defaults.set(4, forKey: "schemaVersion")
        defaults.set("44D62C", forKey: "lighting.color")

        _ = Settings(defaults)

        XCTAssertEqual(defaults.string(forKey: "lighting.color"), "44D62C")
        XCTAssertEqual(defaults.integer(forKey: "schemaVersion"), Settings.currentSchema)
    }

    func testUnknownModeFallsBackToOff() throws {
        let defaults = try makeDefaults()
        defaults.set("unknown-mode", forKey: "monitorMode")

        XCTAssertEqual(Settings(defaults).mode, .off)
    }

    func testUnknownEQPresetFallsBackToFlat() throws {
        let defaults = try makeDefaults()
        defaults.set("unknown-preset", forKey: "voice.eq.preset")

        XCTAssertEqual(Settings(defaults).eqPreset, .flat)
    }

    /// The values earlier versions saved under `voice.eq.preset`, with the preset each one names.
    private let savedEQPresets: [(String, EQPreset)] = [
        ("Flat", .flat), ("Podcast", .podcast), ("Studio", .studio), ("Broadcast", .broadcast),
    ]

    func testEachEQPresetAnEarlierVersionSavedRestoresItsBands() throws {
        for (saved, preset) in savedEQPresets {
            for enabled in [true, false] {
                let defaults = try makeDefaults()
                defaults.set(6, forKey: "schemaVersion")
                defaults.set(enabled, forKey: "voice.eq.enabled")
                defaults.set(saved, forKey: "voice.eq.preset")

                let settings = Settings(defaults)

                XCTAssertEqual(settings.eqPreset, preset, saved)
                XCTAssertEqual(settings.eqPreset.bands, preset.bands, saved)
                XCTAssertEqual(settings.eqEnabled, enabled, saved)
            }
        }
    }

    func testSavingAnEQPresetWritesTheValueEarlierVersionsRead() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        for (saved, preset) in savedEQPresets {
            settings.eqPreset = preset
            XCTAssertEqual(defaults.string(forKey: "voice.eq.preset"), saved)
        }
    }

    func testUndecodableMixerDataFallsBackToDefaultChannels() throws {
        let defaults = try makeDefaults()
        defaults.set(Data("not JSON".utf8), forKey: "mixer.channels")

        XCTAssertEqual(Settings(defaults).mixerChannels, MixerEngine.defaultChannels)
    }

    private static let savedVoice = #"{"source":{"voice":{}},"name":"Voice","level":1,"muted":true}"#
    private static let savedDesktop = #"{"source":{"desktop":{}},"name":"Desktop audio","level":0.4,"muted":true}"#
    private static let savedApp =
        #"{"source":{"app":{"bundleID":"com.example.music"}},"name":"Music","level":0.3,"muted":false}"#
    /// A channel type that only a newer version knows.
    private static let savedUnknown = #"{"source":{"browserTab":{"id":7}},"name":"Tab","level":0.9,"muted":false}"#

    private static let readableChannels: [MixerEngine.Channel] = [
        .init(source: .voice, name: "Voice", level: 1, muted: true),
        .init(source: .desktop, name: "Desktop audio", level: 0.4, muted: true),
        .init(source: .app(bundleID: "com.example.music"), name: "Music", level: 0.3),
    ]

    private static let mixWithAnUnknownChannel = "[\(savedVoice),\(savedUnknown),\(savedDesktop),\(savedApp)]"
    private static let mixesWithAnElementThatIsNotAnObject = ["7", #""voice""#, "null"].map {
        "[\(savedVoice),\($0),\(savedDesktop),\(savedApp)]"
    }
    private static let mixesWithNothingReadable = [
        "not JSON", "", "{}", savedVoice, "null", "[]", "[\(savedUnknown)]", #"[7,"voice",null,{}]"#,
    ]

    func testOneUnreadableMixerChannelKeepsTheOthers() throws {
        let defaults = try makeDefaults()
        defaults.set(Data(Self.mixWithAnUnknownChannel.utf8), forKey: "mixer.channels")

        XCTAssertEqual(Settings(defaults).mixerChannels, Self.readableChannels)
    }

    func testMixerElementThatIsNotAnObjectKeepsTheOthers() throws {
        let defaults = try makeDefaults()

        for saved in Self.mixesWithAnElementThatIsNotAnObject {
            defaults.set(Data(saved.utf8), forKey: "mixer.channels")
            XCTAssertEqual(Settings(defaults).mixerChannels, Self.readableChannels, saved)
        }
    }

    func testMixerWithNothingReadableFallsBackToDefaultChannels() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(Settings(defaults).mixerChannels, MixerEngine.defaultChannels)

        for saved in Self.mixesWithNothingReadable {
            defaults.set(Data(saved.utf8), forKey: "mixer.channels")
            XCTAssertEqual(Settings(defaults).mixerChannels, MixerEngine.defaultChannels, saved)
        }
    }

    func testReadingMixerChannelsLeavesTheStoredBytesUnchanged() throws {
        let defaults = try makeDefaults()
        _ = Settings(defaults).mixerChannels
        XCTAssertNil(defaults.object(forKey: "mixer.channels"))

        let mixes = [Self.mixWithAnUnknownChannel] + Self.mixesWithAnElementThatIsNotAnObject
            + Self.mixesWithNothingReadable
        for saved in mixes {
            defaults.set(Data(saved.utf8), forKey: "mixer.channels")
            _ = Settings(defaults).mixerChannels
            XCTAssertEqual(defaults.data(forKey: "mixer.channels"), Data(saved.utf8), saved)
        }
    }

    func testMixerChannelsInTheReleasedFormatAreRestoredAndSavedBack() throws {
        let defaults = try makeDefaults()
        let released = #"[{"source":{"voice":{}},"name":"Voice","level":1,"muted":true},"#
            + #"{"source":{"desktop":{}},"name":"Desktop audio","level":0.4,"muted":false},"#
            + #"{"source":{"app":{"bundleID":"com.example.music"}},"name":"Music","level":0.3,"muted":false}]"#
        let channels: [MixerEngine.Channel] = [
            .init(source: .voice, name: "Voice", level: 1, muted: true),
            .init(source: .desktop, name: "Desktop audio", level: 0.4),
            .init(source: .app(bundleID: "com.example.music"), name: "Music", level: 0.3),
        ]
        defaults.set(Data(released.utf8), forKey: "mixer.channels")
        XCTAssertEqual(Settings(defaults).mixerChannels, channels)

        defaults.removeObject(forKey: "mixer.channels")
        Settings(defaults).mixerChannels = channels

        let saved = try XCTUnwrap(defaults.data(forKey: "mixer.channels"))
        XCTAssertEqual(try JSONDecoder().decode([MixerEngine.Channel].self, from: saved), channels)
        // The same fields and values as the released format, so an earlier version can read it too.
        XCTAssertEqual(try JSONSerialization.jsonObject(with: saved) as? NSArray,
                       try JSONSerialization.jsonObject(with: Data(released.utf8)) as? NSArray)
    }

    func testAutoStandbyReadsStoredValue() throws {
        let defaults = try makeDefaults()

        // What `defaults write ... auto.standbyEnabled -bool <value>` stores.
        for enabled in [false, true] {
            defaults.set(enabled, forKey: "auto.standbyEnabled")
            XCTAssertEqual(Settings(defaults).autoStandbyEnabled, enabled)
        }

        defaults.removeObject(forKey: "auto.standbyEnabled")
        XCTAssertTrue(Settings(defaults).autoStandbyEnabled)
    }

    func testUpdateCheckReadsStoredValue() throws {
        let defaults = try makeDefaults()

        // What `defaults write ... updates.checkEnabled -bool <value>` stores.
        for enabled in [false, true] {
            defaults.set(enabled, forKey: "updates.checkEnabled")
            XCTAssertEqual(Settings(defaults).updateCheckEnabled, enabled)
        }

        defaults.removeObject(forKey: "updates.checkEnabled")
        XCTAssertTrue(Settings(defaults).updateCheckEnabled)
    }

    func testUpdateCheckRoundTrips() throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: "updates.checkEnabled")
        let settings = Settings(defaults)
        XCTAssertFalse(settings.updateCheckEnabled)

        for enabled in [true, false] {
            settings.updateCheckEnabled = enabled
            XCTAssertEqual(defaults.object(forKey: "updates.checkEnabled") as? Bool, enabled)
            XCTAssertEqual(Settings(defaults).updateCheckEnabled, enabled)
        }
    }

    func testCrashReportSeenAtRoundTrips() throws {
        let defaults = try makeDefaults()
        let seen = Date(timeIntervalSince1970: 1_800_000_000)

        Settings(defaults).crashReportSeenAt = seen
        XCTAssertEqual(Settings(defaults).crashReportSeenAt, seen)
    }

    func testModeRoundTrips() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        for mode: MonitorEngine.Mode in [.always, .auto, .off] {
            settings.mode = mode
            XCTAssertEqual(Settings(defaults).mode, mode)
        }
    }

    func testInputPreferenceAndNameRoundTrip() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)
        settings.inputPreference = .device(uid: "test-microphone-uid")
        settings.inputSourceName = "Test microphone"

        let reloaded = Settings(defaults)
        XCTAssertEqual(reloaded.inputPreference, .device(uid: "test-microphone-uid"))
        XCTAssertEqual(reloaded.inputSourceName, "Test microphone")

        settings.inputPreference = .automatic
        settings.inputSourceName = nil
        XCTAssertEqual(Settings(defaults).inputPreference, .automatic)
        XCTAssertNil(Settings(defaults).inputSourceName)
    }

    func testPlayThroughToRestoreRoundTrips() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(Settings(defaults).playThroughToRestore, [])

        Settings(defaults).playThroughToRestore = ["first-uid", "second-uid"]
        XCTAssertEqual(Settings(defaults).playThroughToRestore, ["first-uid", "second-uid"])

        Settings(defaults).playThroughToRestore = []
        XCTAssertEqual(Settings(defaults).playThroughToRestore, [])
    }

    func testLevelRoundTrips() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        for level: Float in [0, 0.375, 1] {
            settings.level = level
            XCTAssertEqual(Settings(defaults).level, level)
        }

        // Assigning nil leaves an existing level unchanged.
        settings.level = nil
        XCTAssertEqual(Settings(defaults).level, 1)
    }

    func testDamagedLevelReadsAsUnsetAndOutOfRangeLevelIsClamped() throws {
        let defaults = try makeDefaults()

        defaults.set(Double.nan, forKey: "monitorLevel")
        XCTAssertNil(Settings(defaults).level)
        defaults.set(Double.infinity, forKey: "monitorLevel")
        XCTAssertNil(Settings(defaults).level)
        defaults.set(7.0, forKey: "monitorLevel")
        XCTAssertEqual(Settings(defaults).level, 1)
        defaults.set(-3.0, forKey: "monitorLevel")
        XCTAssertEqual(Settings(defaults).level, 0)
    }

    func testStoredLevelThatIsNotANumberReadsAsUnset() throws {
        let defaults = try makeDefaults()

        let notNumbers: [Any] = ["loud", "", "nan", Data([1, 2]), true, false]
        for value in notNumbers {
            defaults.set(value, forKey: "monitorLevel")
            XCTAssertNil(Settings(defaults).level, String(describing: value))
        }

        // What `defaults write ... monitorLevel 0.5` stores.
        defaults.set("0.5", forKey: "monitorLevel")
        XCTAssertEqual(Settings(defaults).level, 0.5)
    }

    func testEQRoundTrips() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        for enabled in [true, false] {
            settings.eqEnabled = enabled
            XCTAssertEqual(Settings(defaults).eqEnabled, enabled)
        }
        for preset in EQPreset.builtIns {
            settings.eqPreset = preset
            XCTAssertEqual(Settings(defaults).eqPreset, preset)
        }
    }

    func testNoiseSuppressionRoundTrips() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        for mode: MonitorEngine.NoiseSuppression in [.gate, .studio, .off] {
            settings.noiseSuppression = mode
            XCTAssertEqual(Settings(defaults).noiseSuppression, mode)
        }
    }

    func testGateThresholdRoundTrips() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)

        for threshold: Float in [-60, -40, -50] {
            settings.gateThreshold = threshold
            XCTAssertEqual(Settings(defaults).gateThreshold, threshold)
            XCTAssertEqual(defaults.object(forKey: "voice.ns.gateThreshold") as? Double, Double(threshold))
        }
    }

    func testStoredGateThresholdThatIsNotARoomChoiceReadsAsTheDefault() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(Settings(defaults).gateThreshold, -50)

        // A suite written before the key existed.
        defaults.set(Settings.currentSchema, forKey: "schemaVersion")
        defaults.set("gate", forKey: "voice.ns.mode")
        XCTAssertEqual(Settings(defaults).gateThreshold, -50)

        let invalid: [Any] = [-55, 0, "-60", true]
        for value in invalid {
            defaults.set(value, forKey: "voice.ns.gateThreshold")
            XCTAssertEqual(Settings(defaults).gateThreshold, -50, String(describing: value))
        }
    }

    func testMixerRoundTrips() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)
        let channels: [MixerEngine.Channel] = [
            .init(source: .voice, name: "Voice", level: 0.5, muted: true),
            .init(source: .desktop, name: "Desktop audio", level: 0.25),
            .init(source: .app(bundleID: "com.example.audio"), name: "Audio app", level: 0.8),
        ]
        settings.mixerChannels = channels

        XCTAssertEqual(Settings(defaults).mixerChannels, channels)
        for enabled in [true, false] {
            settings.mixerEnabled = enabled
            XCTAssertEqual(Settings(defaults).mixerEnabled, enabled)
        }
    }

    func testOnlyStoredIntegerEffectsRestoreLighting() throws {
        let defaults = try makeDefaults()
        defaults.set(Settings.currentSchema, forKey: "schemaVersion")
        defaults.set("AABBCC", forKey: "lighting.color")

        let invalidEffects: [Any?] = [nil, -1, 255, 256, "invalid", "0", false, 1.0, 1.5]
        for value in invalidEffects {
            defaults.set(value, forKey: "lighting.effect")
            XCTAssertNil(Settings(defaults).lightingState, String(describing: value))
        }

        defaults.set(0, forKey: "lighting.effect")
        XCTAssertEqual(Settings(defaults).lightingState?.effect, .off)
    }

    func testRecognizedLightingEffectsRoundTrip() throws {
        let defaults = try makeDefaults()
        for effect in ChromaEffect.allCases {
            let state = LightingState(effect: effect, brightnessPercent: 65)
            Settings(defaults).lightingState = state
            XCTAssertEqual(Settings(defaults).lightingState, state)
        }
    }

    func testColorlessLightingReplacesSavedColorAndKeepsZeroBrightness() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)
        settings.lightingState = LightingState(effect: .static, color: RGB(12, 34, 56))

        let state = LightingState(effect: .spectrum, brightnessPercent: 0)
        settings.lightingState = state

        XCTAssertEqual(Settings(defaults).lightingState, state)
        XCTAssertNil(defaults.object(forKey: "lighting.color"))
    }

    func testLightingBrightnessIsClampedWhenRestoringAndSaving() throws {
        let defaults = try makeDefaults()
        defaults.set(Int(ChromaEffect.spectrum.rawValue), forKey: "lighting.effect")
        for (level, expected) in [(-1, 0), (101, 100)] {
            defaults.set(level, forKey: "lighting.brightness")
            XCTAssertEqual(Settings(defaults).lightingState?.brightnessPercent, expected)

            Settings(defaults).lightingState = LightingState(effect: .spectrum, brightnessPercent: level)
            XCTAssertEqual(defaults.object(forKey: "lighting.brightness") as? Int, expected)
        }
    }

    func testStoredBrightnessThatIsNotANumberReadsAsFull() throws {
        let defaults = try makeDefaults()
        defaults.set(Int(ChromaEffect.spectrum.rawValue), forKey: "lighting.effect")

        let stored: [(Any, Int)] = [
            ("bright", 100), ("", 100), ("nan", 100), (Data([1, 2]), 100), (true, 100), (false, 100),
            ("40", 40), (40, 40), (250, 100), (-5, 0), // "40" is what `defaults write ... 40` stores.
        ]
        for (value, expected) in stored {
            defaults.set(value, forKey: "lighting.brightness")
            XCTAssertEqual(Settings(defaults).lightingState?.brightnessPercent, expected, String(describing: value))
        }
    }

    func testLightingWithColorRoundTripsAndCanBeCleared() throws {
        let defaults = try makeDefaults()
        let settings = Settings(defaults)
        let state = LightingState(effect: .static, color: RGB(12, 34, 56), brightnessPercent: 40)
        settings.lightingState = state

        XCTAssertEqual(Settings(defaults).lightingState, state)

        settings.lightingState = nil
        XCTAssertNil(Settings(defaults).lightingState)
        XCTAssertNil(defaults.object(forKey: "lighting.effect"))
        XCTAssertNil(defaults.object(forKey: "lighting.color"))
        XCTAssertNil(defaults.object(forKey: "lighting.brightness"))
    }

    func testFutureSchemaLeavesStoredValuesUntouched() throws {
        let defaults = try makeDefaults()
        let stored: [String: Any] = [
            "schemaVersion": Settings.currentSchema + 1,
            "monitoringEnabled": true,
            "input.source": "future-device",
            "input.sourceName": "Future microphone",
            "monitorLevel": 0.625,
            "voice.eq.enabled": true,
            "voice.eq.preset": "Future preset",
            "voice.ns.mode": "future-mode",
            "mixer.enabled": true,
            "mixer.channels": Data("future format".utf8),
            "lighting.effect": 255,
            "lighting.color": "44D62C",
            "lighting.brightness": 73,
            "future.setting": "preserved",
        ]
        for (key, value) in stored { defaults.set(value, forKey: key) }

        for mode in [nil, "future-mode"] as [String?] {
            defaults.set(mode, forKey: "monitorMode")
            let before = defaults.dictionaryRepresentation() as NSDictionary

            _ = Settings(defaults)

            XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, before)
            XCTAssertEqual(Settings(defaults).eqPreset, .flat)
            XCTAssertEqual(defaults.string(forKey: "voice.eq.preset"), "Future preset")
            XCTAssertEqual(defaults.string(forKey: "monitorMode"), mode)
            XCTAssertEqual(defaults.integer(forKey: "schemaVersion"), Settings.currentSchema + 1)
        }
    }
}
