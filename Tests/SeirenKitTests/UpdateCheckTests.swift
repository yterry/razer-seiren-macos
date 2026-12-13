import Foundation
import XCTest
import SeirenKit

@MainActor
final class UpdateCheckTests: XCTestCase {
    /// Records each request and answers with a canned response, so no test touches the network.
    private final class FakeGitHub: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [URLRequest] = []
        private var answer: @Sendable (URLRequest) throws -> (Data, URLResponse)

        init(answer: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
            self.answer = answer
        }

        convenience init(status: Int = 200, body: String) {
            self.init { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), response)
            }
        }

        convenience init(latestTag tag: String) {
            self.init(body: #"{"tag_name": "\#(tag)", "html_url": "https://example.com/elsewhere", "name": "Seiren \#(tag)"}"#)
        }

        var requests: [URLRequest] { lock.withLock { recorded } }

        /// Answers every later request the way `other` would.
        func answerFromNowOn(like other: FakeGitHub) {
            let next = other.lock.withLock { other.answer }
            lock.withLock { answer = next }
        }

        var fetch: UpdateChecker.Fetch {
            { request in
                try self.lock.withLock {
                    self.recorded.append(request)
                    return try self.answer(request)
                }
            }
        }
    }

    private struct Offline: Error {}

    /// A throwaway suite stored in its own temporary directory, never the standard domain.
    private func makeDefaults() throws -> UserDefaults {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenKitTests.UpdateCheckTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return defaults
    }

    func testVersionComparison() throws {
        let v1_10 = try XCTUnwrap(ReleaseVersion("1.10.0"))
        let v1_9 = try XCTUnwrap(ReleaseVersion("1.9.0"))
        XCTAssertGreaterThan(v1_10, v1_9)
        XCTAssertLessThan(v1_9, v1_10)
        XCTAssertGreaterThan(try XCTUnwrap(ReleaseVersion("2.0.0")), v1_10)
        XCTAssertGreaterThan(try XCTUnwrap(ReleaseVersion("1.9.1")), v1_9)
        XCTAssertEqual(ReleaseVersion("v1.10.0"), v1_10)
        XCTAssertEqual(v1_10.description, "1.10.0")

        // Development builds and anything that is not a release tag have no version to compare.
        for notARelease in ["0.0.0-dev", "1.6.0-beta.1", "unknown", "", "1.10", "1.10.0.1", "v", "1..0", "1.x.0"] {
            XCTAssertNil(ReleaseVersion(notARelease), notARelease)
        }
    }

    func testNewerReleaseIsAvailableAndLinksToItsReleasePage() async throws {
        let github = FakeGitHub(latestTag: "v1.10.0")
        let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "1.9.0", fetch: github.fetch)
        var changes = 0
        checker.onChange = { changes += 1 }

        await checker.check()

        let release = try XCTUnwrap(checker.available)
        XCTAssertEqual(release.version.description, "1.10.0")
        XCTAssertEqual(release.url.absoluteString, "https://github.com/yterry/razer-seiren-macos/releases/tag/v1.10.0")
        XCTAssertEqual(changes, 1)

        // A later check that finds the same release changes nothing.
        await checker.check()
        XCTAssertEqual(changes, 1)
    }

    func testRequestIsAPlainGETForTheLatestRelease() async throws {
        let github = FakeGitHub(latestTag: "v1.5.0")
        let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "1.5.0", fetch: github.fetch)

        await checker.check()

        let request = try XCTUnwrap(github.requests.first)
        XCTAssertEqual(github.requests.count, 1)
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/yterry/razer-seiren-macos/releases/latest")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.allHTTPHeaderFields ?? [:], [:])
        XCTAssertNil(request.httpBody)
    }

    func testSameOrOlderReleaseShowsNothing() async throws {
        for running in ["1.10.0", "1.11.0", "2.0.0"] {
            let github = FakeGitHub(latestTag: "v1.10.0")
            let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: running, fetch: github.fetch)
            await checker.check()
            XCTAssertEqual(github.requests.count, 1, running)
            XCTAssertNil(checker.available, running)
        }
    }

    func testTimerTickChecksAgainOnly24HoursOfClockTimeAfterTheLastCheck() async throws {
        let github = FakeGitHub(latestTag: "v1.5.0")
        let launch = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var clock = launch
        let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "1.5.0",
                                    fetch: github.fetch, now: { clock })

        await checker.check()
        XCTAssertEqual(github.requests.count, 1)

        clock = launch.addingTimeInterval(23 * 60 * 60)
        await checker.checkIfDue()
        XCTAssertEqual(github.requests.count, 1)

        clock = launch.addingTimeInterval(24 * 60 * 60)
        await checker.checkIfDue()
        XCTAssertEqual(github.requests.count, 2)

        clock = launch.addingTimeInterval(47 * 60 * 60)
        await checker.checkIfDue()
        XCTAssertEqual(github.requests.count, 2)
    }

    func testTimerTickRetriesAFailedCheckWithinTheHour() async throws {
        let failures = [
            FakeGitHub { _ in throw Offline() },
            FakeGitHub(status: 403, body: #"{"message": "API rate limit exceeded"}"#),
            FakeGitHub(status: 500, body: #"{"tag_name": "v1.10.0"}"#),
            FakeGitHub(body: "<html>not json</html>"),
        ]
        for failure in failures {
            let github = FakeGitHub(latestTag: "v1.10.0")
            github.answerFromNowOn(like: failure)
            let launch = Date(timeIntervalSinceReferenceDate: 800_000_000)
            var clock = launch
            let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "1.9.0",
                                        fetch: github.fetch, now: { clock })

            await checker.check()
            XCTAssertEqual(github.requests.count, 1)
            XCTAssertNil(checker.available)

            // The next hourly tick tries again, and fails again.
            clock = launch.addingTimeInterval(60 * 60)
            await checker.checkIfDue()
            XCTAssertEqual(github.requests.count, 2)
            XCTAssertNil(checker.available)

            // GitHub answers on the tick after that.
            github.answerFromNowOn(like: FakeGitHub(latestTag: "v1.10.0"))
            let answered = launch.addingTimeInterval(2 * 60 * 60)
            clock = answered
            await checker.checkIfDue()
            XCTAssertEqual(github.requests.count, 3)
            XCTAssertEqual(checker.available?.version.description, "1.10.0")

            // From the check that worked, the next request waits 24 hours.
            clock = answered.addingTimeInterval(23 * 60 * 60)
            await checker.checkIfDue()
            XCTAssertEqual(github.requests.count, 3)

            clock = answered.addingTimeInterval(24 * 60 * 60)
            await checker.checkIfDue()
            XCTAssertEqual(github.requests.count, 4)
        }
    }

    func testFoundReleaseStaysWhileLaterChecksFail() async throws {
        let github = FakeGitHub(latestTag: "v1.10.0")
        let launch = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var clock = launch
        let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "1.9.0",
                                    fetch: github.fetch, now: { clock })
        var changes = 0
        checker.onChange = { changes += 1 }

        await checker.check()
        XCTAssertEqual(checker.available?.version.description, "1.10.0")
        XCTAssertEqual(changes, 1)

        let failures = [
            FakeGitHub { _ in throw Offline() },
            FakeGitHub(status: 404, body: #"{"message": "Not Found"}"#),
            FakeGitHub(body: "<html>not json</html>"),
        ]
        for (tick, failure) in failures.enumerated() {
            github.answerFromNowOn(like: failure)
            clock = launch.addingTimeInterval(TimeInterval(24 + tick) * 60 * 60)
            await checker.checkIfDue()
            XCTAssertEqual(github.requests.count, 2 + tick)
            XCTAssertEqual(checker.available?.version.description, "1.10.0")
            XCTAssertEqual(checker.available?.url.absoluteString,
                           "https://github.com/yterry/razer-seiren-macos/releases/tag/v1.10.0")
            XCTAssertEqual(changes, 1)
        }
    }

    func testTurnedOffCheckOrDevelopmentBuildMakesNoRequestOnAnyTick() async throws {
        let turnedOff = try makeDefaults()
        turnedOff.set(false, forKey: "updates.checkEnabled")
        let cases = [(Settings(turnedOff), "1.0.0"), (Settings(try makeDefaults()), "0.0.0-dev")]
        for (settings, running) in cases {
            let github = FakeGitHub(latestTag: "v9.0.0")
            let launch = Date(timeIntervalSinceReferenceDate: 800_000_000)
            var clock = launch
            let checker = UpdateChecker(settings: settings, runningVersion: running,
                                        fetch: github.fetch, now: { clock })

            await checker.check()
            for hours in [1, 2, 24, 25, 48] {
                clock = launch.addingTimeInterval(TimeInterval(hours) * 60 * 60)
                await checker.checkIfDue()
            }

            XCTAssertTrue(github.requests.isEmpty, running)
            XCTAssertNil(checker.available, running)
        }
    }

    func testDevelopmentBuildMakesNoRequest() async throws {
        let github = FakeGitHub(latestTag: "v1.10.0")
        let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "0.0.0-dev", fetch: github.fetch)

        await checker.check()

        XCTAssertTrue(github.requests.isEmpty)
        XCTAssertNil(checker.available)
    }

    func testFailedRequestShowsNothing() async throws {
        let failures = [
            FakeGitHub { _ in throw Offline() },
            FakeGitHub(status: 403, body: #"{"message": "API rate limit exceeded"}"#),
            FakeGitHub(status: 404, body: #"{"message": "Not Found"}"#),
            FakeGitHub(body: "<html>not json</html>"),
            FakeGitHub(latestTag: "nightly"),
        ]
        for github in failures {
            let checker = UpdateChecker(settings: Settings(try makeDefaults()), runningVersion: "1.9.0", fetch: github.fetch)
            var changes = 0
            checker.onChange = { changes += 1 }

            await checker.check()

            XCTAssertEqual(github.requests.count, 1)
            XCTAssertNil(checker.available)
            XCTAssertEqual(changes, 0)
        }
    }

    func testTurnedOffCheckMakesNoRequestOnAnyLaunch() async throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: "updates.checkEnabled")

        for _ in 0..<2 {
            let github = FakeGitHub(latestTag: "v9.0.0")
            let checker = UpdateChecker(settings: Settings(defaults), runningVersion: "1.0.0", fetch: github.fetch)
            await checker.check()
            XCTAssertTrue(github.requests.isEmpty)
            XCTAssertNil(checker.available)
        }
    }

    // MARK: Started checks

    private struct Rig {
        let checker: UpdateChecker
        let settings: Settings
        let clock: FakeClock

        /// Moves time forward one hour at a time, waiting for the check each tick starts.
        @MainActor
        func advance(hours: Int) async {
            for _ in 0..<hours {
                clock.advance(by: 60 * 60)
                await checker.lastCheckTask?.value
            }
        }
    }

    /// A checker in version 1.0.0 whose hourly tick and wall clock both follow one fake clock.
    private func makeRig(_ github: FakeGitHub, enabled: Bool = true) throws -> Rig {
        let defaults = try makeDefaults()
        if !enabled { defaults.set(false, forKey: "updates.checkEnabled") }
        let settings = Settings(defaults)
        let clock = FakeClock()
        let checker = UpdateChecker(settings: settings, runningVersion: "1.0.0", fetch: github.fetch,
                                    now: { Date(timeIntervalSinceReferenceDate: 800_000_000 + clock.uptime) },
                                    clock: clock)
        return Rig(checker: checker, settings: settings, clock: clock)
    }

    func testStartMakesOneRequestAtOnce() async throws {
        let github = FakeGitHub(latestTag: "v1.0.0")
        let rig = try makeRig(github)

        rig.checker.start()
        await rig.checker.lastCheckTask?.value

        XCTAssertEqual(github.requests.count, 1)
    }

    func testTickRetriesAnHourAfterAFailedAnswer() async throws {
        let github = FakeGitHub(status: 500, body: "")
        let rig = try makeRig(github)
        rig.checker.start()
        await rig.checker.lastCheckTask?.value
        XCTAssertEqual(github.requests.count, 1)

        await rig.advance(hours: 1)

        XCTAssertEqual(github.requests.count, 2)
    }

    func testTickChecksAgain24HoursAfterAnAnswer() async throws {
        let github = FakeGitHub(latestTag: "v1.0.0")
        let rig = try makeRig(github)
        rig.checker.start()
        await rig.checker.lastCheckTask?.value

        await rig.advance(hours: 23)
        XCTAssertEqual(github.requests.count, 1)

        await rig.advance(hours: 1)
        XCTAssertEqual(github.requests.count, 2)
    }

    func testStartWithTheCheckTurnedOffMakesNoRequestOnAnyTick() async throws {
        let github = FakeGitHub(latestTag: "v9.0.0")
        let rig = try makeRig(github, enabled: false)

        rig.checker.start()
        await rig.checker.lastCheckTask?.value
        await rig.advance(hours: 48)

        XCTAssertEqual(github.requests.count, 0)
    }

    func testTurningTheCheckOffClearsTheFoundRelease() async throws {
        let rig = try makeRig(FakeGitHub(latestTag: "v9.0.0"))
        rig.checker.start()
        await rig.checker.lastCheckTask?.value
        XCTAssertEqual(rig.checker.available?.version.description, "9.0.0")
        var changes = 0
        rig.checker.onChange = { changes += 1 }

        rig.settings.updateCheckEnabled = false
        rig.checker.settingChanged()
        await rig.checker.lastCheckTask?.value

        XCTAssertNil(rig.checker.available)
        XCTAssertEqual(changes, 1)
    }

    func testTurningTheCheckOnMakesARequestOnlyWhenOneIsDue() async throws {
        for (answeredHoursAgo, requests) in [(nil, 1), (23, 0), (24, 1)] as [(Int?, Int)] {
            let github = FakeGitHub(latestTag: "v1.0.0")
            let rig = try makeRig(github)
            if let answeredHoursAgo {
                await rig.checker.check()
                rig.clock.advance(by: TimeInterval(answeredHoursAgo) * 60 * 60)
            }
            let before = github.requests.count
            rig.settings.updateCheckEnabled = false
            rig.checker.settingChanged()

            rig.settings.updateCheckEnabled = true
            rig.checker.settingChanged()
            await rig.checker.lastCheckTask?.value

            XCTAssertEqual(github.requests.count - before, requests, "answered \(String(describing: answeredHoursAgo)) hours ago")
        }
    }

    /// A request can still be waiting for GitHub when the check is turned off.
    func testAnswerThatArrivesAfterTheCheckWasTurnedOffShowsNothing() async throws {
        let github = FakeGitHub(latestTag: "v9.0.0")
        let settings = Settings(try makeDefaults())
        let checker = UpdateChecker(settings: settings, runningVersion: "1.0.0", fetch: { request in
            await MainActor.run { settings.updateCheckEnabled = false }
            return try await github.fetch(request)
        })

        await checker.check()
        XCTAssertEqual(github.requests.count, 1)
        XCTAssertNil(checker.available)

        // The dropped answer is not the day's check, so turning it back on asks again.
        settings.updateCheckEnabled = true
        checker.settingChanged()
        await checker.lastCheckTask?.value
        XCTAssertEqual(github.requests.count, 2)
    }
}
