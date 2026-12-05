import Foundation

/// What `seiren-probe route` prints after running the engine. Core Audio reads
/// stay in the probe so the report is a pure function with unit tests.
public enum RouteProbeReport {
    /// The engine's state when the probe stops waiting.
    public struct Snapshot: Equatable {
        public var state: MonitorEngine.State
        public var source: MonitorEngine.InputDevice?
        public var hasHeadphoneOutput: Bool
        public var routesThroughFX: Bool
        public var fxAvailable: Bool
        /// `MonitorEngine.fxRouteFailure`: set while direct monitoring runs in
        /// place of a Seiren FX start that failed with this status.
        public var fxRouteFailure: Int32?
        public var diagnostics: MonitorEngine.RouteDiagnostics
        /// The device name the probe looked for, for the no-device message.
        public var deviceMatch: String

        public init(state: MonitorEngine.State, source: MonitorEngine.InputDevice?, hasHeadphoneOutput: Bool,
                    routesThroughFX: Bool, fxAvailable: Bool, fxRouteFailure: Int32?,
                    diagnostics: MonitorEngine.RouteDiagnostics, deviceMatch: String) {
            self.state = state
            self.source = source
            self.hasHeadphoneOutput = hasHeadphoneOutput
            self.routesThroughFX = routesThroughFX
            self.fxAvailable = fxAvailable
            self.fxRouteFailure = fxRouteFailure
            self.diagnostics = diagnostics
            self.deviceMatch = deviceMatch
        }
    }

    public static func lines(_ s: Snapshot) -> [String] {
        let d = s.diagnostics
        let fxLine: String
        if s.routesThroughFX {
            fxLine = "yes"
        } else if s.state == .waiting {
            fxLine = "no (standby)"
        } else if let failure = s.fxRouteFailure {
            fxLine = "no (\(CoreAudioCode.errorDescription(failure)) starting Seiren FX)"
        } else {
            fxLine = s.fxAvailable ? "no (route inactive)" : "no (driver not installed)"
        }
        var lines = [
            "",
            "  state:          \(s.state)",
            "  source:         \(s.source?.name ?? "(none selected)")",
            "  source UID:     \(s.source?.uid ?? "(none)")",
            "  is Seiren:      \(s.source.map { $0.isSeiren ? "yes" : "no" } ?? "n/a")",
            "  headphone out:  \(s.hasHeadphoneOutput ? "yes" : "no - source is not monitored")",
            "  via Seiren FX:  \(fxLine)",
            "  sample rate:    \(Int(d.sampleRate)) Hz",
            "  IOProc cycles:  \(d.callbacks)",
            "  buffers:        \(d.inputBuffers) in / \(d.outputBuffers) out " +
                "(\(d.monitorBuffers) source outputs, \(max(0, d.outputBuffers - d.monitorBuffers)) Seiren FX)",
            "  mic peak:       \(dBFS(d.inputPeak))",
            "",
        ]

        switch s.state {
        case .running where d.callbacks == 0:
            lines.append("PROBLEM: the route started but the IOProc never ran. Paste this output in an issue.")
        case .running:
            if s.routesThroughFX {
                lines.append("OK: the route is live through Seiren FX.")
            } else if let failure = s.fxRouteFailure {
                lines.append("PROBLEM: headphone monitoring is live, but Seiren FX failed to start " +
                             "(\(CoreAudioCode.errorDescription(failure))).")
                lines.append("  Apps recording Seiren FX receive silence until a retry succeeds. " +
                             "Paste this output in an issue.")
            } else {
                lines.append("OK: the route is live through direct headphone monitoring, without Seiren FX.")
            }
            if d.inputPeak == 0 {
                lines.append("  …but the mic delivered pure silence. Muted? " +
                             "(On a V3 Mini the tap-to-mute LED is red when muted.)")
            }
            if !s.hasHeadphoneOutput && !s.routesThroughFX {
                lines.append("  NOTE: input-only mic without Seiren FX - nothing can be heard or recorded.")
            }
        case .needsFX:
            lines.append("This mic has no headphone jack, so it works only through Seiren FX.")
            lines.append("Install the driver (sudo scripts/install-driver.sh, or Voice ▸ Install Seiren FX… " +
                         "in the app) and re-run.")
        case .permissionDenied:
            lines.append("Microphone access denied - grant it to your terminal under System Settings → " +
                         "Privacy & Security → Microphone.")
        case .noDevice:
            lines.append("No input device whose name contains '\(s.deviceMatch)'. Plug the mic in, then re-run.")
        case .failed(let code):
            lines.append("\(CoreAudioCode.errorDescription(code)) starting the route. Paste this output in an issue.")
        case .waiting:
            lines.append("Standby: starts when another app records from Seiren FX.")
        case .stopped:
            lines.append("Unexpected state \(s.state).")
        }
        return lines
    }

    /// A linear peak as dBFS, or `silence (-inf dBFS)` for zero.
    public static func dBFS(_ linear: Float) -> String {
        linear > 0 ? String(format: "%.1f dBFS", 20 * log10(linear)) : "silence (-inf dBFS)"
    }
}
