@testable import SeirenKit
import XCTest

final class ProbeArgumentsTests: XCTestCase {
    private func command(_ arguments: String..., file: StaticString = #filePath,
                         line: UInt = #line) -> ProbeCommand? {
        switch ProbeArguments.parse(arguments) {
        case .success(let command): return command
        case .failure(let error):
            XCTFail("\(arguments) failed: \(error.message)", file: file, line: line)
            return nil
        }
    }

    private func error(_ arguments: String..., file: StaticString = #filePath, line: UInt = #line) -> String? {
        switch ProbeArguments.parse(arguments) {
        case .success(let command):
            XCTFail("\(arguments) parsed to \(command)", file: file, line: line)
            return nil
        case .failure(let error): return error.message
        }
    }

    // MARK: - every command

    func testNoArgumentsIsTheDump() {
        XCTAssertEqual(command(), .dump)
    }

    func testMonitorTakesFourSettingsWithAnOptionalLevel() {
        XCTAssertEqual(command("monitor", "on"), .monitor(.on, level: nil))
        XCTAssertEqual(command("monitor", "off"), .monitor(.off, level: nil))
        XCTAssertEqual(command("monitor", "hold"), .monitor(.hold, level: nil))
        XCTAssertEqual(command("monitor", "swmon"), .monitor(.swmon, level: nil))
        XCTAssertEqual(command("monitor", "on", "0.8"), .monitor(.on, level: 0.8))
        XCTAssertEqual(command("monitor", "off", "0"), .monitor(.off, level: 0))
        XCTAssertEqual(command("monitor", "hold", "0.9"), .monitor(.hold, level: 0.9))
        XCTAssertEqual(command("monitor", "swmon", "1"), .monitor(.swmon, level: 1))
        XCTAssertEqual(command("MONITOR", "On"), .monitor(.on, level: nil))
    }

    func testRouteDefaultsToFiveSecondsOnAutomaticInput() {
        XCTAssertEqual(command("route"), .route(seconds: 5, target: .automatic))
        XCTAssertEqual(command("route", "10"), .route(seconds: 10, target: .automatic))
        XCTAssertEqual(command("route", "0.5"), .route(seconds: 0.5, target: .automatic))
    }

    func testRouteTakesADeviceOrAnInput() {
        XCTAssertEqual(command("route", "5", "--device", "usb audio codec"),
                       .route(seconds: 5, target: .device("usb audio codec")))
        XCTAssertEqual(command("route", "--input", "MacBook", "3"),
                       .route(seconds: 3, target: .input("MacBook")))
    }

    func testInputsProcmonAndDriverCheckTakeNoArguments() {
        XCTAssertEqual(command("inputs"), .inputs)
        XCTAssertEqual(command("procmon"), .procmon)
        XCTAssertEqual(command("driver-check"), .driverCheck)
        XCTAssertEqual(error("inputs", "all"), "Unexpected argument 'all' after 'inputs'.")
        XCTAssertEqual(error("driver-check", "--verbose"), "Unexpected argument '--verbose' after 'driver-check'.")
    }

    func testListenTakesANameAndAnOptionalDuration() {
        XCTAssertEqual(command("listen", "Seiren FX"), .listen(match: "Seiren FX", seconds: 5))
        XCTAssertEqual(command("listen", "Seiren FX", "2.5"), .listen(match: "Seiren FX", seconds: 2.5))
        XCTAssertEqual(error("listen"), "listen needs an input name.")
        XCTAssertEqual(error("listen", "Seiren FX", "3", "4"), "Unexpected argument '4' after 'listen Seiren FX 3'.")
    }

    func testStartupDefaultsAndOptions() {
        XCTAssertEqual(command("startup"), .startup(.init()))
        XCTAssertEqual(command("startup", "--device", "V3 Mini", "--trials", "5", "--pause", "0", "--no-fx"),
                       .startup(.init(match: "V3 Mini", trials: 5, pause: 0, noFX: true)))
        XCTAssertEqual(command("startup", "--fx-only", "--pause", "2.5"),
                       .startup(.init(pause: 2.5, fxOnly: true)))
    }

    func testStartupRejectsBadOptions() {
        XCTAssertEqual(error("startup", "--trials", "0"), "--trials needs a whole number above 0, not '0'.")
        XCTAssertEqual(error("startup", "--trials", "two"), "--trials needs a whole number above 0, not 'two'.")
        XCTAssertEqual(error("startup", "--pause", "-1"), "--pause needs a number of seconds, 0 or more, not '-1'.")
        XCTAssertEqual(error("startup", "--pause", "inf"), "--pause needs a number of seconds, 0 or more, not 'inf'.")
        XCTAssertEqual(error("startup", "--device", " "), "--device needs a name.")
        XCTAssertEqual(error("startup", "--device"), "--device needs a value.")
        XCTAssertEqual(error("startup", "--trials", "--no-fx"), "--trials needs a value.")
        XCTAssertEqual(error("startup", "--no-fx", "--fx-only"), "Use either --no-fx or --fx-only.")
        XCTAssertEqual(error("startup", "--quick"), "Unknown startup option '--quick'.")
    }

    func testMixTakesADurationAndApps() {
        XCTAssertEqual(command("mix"), .mix(seconds: 5, apps: []))
        XCTAssertEqual(command("mix", "5", "--app", "com.spotify.client"),
                       .mix(seconds: 5, apps: ["com.spotify.client"]))
        XCTAssertEqual(command("mix", "--app", "a.b", "--app", "c.d", "2"), .mix(seconds: 2, apps: ["a.b", "c.d"]))
        XCTAssertEqual(error("mix", "--app"), "--app needs a value.")
        XCTAssertEqual(error("mix", "--app", "--app", "a.b"), "--app needs a value.")
        XCTAssertEqual(error("mix", "5", "6"), "Unexpected argument '6' after 'mix'.")
    }

    func testLightingSubcommands() {
        let green = RGB(0x00, 0xFF, 0x00)
        XCTAssertEqual(command("lighting"), .lighting(.info))
        XCTAssertEqual(command("lighting", "info"), .lighting(.info))
        XCTAssertEqual(command("lighting", "scan"), .lighting(.scan))
        XCTAssertEqual(command("lighting", "static", "00FF00"), .lighting(.static(green)))
        XCTAssertEqual(command("lighting", "static", "#00ff00"), .lighting(.static(green)))
        XCTAssertEqual(command("lighting", "off"), .lighting(.effect(.off)))
        XCTAssertEqual(command("lighting", "spectrum"), .lighting(.effect(.spectrum)))
        XCTAssertEqual(command("lighting", "breathing"), .lighting(.effect(.breathing)))
        XCTAssertEqual(command("lighting", "wave"), .lighting(.effect(.wave)))
        XCTAssertEqual(command("lighting", "fire"), .lighting(.effect(.fire)))
        XCTAssertEqual(command("lighting", "wheel"), .lighting(.effect(.wheel)))
        XCTAssertEqual(command("lighting", "brightness", "80"), .lighting(.brightness(80)))
        XCTAssertEqual(command("lighting", "mode", "0"), .lighting(.mode(0)))
        XCTAssertEqual(command("lighting", "mode", "3"), .lighting(.mode(3)))
        XCTAssertEqual(command("LIGHTING", "Spectrum"), .lighting(.effect(.spectrum)))
    }

    func testLightingFrameTakesOneColorForEveryLEDOrOnePerLED() {
        let red = RGB(0xFF, 0, 0), blue = RGB(0, 0, 0xFF)
        XCTAssertEqual(command("lighting", "frame", "FF0000"), .lighting(.frame(Array(repeating: red, count: 12))))
        let twelve = (0..<12).map { $0.isMultiple(of: 2) ? red : blue }
        let text = twelve.map(\.hex).joined(separator: ",")
        XCTAssertEqual(command("lighting", "frame", text), .lighting(.frame(twelve)))
        XCTAssertEqual(error("lighting", "frame", "FF0000,0000FF"), "Need 1 or 12 colors.")
        XCTAssertEqual(error("lighting", "frame"), "lighting frame needs 1 or 12 colors as RRGGBB,RRGGBB,...")
    }

    func testLightingRejectsBadValues() {
        XCTAssertEqual(error("lighting", "static"), "lighting static needs one color as RRGGBB.")
        XCTAssertEqual(error("lighting", "static", "green"), "lighting static needs one color as RRGGBB.")
        XCTAssertEqual(error("lighting", "brightness", "full"), "lighting brightness needs a percentage from 0 to 100.")
        XCTAssertEqual(error("lighting", "mode", "2"), "lighting mode needs 0 or 3.")
        XCTAssertEqual(error("lighting", "rainbow"), "Unknown lighting command 'rainbow'.")
        XCTAssertEqual(error("lighting", "wave", "fast"), "Unexpected argument 'fast' after 'lighting wave'.")
    }

    func testHelpSpellings() {
        XCTAssertEqual(command("help"), .help)
        XCTAssertEqual(command("-h"), .help)
        XCTAssertEqual(command("--help"), .help)
    }

    // MARK: - mistakes

    func testUnknownMonitorSettingsAreUsageErrors() {
        XCTAssertEqual(error("monitor", "status"), "Unknown monitor setting 'status'; use on, off, hold or swmon.")
        XCTAssertEqual(error("monitor", "swmn", "0.9"), "Unknown monitor setting 'swmn'; use on, off, hold or swmon.")
        XCTAssertEqual(error("monitor"), "monitor needs one of on, off, hold or swmon.")
    }

    func testMonitorLevelMustBeFromZeroToOne() {
        for level in ["1.5", "-0.1", "abc", "nan", "inf"] {
            XCTAssertEqual(error("monitor", "swmon", level),
                           "The monitor level must be a number from 0 to 1, not '\(level)'.")
        }
        XCTAssertEqual(error("monitor", "on", "0.5", "now"), "Unexpected argument 'now' after 'monitor on 0.5'.")
    }

    func testUnknownCommandsAreUsageErrors() {
        XCTAssertEqual(error("rout"), "Unknown command 'rout'.")
        XCTAssertEqual(error("--frobnicate"), "Unknown command '--frobnicate'.")
        XCTAssertEqual(error(""), "Unknown command ''.")
    }

    func testDurationsMustBeFinitePositiveNumbers() {
        for value in ["inf", "-1", "abc", "nan", "0"] {
            XCTAssertEqual(error("route", value),
                           "The route duration must be a number of seconds above 0, not '\(value)'.")
            XCTAssertEqual(error("listen", "Seiren FX", value),
                           "The listen duration must be a number of seconds above 0, not '\(value)'.")
            XCTAssertEqual(error("mix", value),
                           "The mix duration must be a number of seconds above 0, not '\(value)'.")
        }
    }

    func testRouteOptionsNeedAValue() {
        XCTAssertEqual(error("route", "--input"), "--input needs a value.")
        XCTAssertEqual(error("route", "--device"), "--device needs a value.")
        XCTAssertEqual(error("route", "5", "--device"), "--device needs a value.")
        XCTAssertEqual(error("route", "--device", "--input", "MacBook"), "--device needs a value.")
    }

    func testRouteRejectsBothTargetsASecondDurationAndUnknownOptions() {
        XCTAssertEqual(error("route", "--device", "seiren", "--input", "MacBook"), "Use either --device or --input.")
        XCTAssertEqual(error("route", "5", "6"), "Unexpected argument '6' after 'route'.")
        XCTAssertEqual(error("route", "--seconds", "5"), "Unknown route option '--seconds'.")
    }

    func testALightingSubcommandWithoutLightingSuggestsTheFullCommand() {
        XCTAssertEqual(error("spectrum"), "Did you mean: swift run seiren-probe lighting spectrum")
        XCTAssertEqual(error("static", "00FF00"), "Did you mean: swift run seiren-probe lighting static 00FF00")
        XCTAssertEqual(error("Info"), "Did you mean: swift run seiren-probe lighting Info")
    }

    // MARK: - usage text

    /// The first word of each usage line under "Commands:", split on "|" and
    /// ", " so `help, -h, --help` and `monitor on|off` give every spelling.
    private func usageSynopses() -> [[String]] {
        let lines = ProbeArguments.usage.components(separatedBy: "\n")
        let start = lines.firstIndex(of: "Commands:")! + 1
        return lines[start...]
            .prefix { !$0.isEmpty }
            .filter { $0.hasPrefix("  ") && !$0.hasPrefix("   ") }
            .map { line in
                let synopsis = line.dropFirst(2).components(separatedBy: "  ")[0]
                return synopsis.components(separatedBy: ", ").joined(separator: " ")
                    .split(separator: " ").map(String.init)
            }
    }

    func testUsageNamesEveryCommandTheParserAccepts() {
        let listed = Set(usageSynopses().flatMap { words in
            words[0] == "help" ? words : [words[0]]
        })
        XCTAssertEqual(listed, Set(ProbeArguments.CommandWord.allCases.map(\.rawValue)))
        for word in listed {
            if case .failure(let error) = ProbeArguments.parse([word]) {
                XCTAssertFalse(error.message.hasPrefix("Unknown command"), word)
            }
        }
    }

    func testUsageNamesEveryLightingSubcommandTheParserAccepts() {
        let listed = Set(usageSynopses().filter { $0[0] == "lighting" }.flatMap { words in
            words.count == 1 ? [] : words[1].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .components(separatedBy: "|")
        })
        XCTAssertEqual(listed, Set(ProbeArguments.LightingWord.allCases.map(\.rawValue)))
    }

    func testUsageListsEveryMonitorSetting() {
        let listed = Set(usageSynopses().filter { $0[0] == "monitor" }.flatMap { $0[1].components(separatedBy: "|") })
        XCTAssertEqual(listed, ["on", "off", "hold", "swmon"])
    }
}
