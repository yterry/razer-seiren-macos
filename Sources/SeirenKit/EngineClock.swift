import Foundation

/// A timer scheduled on an `EngineClock`. Cancelling stops the timer from
/// firing again, but an action already queued on the main actor can still run.
@MainActor
package protocol EngineTimer: AnyObject {
    func cancel()
}

/// The time `MonitorEngine` and `MixerEngine` read and the timers they,
/// `UpdateChecker` and `LightingController` wait on, so tests can move time
/// forward without sleeping.
/// `SystemClock` is the real implementation.
@MainActor
package protocol EngineClock: AnyObject {
    /// Seconds since boot.
    var uptime: TimeInterval { get }
    /// Runs `action` on the main actor after `interval` seconds, and again
    /// every `interval` seconds when `repeats` is true.
    func schedule(after interval: TimeInterval, repeats: Bool,
                  _ action: @escaping @MainActor @Sendable () -> Void) -> any EngineTimer
}

@MainActor
package final class SystemClock: EngineClock {
    private final class SystemTimer: EngineTimer {
        private let timer: Timer

        init(_ timer: Timer) { self.timer = timer }

        func cancel() { timer.invalidate() }
    }

    package init() {}

    package var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    package func schedule(after interval: TimeInterval, repeats: Bool,
                          _ action: @escaping @MainActor @Sendable () -> Void) -> any EngineTimer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            Task { @MainActor in action() }
        }
        // Common modes: a default-mode timer stops while the menu is open, so
        // a call that ended during that time would keep the mic open until
        // the menu closed.
        RunLoop.main.add(timer, forMode: .common)
        return SystemTimer(timer)
    }
}

/// How long `MonitorEngine` and `MixerEngine` wait before starting again with
/// the same inputs after consecutive failed starts: 5, 10, 20, then 60 s.
package enum StartRetryBackoff {
    package static func delay(consecutiveFailures: Int) -> TimeInterval {
        switch consecutiveFailures {
        case ...1: return 5
        case 2: return 10
        case 3: return 20
        default: return 60
        }
    }
}
