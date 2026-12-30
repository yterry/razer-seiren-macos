import Foundation
import SeirenKit

/// The menu lines that say when another app records the wrong microphone.
extension AppDelegate {
    struct RecordingApp: Equatable {
        /// The app's path, or its process when it is not known which app it is.
        var id: String
        var name: String?
        var recordsSeiren: Bool
        var recordsFX: Bool
    }

    /// The lines that are true now: the Seiren recorded past the voice
    /// settings while Seiren FX would carry them, and Seiren FX recorded while
    /// nothing is sent to it.
    func wrongMicrophoneLines() -> [String] {
        let apps = Self.recordingApps(engine.recorders)
        // The engine is also held off during a driver change, so ask for the user's choice.
        // In Auto, an app that moves to Seiren FX starts it.
        // A failed start or denied microphone access leaves Seiren FX silent.
        let startBlocked: Bool
        switch engine.state {
        case .permissionDenied, .failed: startBlocked = true
        default: startBlocked = engine.fxRouteFailure != nil
        }
        let fxCarriesSound = settings.mode != .off && engine.fxAvailable && !startBlocked
        let hasVoiceSettings = engine.eqEnabled || engine.noiseSuppression != .off
        let direct = hasVoiceSettings && fxCarriesSound ? apps.filter { $0.recordsSeiren && !$0.recordsFX } : []
        let silent = settings.mode == .off ? apps.filter(\.recordsFX) : []
        return [(direct, Strings.recordsSeirenDirectly), (silent, Strings.recordsFXWhileOff)].compactMap { apps, line in
            apps.first.map { line($0.name ?? Strings.unnamedApp, apps.count - 1) }
        }
    }

    /// One entry per app, however many of its processes record, by name and
    /// with unnamed apps last. Other system processes that are not apps are left out.
    static func recordingApps(_ recorders: [MonitorEngine.Recorder]) -> [RecordingApp] {
        var apps: [String: RecordingApp] = [:]
        for recorder in recorders {
            let bundlePath = recorder.executablePath.flatMap(outermostApp)
            // WebKit records for Safari and other apps, and does not say for which.
            let isWebKit = recorder.bundleID == "com.apple.WebKit.GPU"
            // FaceTime is thought to record its calls in avconferenced; not yet confirmed with a real call.
            let isCallDaemon = recorder.executablePath == "/usr/libexec/avconferenced"
            if bundlePath == nil, !isWebKit, !isCallDaemon, let path = recorder.executablePath, isSystemPath(path) {
                continue
            }
            let id = bundlePath ?? "pid \(recorder.pid)"
            var app = apps[id] ?? RecordingApp(id: id, name: bundlePath.map(finderName),
                                               recordsSeiren: false, recordsFX: false)
            app.recordsSeiren = app.recordsSeiren || recorder.recordsSeiren
            app.recordsFX = app.recordsFX || recorder.recordsFX
            apps[id] = app
        }
        return apps.values.sorted { first, second in
            switch (first.name, second.name) {
            case (_?, nil): return true
            case (nil, _?): return false
            case (let a, let b):
                let order = (a ?? "").localizedStandardCompare(b ?? "")
                return order == .orderedSame ? first.id < second.id : order == .orderedAscending
            }
        }
    }

    /// A browser or calling app often records in a helper app inside its own bundle.
    private static func outermostApp(_ executablePath: String) -> String? {
        let components = (executablePath as NSString).pathComponents
        guard let index = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(components[...index]))
    }

    private static func isSystemPath(_ path: String) -> Bool {
        path.hasPrefix("/System/") || (path.hasPrefix("/usr/") && !path.hasPrefix("/usr/local/"))
    }

    /// The Finder adds ".app" when it is set to show all filename extensions.
    private static func finderName(_ bundlePath: String) -> String {
        let name = FileManager.default.displayName(atPath: bundlePath)
        return name.lowercased().hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}
