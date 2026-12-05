@testable import SeirenKit
import XCTest

final class RouteProbeReportTests: XCTestCase {
    private let seiren = MonitorEngine.InputDevice(uid: "AppleUSBAudioEngine:Razer:Seiren V3 Pro:1",
                                                   name: "Razer Seiren V3 Pro", isSeiren: true)
    /// kAudioHardwareIllegalOperationError, `'nope'`.
    private let nope: Int32 = 1_852_797_029

    private func snapshot(state: MonitorEngine.State = .running, routesThroughFX: Bool = false,
                          fxAvailable: Bool = true, fxRouteFailure: Int32? = nil,
                          callbacks: Int = 480, monitorBuffers: Int = 1, outputBuffers: Int = 1,
                          inputPeak: Float = 0.25) -> RouteProbeReport.Snapshot {
        RouteProbeReport.Snapshot(
            state: state, source: seiren, hasHeadphoneOutput: true, routesThroughFX: routesThroughFX,
            fxAvailable: fxAvailable, fxRouteFailure: fxRouteFailure,
            diagnostics: .init(callbacks: callbacks, inputBuffers: 1, outputBuffers: outputBuffers,
                               monitorBuffers: monitorBuffers, inputPeak: inputPeak, sampleRate: 48000),
            deviceMatch: "seiren")
    }

    private func fields(fx: String, callbacks: Int = 480,
                        buffers: String = "1 in / 1 out (1 source outputs, 0 Seiren FX)",
                        state: String = "running") -> [String] {
        ["",
         "  state:          \(state)",
         "  source:         Razer Seiren V3 Pro",
         "  source UID:     AppleUSBAudioEngine:Razer:Seiren V3 Pro:1",
         "  is Seiren:      yes",
         "  headphone out:  yes",
         "  via Seiren FX:  \(fx)",
         "  sample rate:    48000 Hz",
         "  IOProc cycles:  \(callbacks)",
         "  buffers:        \(buffers)",
         "  mic peak:       -12.0 dBFS",
         ""]
    }

    func testDirectFallbackAfterFXFailureSaysHeadphonesAreLiveAndFXRecordsSilence() {
        XCTAssertEqual(RouteProbeReport.lines(snapshot(fxRouteFailure: nope)), fields(
            fx: "no (Core Audio error 'nope' (1852797029) starting Seiren FX)") + [
            "PROBLEM: headphone monitoring is live, but Seiren FX failed to start " +
                "(Core Audio error 'nope' (1852797029)).",
            "  Apps recording Seiren FX receive silence until a retry succeeds. Paste this output in an issue.",
        ])
    }

    func testDirectFallbackAfterFXFailureWithNoFourCharacterCodeKeepsTheNumber() {
        let lines = RouteProbeReport.lines(snapshot(fxRouteFailure: -50))
        XCTAssertTrue(lines.contains("  via Seiren FX:  no (Core Audio error -50 starting Seiren FX)"))
        XCTAssertTrue(lines.contains("PROBLEM: headphone monitoring is live, but Seiren FX failed to start " +
                                     "(Core Audio error -50)."))
    }

    func testHealthyFXRouteReportsLiveFXWithoutAWarning() {
        XCTAssertEqual(RouteProbeReport.lines(snapshot(routesThroughFX: true, outputBuffers: 2)), fields(
            fx: "yes", buffers: "1 in / 2 out (1 source outputs, 1 Seiren FX)") + [
            "OK: the route is live through Seiren FX.",
        ])
    }

    func testDirectMonitorWithoutTheDriverSaysSo() {
        XCTAssertEqual(RouteProbeReport.lines(snapshot(fxAvailable: false)), fields(
            fx: "no (driver not installed)") + [
            "OK: the route is live through direct headphone monitoring, without Seiren FX.",
        ])
    }

    func testWaitingRouteReportsStandby() {
        XCTAssertEqual(RouteProbeReport.lines(snapshot(state: .waiting, callbacks: 0, inputPeak: 0.25)), fields(
            fx: "no (standby)", callbacks: 0, state: "waiting") + [
            "Standby: starts when another app records from Seiren FX.",
        ])
    }

    func testRouteWithNoCallbacksReportsTheIOProcNeverRan() {
        for failure in [nil, nope] {
            let lines = RouteProbeReport.lines(snapshot(fxRouteFailure: failure, callbacks: 0))
            XCTAssertEqual(lines.last,
                           "PROBLEM: the route started but the IOProc never ran. Paste this output in an issue.")
            XCTAssertFalse(lines.contains { $0.contains("headphone monitoring is live") || $0.hasPrefix("OK:") })
        }
    }

    func testSilentMicOnALiveRouteIsFlagged() {
        let lines = RouteProbeReport.lines(snapshot(routesThroughFX: true, inputPeak: 0))
        XCTAssertTrue(lines.contains("  mic peak:       silence (-inf dBFS)"))
        XCTAssertEqual(lines.suffix(2), [
            "OK: the route is live through Seiren FX.",
            "  …but the mic delivered pure silence. Muted? (On a V3 Mini the tap-to-mute LED is red when muted.)",
        ])
    }
}
