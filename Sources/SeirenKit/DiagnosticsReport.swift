import CoreAudio
import Foundation

/// Everything "Copy Diagnostics" reports, captured on the main thread so
/// `DiagnosticsReport.render` can be a pure function with unit tests.
public struct DiagnosticsSnapshot {
    public struct Versions {
        public var app: String
        public var macOS: String
        public var architecture: String
        public var installedFX: String?
        public var bundledFX: String?
        public var reinstallOffered: Bool
        public var updateOffered: Bool

        public init(app: String, macOS: String, architecture: String, installedFX: String?,
                    bundledFX: String?, reinstallOffered: Bool, updateOffered: Bool) {
            self.app = app
            self.macOS = macOS
            self.architecture = architecture
            self.installedFX = installedFX
            self.bundledFX = bundledFX
            self.reinstallOffered = reinstallOffered
            self.updateOffered = updateOffered
        }
    }

    /// The user's saved choices, which can differ from what the engine runs:
    /// during a driver change the engine's mode is Off whatever was saved.
    public struct SavedSettings {
        public var mode: MonitorEngine.Mode
        public var eqEnabled: Bool
        public var eqPreset: EQPreset
        public var noiseSuppression: MonitorEngine.NoiseSuppression
        /// In dBFS, one of `MonitorEngine.gateThresholds`.
        public var gateThreshold: Float
        /// The saved lighting choice, or nil when none is saved.
        public var lighting: LightingState?
        /// `MonitorEngine.studioAvailable`: whether the device rate lets Studio Denoise run.
        public var studioAvailable: Bool
        /// Monitor level, 0...1.
        public var monitorLevel: Float
        public var autoStandbyEnabled: Bool
        public var updateCheckEnabled: Bool
        /// Launch at Login as the app reads it, such as "on" or "off".
        public var launchAtLogin: String

        public init(mode: MonitorEngine.Mode, eqEnabled: Bool, eqPreset: EQPreset,
                    noiseSuppression: MonitorEngine.NoiseSuppression, gateThreshold: Float,
                    lighting: LightingState?, studioAvailable: Bool, monitorLevel: Float,
                    autoStandbyEnabled: Bool, updateCheckEnabled: Bool, launchAtLogin: String) {
            self.mode = mode
            self.eqEnabled = eqEnabled
            self.eqPreset = eqPreset
            self.noiseSuppression = noiseSuppression
            self.gateThreshold = gateThreshold
            self.lighting = lighting
            self.studioAvailable = studioAvailable
            self.monitorLevel = monitorLevel
            self.autoStandbyEnabled = autoStandbyEnabled
            self.updateCheckEnabled = updateCheckEnabled
            self.launchAtLogin = launchAtLogin
        }
    }

    public struct Engine {
        public var mode: MonitorEngine.Mode
        public var state: MonitorEngine.State
        public var inputPreference: MonitorEngine.InputPreference
        public var activeSource: MonitorEngine.InputDevice?
        public var routesThroughFX: Bool
        /// `MonitorEngine.fxRouteFailure` at the time of the snapshot.
        public var fxRouteFailure: Int32?
        public var standbyRunning: Bool
        public var route: MonitorEngine.RouteDiagnostics
        /// `MonitorEngine.routeStalls` at the time of the snapshot.
        public var stalls: Int
        /// `MonitorEngine.recordingBundleIDs`: nil when the engine did not check.
        public var recordingBundleIDs: [String]?

        public init(mode: MonitorEngine.Mode, state: MonitorEngine.State,
                    inputPreference: MonitorEngine.InputPreference, activeSource: MonitorEngine.InputDevice?,
                    routesThroughFX: Bool, fxRouteFailure: Int32?, standbyRunning: Bool,
                    route: MonitorEngine.RouteDiagnostics, stalls: Int,
                    recordingBundleIDs: [String]?) {
            self.mode = mode
            self.state = state
            self.inputPreference = inputPreference
            self.activeSource = activeSource
            self.routesThroughFX = routesThroughFX
            self.fxRouteFailure = fxRouteFailure
            self.standbyRunning = standbyRunning
            self.route = route
            self.stalls = stalls
            self.recordingBundleIDs = recordingBundleIDs
        }
    }

    public struct Device {
        public var uid: String
        public var name: String
        public var transport: UInt32?
        public var inputStreams: Int
        public var outputStreams: Int
        public var sampleRate: Double

        public init(uid: String, name: String, transport: UInt32?, inputStreams: Int,
                    outputStreams: Int, sampleRate: Double) {
            self.uid = uid
            self.name = name
            self.transport = transport
            self.inputStreams = inputStreams
            self.outputStreams = outputStreams
            self.sampleRate = sampleRate
        }
    }

    public struct Mixer {
        public var enabled: Bool
        public var availability: MixerEngine.State
        public var state: MixerEngine.State
        public var channelCount: Int
        /// `MixerEngine.routeStalls` at the time of the snapshot.
        public var stalls: Int
        public var diagnostics: MixerEngine.Diagnostics

        public init(enabled: Bool, availability: MixerEngine.State, state: MixerEngine.State,
                    channelCount: Int, stalls: Int, diagnostics: MixerEngine.Diagnostics) {
            self.enabled = enabled
            self.availability = availability
            self.state = state
            self.channelCount = channelCount
            self.stalls = stalls
            self.diagnostics = diagnostics
        }
    }

    public struct Lighting {
        public var attachedModel: String?
        public var deviceConnected: Bool
        public var lastError: LightingError?

        public init(attachedModel: String?, deviceConnected: Bool, lastError: LightingError?) {
            self.attachedModel = attachedModel
            self.deviceConnected = deviceConnected
            self.lastError = lastError
        }
    }

    /// When the report was made, shown in `timeZone`.
    public var date: Date
    public var timeZone: TimeZone
    public var versions: Versions
    public var settings: SavedSettings
    public var engine: Engine
    public var devices: [Device]
    public var mixer: Mixer
    public var lighting: Lighting
    public var microphoneAccess: String
    public var inputMonitoringAccess: String
    /// Recent event log entries, oldest first.
    public var history: [String]

    public init(date: Date, timeZone: TimeZone, versions: Versions, settings: SavedSettings, engine: Engine,
                devices: [Device], mixer: Mixer, lighting: Lighting,
                microphoneAccess: String, inputMonitoringAccess: String, history: [String]) {
        self.date = date
        self.timeZone = timeZone
        self.versions = versions
        self.settings = settings
        self.engine = engine
        self.devices = devices
        self.mixer = mixer
        self.lighting = lighting
        self.microphoneAccess = microphoneAccess
        self.inputMonitoringAccess = inputMonitoringAccess
        self.history = history
    }
}

/// The plain-text report behind the menu's "Copy Diagnostics". Devices other
/// than Seirens and the app's own are listed by transport, never by name, and
/// no device UID is printed, so the text carries no person's name or serial.
public enum DiagnosticsReport {
    public static let historyLimit = 100

    public static func render(_ snapshot: DiagnosticsSnapshot) -> String {
        let labels = deviceLabels(snapshot.devices)
        func label(uid: String) -> String? {
            snapshot.devices.firstIndex { $0.uid == uid }.map { labels[$0] }
        }
        var lines = ["Seiren diagnostics - review before posting",
                     "Made: \(timestamp(snapshot.date, in: snapshot.timeZone))",
                     ""]

        let v = snapshot.versions
        lines += ["Versions",
                  "  App: \(v.app)",
                  "  macOS: \(v.macOS)",
                  "  CPU: \(v.architecture)",
                  "  Seiren FX installed: \(v.installedFX ?? "no")",
                  "  Seiren FX bundled: \(v.bundledFX ?? "no")",
                  "  Reinstall offered: \(yesNo(v.reinstallOffered))",
                  "  Update offered: \(yesNo(v.updateOffered))",
                  ""]

        let s = snapshot.settings
        lines += ["Settings",
                  "  Saved mode: \(s.mode.rawValue)",
                  "  Equalizer: \(onOff(s.eqEnabled))",
                  "  Equalizer preset: \(s.eqPreset.builtIn?.rawValue ?? s.eqPreset.name)",
                  "  Noise suppression: \(s.noiseSuppression.rawValue)",
                  "  Noise gate room: \(describeRoom(gateThreshold: s.gateThreshold))",
                  "  Saved lighting: \(s.lighting.map(describe) ?? "not set")",
                  "  Studio Denoise available at current rate: \(yesNo(s.studioAvailable))",
                  "  Monitor level: \(Int((s.monitorLevel * 100).rounded()))%",
                  "  Auto standby allowed: \(yesNo(s.autoStandbyEnabled))",
                  "  Update check: \(onOff(s.updateCheckEnabled))",
                  "  Launch at Login: \(s.launchAtLogin)",
                  ""]

        let e = snapshot.engine
        let preference: String
        switch e.inputPreference {
        case .automatic: preference = "Automatic"
        case .device(let uid): preference = "Pinned: \(label(uid: uid) ?? "a device that is not connected")"
        }
        let source = e.activeSource.map { label(uid: $0.uid) ?? "an unlisted input" }
        let r = e.route
        lines += ["Engine",
                  "  Mode: \(e.mode.rawValue)",
                  "  State: \(describe(e.state))",
                  "  Input preference: \(preference)",
                  "  Active source: \(source ?? "none")",
                  "  Through Seiren FX: \(yesNo(e.routesThroughFX))",
                  "  Seiren FX route failure: \(e.fxRouteFailure.map(CoreAudioCode.errorDescription) ?? "none")",
                  "  Standby running: \(yesNo(e.standbyRunning))",
                  "  Recording apps: \(describe(recordingBundleIDs: e.recordingBundleIDs))",
                  "  Route: \(r.callbacks) callbacks, \(r.inputBuffers) in / \(r.outputBuffers) out buffers, " +
                      "\(r.monitorBuffers) source outputs, \(Int(r.sampleRate)) Hz, mic peak \(dBFS(r.inputPeak))",
                  "  Stalls: \(e.stalls)",
                  ""]

        lines.append("Devices")
        if snapshot.devices.isEmpty { lines.append("  none") }
        for (device, name) in zip(snapshot.devices, labels) {
            var row = "  \(name): \(transportName(device.transport)), \(device.inputStreams) in / " +
                "\(device.outputStreams) out streams, \(Int(device.sampleRate)) Hz"
            if let role = role(of: device) { row += ", \(role)" }
            lines.append(row)
        }
        lines.append("")

        let m = snapshot.mixer
        lines += ["Mixer",
                  "  Enabled: \(yesNo(m.enabled))",
                  "  Availability: \(m.availability)",
                  "  State: \(describe(m.state))",
                  "  Channels: \(m.channelCount)",
                  "  Stalls: \(m.stalls)"]
        if m.state == .running {
            let d = m.diagnostics
            let map = d.indexMap
            lines += ["  Callbacks: \(d.callbacks), \(d.inputBuffers) in / \(d.outputBuffers) out buffers, " +
                          "\(Int(d.sampleRate)) Hz",
                      "  Index map: inputs \(map.inputChannels.sorted { $0.key < $1.key }.map { "\($0.key)->\($0.value)" }), " +
                          "ignored \(map.ignoredInputs), mix output \(map.mixOutput), silenced \(map.silencedOutputs)",
                      "  Input peaks: \(d.inputPeaks.map(dBFS).joined(separator: ", "))",
                      "  Channel peaks: \(d.channelPeaks.map(dBFS).joined(separator: ", "))",
                      "  Mix output peak: \(dBFS(d.mixOutputPeak))",
                      "  Taps: \(d.taps.map(describe).joined(separator: ", "))"]
        }
        lines.append("")

        let l = snapshot.lighting
        lines += ["Lighting",
                  "  Attached model: \(l.attachedModel ?? "none")",
                  "  Chroma device connected: \(yesNo(l.deviceConnected))",
                  "  Last error: \(l.lastError.map { "\($0)" } ?? "none")",
                  "",
                  "Permissions",
                  "  Microphone: \(snapshot.microphoneAccess)",
                  "  Input Monitoring: \(snapshot.inputMonitoringAccess)",
                  "",
                  snapshot.history.count > historyLimit
                      ? "History (last \(historyLimit) of \(snapshot.history.count) events)" : "History"]
        if snapshot.history.isEmpty {
            lines.append("  No event history recorded.")
        } else {
            lines += snapshot.history.suffix(historyLimit).map { "  \($0)" }
        }

        return scrubHomePaths(lines.joined(separator: "\n") + "\n")
    }

    // MARK: - Privacy

    private static let ownDeviceRoles: [String: String] = [
        MonitorEngine.fxDeviceUID: "Seiren FX",
        MonitorEngine.streamMixDeviceUID: "Seiren Stream Mix",
        MonitorEngine.fxFeederUID: "Seiren FX feeder",
        MonitorEngine.streamMixFeederUID: "Seiren Stream Mix feeder",
        MonitorEngine.aggregateUID: "Seiren route aggregate",
        MixerEngine.aggregateUID: "Seiren mixer aggregate",
    ]

    private static func role(of device: DiagnosticsSnapshot.Device) -> String? {
        ownDeviceRoles[device.uid] ?? (isSeiren(device) ? "Seiren" : nil)
    }

    private static func isSeiren(_ device: DiagnosticsSnapshot.Device) -> Bool {
        ownDeviceRoles[device.uid] == nil
            && device.transport != kAudioDeviceTransportTypeAggregate
            && device.transport != kAudioDeviceTransportTypeVirtual
            && device.name.localizedCaseInsensitiveContains("seiren")
    }

    /// Only Seirens and the app's own devices are named, here and in the event
    /// log; any other name can contain a person's name.
    package static func showsName(of device: DiagnosticsSnapshot.Device) -> Bool {
        ownDeviceRoles[device.uid] != nil || isSeiren(device)
    }

    /// Seirens and the app's own devices keep their names; every other device
    /// becomes a transport label such as "Built-in input" or "USB input 1".
    private static func deviceLabels(_ devices: [DiagnosticsSnapshot.Device]) -> [String] {
        var counts: [String: Int] = [:]
        return devices.map { device in
            if showsName(of: device) { return device.name }
            let direction = device.inputStreams > 0
                ? (device.outputStreams > 0 ? "input and output" : "input") : "output"
            let base = "\(transportName(device.transport)) \(direction)"
            let n = counts[base, default: 0] + 1
            counts[base] = n
            return device.transport == kAudioDeviceTransportTypeBuiltIn && n == 1 ? base : "\(base) \(n)"
        }
    }

    package static func transportName(_ transport: UInt32?) -> String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        case kAudioDeviceTransportTypeAVB: return "AVB"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "Continuity"
        default: return "Other"
        }
    }

    /// Any `/Users/<name>` prefix becomes `~`, so no home-directory path or
    /// account name leaks through free text such as history entries.
    private static func scrubHomePaths(_ text: String) -> String {
        text.replacingOccurrences(of: #"/Users/[^/\s]+"#, with: "~", options: .regularExpression)
    }

    // MARK: - Formatting

    private static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }

    private static func onOff(_ value: Bool) -> String { value ? "on" : "off" }

    /// Such as "2026-12-06 14:03:22 +08:00".
    private static func timestamp(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"
        return formatter.string(from: date)
    }

    private static func describe(_ state: MonitorEngine.State) -> String {
        if case .failed(let code) = state { return "failed, \(CoreAudioCode.errorDescription(code))" }
        return "\(state)"
    }

    private static func describe(_ state: MixerEngine.State) -> String {
        if case .failed(let code) = state { return "failed, \(CoreAudioCode.errorDescription(code))" }
        return "\(state)"
    }

    /// The room the Voice menu names for the threshold, such as "noisy (-40 dBFS)".
    private static func describeRoom(gateThreshold: Float) -> String {
        let normal = MonitorEngine.defaultGateThreshold
        let room = gateThreshold < normal ? "quiet" : gateThreshold > normal ? "noisy" : "normal"
        return "\(room) (\(Int(gateThreshold)) dBFS)"
    }

    /// Such as "static 00FF00, 80%", or "spectrum, 100%" with no saved color.
    private static func describe(_ lighting: LightingState) -> String {
        let color = lighting.color.map { " \($0.hex)" } ?? ""
        return "\(lighting.effect)\(color), \(lighting.brightnessPercent)%"
    }

    private static func describe(recordingBundleIDs: [String]?) -> String {
        guard let recordingBundleIDs else { return "not checked" }
        return recordingBundleIDs.isEmpty ? "none" : recordingBundleIDs.joined(separator: ", ")
    }

    private static func describe(_ tap: MixerEngine.Tap) -> String {
        let processes = "\(tap.processCount) \(tap.processCount == 1 ? "process" : "processes")"
        return "\(tap.channelName) (\(tap.countsExcludedProcesses ? "all except " : "")\(processes))"
    }

    private static func dBFS(_ linear: Float) -> String {
        linear > 0 ? String(format: "%.1f dBFS", 20 * log10(linear)) : "silent"
    }
}
