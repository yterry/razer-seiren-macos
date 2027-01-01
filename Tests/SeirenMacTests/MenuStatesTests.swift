import AppKit
import CoreAudio
import SeirenKit
import XCTest
@testable import seiren_mac

/// Submenus that show an empty or error state instead of their usual items.
@MainActor
final class MenuStatesTests: XCTestCase {
    private struct App: MixerAppCandidate {
        var bundleIdentifier: String?
        var localizedName: String?
        var activationPolicy: NSApplication.ActivationPolicy = .regular
        var processIdentifier: pid_t = -1
        var icon: NSImage? { nil }
    }

    private func assertOnlyExplanation(_ menu: NSMenu, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(menu.items.map(\.title), [title], file: file, line: line)
        XCTAssertEqual(menu.items.map(\.isEnabled), [false], file: file, line: line)
        XCTAssertNil(menu.items.first?.action, file: file, line: line)
    }

    func testAddAppWithNoRunningAppsShowsNoOtherApps() {
        let menu = AppDelegate.addAppMenu(appChannels: [.init(source: .app(bundleID: "closed"), name: "Closed")],
                                          runningApps: [], target: nil)
        assertOnlyExplanation(menu, "No other apps are open")
    }

    func testAddAppWithOnlyIneligibleProcessesShowsNoOtherApps() {
        let processes = [
            App(bundleIdentifier: "helper", activationPolicy: .accessory),
            App(bundleIdentifier: "background", activationPolicy: .prohibited),
            App(bundleIdentifier: nil),
            App(bundleIdentifier: "self"),
            App(bundleIdentifier: "other", processIdentifier: ProcessInfo.processInfo.processIdentifier),
            App(bundleIdentifier: "com.google.Chrome.app.example"),
        ]
        let menu = AppDelegate.addAppMenu(appChannels: [], runningApps: processes, ownBundleID: "self", target: nil)
        assertOnlyExplanation(menu, "No other apps are open")
    }

    func testAddAppWhenEveryEligibleAppHasAChannelExplainsWhyNoneCanBeAdded() {
        let channels = ["music", "chat"].map { MixerEngine.Channel(source: .app(bundleID: $0), name: $0) }
        let menu = AppDelegate.addAppMenu(appChannels: channels, runningApps: [
            App(bundleIdentifier: "music"), App(bundleIdentifier: "chat"),
            App(bundleIdentifier: "helper", activationPolicy: .accessory),
        ], target: nil)
        assertOnlyExplanation(menu, "All open apps already have a channel.")
    }

    func testAddAppListsOnlyUnassignedAppsOnceByNameWithTheirBundleIDs() {
        let target = NSObject()
        let menu = AppDelegate.addAppMenu(appChannels: [.init(source: .app(bundleID: "assigned"), name: "Assigned")],
                                          runningApps: [
            App(bundleIdentifier: "com.example.music", localizedName: "Music"),
            App(bundleIdentifier: "assigned"),
            App(bundleIdentifier: "com.example.chat", localizedName: "Chat"),
            App(bundleIdentifier: "com.example.music", localizedName: "Music"),
            App(bundleIdentifier: "helper", activationPolicy: .accessory),
        ], target: target)
        XCTAssertEqual(menu.items.map(\.title), ["Chat", "Music"])
        XCTAssertEqual(menu.items.map { $0.representedObject as? String }, ["com.example.chat", "com.example.music"])
        for item in menu.items {
            XCTAssertTrue(item.isEnabled)
            XCTAssertEqual(item.action, NSSelectorFromString("addMixerApp:"))
            XCTAssertTrue(item.target === target)
        }
    }

    func testAddAppAtSixChannelsAlwaysShowsTheLimit() {
        let channels = (1...6).map { MixerEngine.Channel(source: .app(bundleID: "app\($0)"), name: "App \($0)") }
        for processes in [[], [App(bundleIdentifier: "app1")], [App(bundleIdentifier: "new")]] {
            let menu = AppDelegate.addAppMenu(appChannels: channels, runningApps: processes, target: nil)
            assertOnlyExplanation(menu, "Up to 6 apps")
        }
    }

    func testStudioAtAnUnsupportedRateShowsTheGateOnlyOnAnActiveFXRoute() {
        let choices = ["Off", "Reduce noise (gate)", "Studio Denoise (RNNoise)"]
        let fallback = "Using the noise gate because Studio Denoise requires 48 or 96 kHz."
        for active in [false, true] {
            let items = AppDelegate.noiseSuppressionItems(selected: .studio, studioAvailable: false,
                                                          isRoutingThroughFX: active, hasHeadphones: true, target: nil)
            XCTAssertEqual(items.map(\.title), active ? choices + [fallback] : choices)
            XCTAssertEqual(items.map(\.isEnabled), active ? [true, true, false, false] : [true, true, false])
            XCTAssertEqual(items.filter { $0.state == .on }.map(\.title), ["Studio Denoise (RNNoise)"])
        }
    }

    func testAvailableStudioExplainsLatencyWithAndWithoutHeadphones() {
        for hasHeadphones in [false, true] {
            let items = AppDelegate.noiseSuppressionItems(selected: .studio, studioAvailable: true,
                                                          isRoutingThroughFX: true, hasHeadphones: hasHeadphones,
                                                          target: nil)
            let caption = hasHeadphones
                ? "Studio: removes steady noise · your monitor stays low-latency"
                : "Studio: removes steady noise · adds ~30 ms to Seiren FX"
            XCTAssertEqual(items.map(\.title), ["Off", "Reduce noise (gate)", "Studio Denoise (RNNoise)", caption])
            XCTAssertEqual(items.map(\.isEnabled), [true, true, true, false])
            XCTAssertEqual(items.filter { $0.state == .on }.map(\.title), ["Studio Denoise (RNNoise)"])
        }
    }

    func testOtherSuppressionChoicesHaveNoStudioCaptionAtAnUnsupportedRate() {
        for (mode, title) in [(MonitorEngine.NoiseSuppression.off, "Off"), (.gate, "Reduce noise (gate)")] {
            let items = AppDelegate.noiseSuppressionItems(selected: mode, studioAvailable: false,
                                                          isRoutingThroughFX: true, hasHeadphones: false, target: nil)
            XCTAssertEqual(items.map(\.title), ["Off", "Reduce noise (gate)", "Studio Denoise (RNNoise)"])
            XCTAssertEqual(items.filter { $0.state == .on }.map(\.title), [title])
        }
    }

    func testGateThresholdItemsListTheThreeRoomsAndCheckTheSelectedOne() {
        let titles = ["Gate for a quiet room", "Gate for a normal room", "Gate for a noisy room"]
        let thresholds: [Float] = [-60, -50, -40]
        let target = NSObject()
        for (threshold, title) in zip(thresholds, titles) {
            let items = AppDelegate.gateThresholdItems(selected: threshold, target: target)
            XCTAssertEqual(items.map(\.title), titles)
            XCTAssertEqual(items.map(\.indentationLevel), [1, 1, 1])
            XCTAssertEqual(items.map { $0.representedObject as? Float }, thresholds)
            XCTAssertEqual(items.filter { $0.state == .on }.map(\.title), [title])
            XCTAssertTrue(items.allSatisfy { $0.isEnabled && $0.target === target })
        }
    }

    func testALightingErrorOffersTryAgainUnderTheErrorLine() throws {
        let target = NSObject()
        let menu = AppDelegate.lightingMenu(lastError: .noReply, deviceConnected: true, current: nil, target: target)
        let titles = menu.items.map(\.title)
        let error = try XCTUnwrap(titles.firstIndex(of: "Couldn't reach the mic's lighting"))
        XCTAssertFalse(menu.items[error].isEnabled)
        XCTAssertEqual(titles.count, error + 2)
        let retry = menu.items[error + 1]
        XCTAssertEqual(retry.title, "Try Again")
        XCTAssertTrue(retry.isEnabled)
        XCTAssertEqual(retry.action, NSSelectorFromString("retryLighting"))
        XCTAssertTrue(retry.target === target)
        XCTAssertTrue(AppDelegate.instancesRespond(to: NSSelectorFromString("retryLighting")))
    }

    func testLightingWithoutAnErrorOrWithADeniedPermissionOffersNoTryAgain() {
        for error in [nil, LightingError.permissionDenied] {
            let menu = AppDelegate.lightingMenu(lastError: error, deviceConnected: true, current: nil, target: nil)
            XCTAssertFalse(menu.items.contains { $0.title == "Try Again" }, "\(String(describing: error))")
            XCTAssertFalse(menu.items.contains { $0.title.hasPrefix("Couldn't reach") }, "\(String(describing: error))")
        }
    }

    func testTheWaveItemIsNamedForWhatItDoesOnTheAttachedMic() throws {
        for (reacts, title, other) in [(false, "Wave", "Sound Reactive"), (true, "Sound Reactive", "Wave")] {
            let menu = AppDelegate.lightingMenu(lastError: nil, deviceConnected: true,
                                                current: LightingState(effect: .wave),
                                                waveReactsToSound: reacts, target: nil)
            let item = try XCTUnwrap(menu.items.first { $0.title == title }, title)
            XCTAssertEqual(item.representedObject as? Int, Int(ChromaEffect.wave.rawValue), title)
            XCTAssertEqual(item.state, .on, title)
            XCTAssertFalse(menu.items.contains { $0.title == other }, title)
        }
    }

    func testUnpluggedLightingWithAStaleTransientErrorShowsOnlyTheConnectLine() {
        assertUnpluggedLightingShowsOnlyTheConnectLine(lastError: .noReply)
    }

    func testUnpluggedLightingWithNoDeviceErrorShowsOnlyTheConnectLine() {
        assertUnpluggedLightingShowsOnlyTheConnectLine(lastError: .noDevice)
    }

    func testAFailedMixerWithVoiceOffSeparatesTheErrorBlockFromTheVoiceLine() throws {
        let target = NSObject()
        let items = AppDelegate.mixerStateItems(state: .failed(kAudioHardwareIllegalOperationError), voiceOff: true,
                                                target: target)
        XCTAssertEqual(items.map(\.title), ["Couldn't start the Stream Mixer",
                                            "Core Audio error 'nope' (1852797029)",
                                            "Try Again", "",
                                            "Voice is silent while monitoring is Off"])
        XCTAssertEqual(items.map(\.isSeparatorItem), [false, false, false, true, false])
        XCTAssertFalse(items[0].isEnabled)
        XCTAssertFalse(items[1].isEnabled)
        let retry = items[2]
        XCTAssertTrue(retry.isEnabled)
        XCTAssertEqual(retry.action, NSSelectorFromString("retryMixer"))
        XCTAssertTrue(retry.target === target)
        XCTAssertTrue(AppDelegate.instancesRespond(to: NSSelectorFromString("retryMixer")))
        XCTAssertFalse(items[4].isEnabled)
    }

    func testAFailedMixerWithVoiceOnHasNoSeparatorOrVoiceLine() {
        let items = AppDelegate.mixerStateItems(state: .failed(kAudioHardwareIllegalOperationError), voiceOff: false,
                                                target: nil)
        XCTAssertEqual(items.map(\.title), ["Couldn't start the Stream Mixer",
                                            "Core Audio error 'nope' (1852797029)", "Try Again"])
        XCTAssertFalse(items.contains(where: \.isSeparatorItem))
    }

    func testARunningMixerWithVoiceOffPutsTheVoiceLineDirectlyUnderTheLiveLine() {
        let items = AppDelegate.mixerStateItems(state: .running, voiceOff: true, target: nil)
        XCTAssertEqual(items.map(\.title), ["Live · mixing into Seiren Stream Mix",
                                            "Voice is silent while monitoring is Off"])
        XCTAssertFalse(items.contains(where: \.isSeparatorItem))
        XCTAssertFalse(items.contains(where: \.isEnabled))
    }

    private func assertUnpluggedLightingShowsOnlyTheConnectLine(lastError: LightingError,
                                                                file: StaticString = #filePath,
                                                                line: UInt = #line) {
        let menu = AppDelegate.lightingMenu(lastError: lastError, deviceConnected: false, current: nil,
                                            target: NSObject())
        let titles = menu.items.map(\.title)
        XCTAssertEqual(titles.first, "Applies when the Seiren is connected", file: file, line: line)
        XCTAssertFalse(titles.contains { $0.hasPrefix("Couldn't reach") }, file: file, line: line)
        XCTAssertFalse(titles.contains("Try Again"), file: file, line: line)
    }
}
