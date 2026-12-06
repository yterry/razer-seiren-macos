import Foundation

/// A command `seiren-probe` runs, with its options already checked.
public enum ProbeCommand: Equatable, Sendable {
    /// No arguments: the read-only dump of every Seiren's Core Audio controls.
    case dump
    /// `monitor on|off|hold|swmon [level]`. The level is 0 to 1; nil leaves
    /// the play-through volume alone for on and off, and means 0.9 for hold and swmon.
    case monitor(MonitorAction, level: Float?)
    case route(seconds: Double, target: RouteTarget)
    case inputs
    case listen(match: String, seconds: Double)
    case startup(StartupOptions)
    case mix(seconds: Double, apps: [String])
    case procmon
    case driverCheck
    case lighting(LightingCommand)
    case help

    public enum MonitorAction: String, Sendable {
        case on, off, hold, swmon
    }

    /// Which input `route` runs the engine on.
    public enum RouteTarget: Equatable, Sendable {
        /// Automatic input, matching "seiren" with fallback.
        case automatic
        /// `--device`: a name substring, no fallback.
        case device(String)
        /// `--input`: a UID or name, fallback allowed.
        case input(String)
    }

    public struct StartupOptions: Equatable, Sendable {
        public var match: String
        public var trials: Int
        public var pause: Double
        public var noFX: Bool
        public var fxOnly: Bool

        public init(match: String = "seiren", trials: Int = 3, pause: Double = 10.0,
                    noFX: Bool = false, fxOnly: Bool = false) {
            self.match = match
            self.trials = trials
            self.pause = pause
            self.noFX = noFX
            self.fxOnly = fxOnly
        }
    }

    public enum LightingCommand: Equatable, Sendable {
        case info
        case scan
        case `static`(RGB)
        /// `off`, `spectrum`, `breathing`, `wave`, `fire` or `wheel`.
        case effect(ChromaEffect)
        /// One color per LED.
        case frame([RGB])
        case brightness(Int)
        case mode(UInt8)
    }
}

/// A command line `seiren-probe` does not accept: the message says what was
/// wrong, and the probe prints it with the usage text and exits 2.
public struct ProbeUsageError: Error, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// Reads `seiren-probe`'s command line. Kept out of the probe so every command
/// and every mistake is tested without opening a device.
public enum ProbeArguments {
    /// `arguments` excludes the program name.
    public static func parse(_ arguments: [String]) -> Result<ProbeCommand, ProbeUsageError> {
        guard let word = arguments.first else { return .success(.dump) }
        let rest = Array(arguments.dropFirst())
        guard let command = CommandWord(rawValue: word.lowercased()) else {
            if LightingWord(rawValue: word.lowercased()) != nil {
                return .failure(ProbeUsageError(
                    "Did you mean: swift run seiren-probe lighting \(arguments.joined(separator: " "))"))
            }
            return .failure(ProbeUsageError("Unknown command '\(word)'."))
        }
        do {
            return .success(try parse(command, rest))
        } catch {
            return .failure(error)
        }
    }

    /// Every command word the parser accepts, in lowercase.
    enum CommandWord: String, CaseIterable {
        case monitor, route, inputs, listen, startup, mix, procmon
        case driverCheck = "driver-check"
        case lighting, help
        case shortHelp = "-h"
        case longHelp = "--help"
    }

    /// Every `lighting` subcommand, in lowercase.
    enum LightingWord: String, CaseIterable {
        case info, scan, `static`, off, spectrum, breathing, wave, fire, wheel, frame, brightness, mode
    }

    static func parse(_ word: CommandWord, _ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        switch word {
        case .monitor: return try parseMonitor(args)
        case .route: return try parseRoute(args)
        case .inputs: return try noArguments(args, after: word.rawValue, .inputs)
        case .listen: return try parseListen(args)
        case .startup: return try parseStartup(args)
        case .mix: return try parseMix(args)
        case .procmon: return try noArguments(args, after: word.rawValue, .procmon)
        case .driverCheck: return try noArguments(args, after: word.rawValue, .driverCheck)
        case .lighting: return try parseLighting(args)
        case .help, .shortHelp, .longHelp: return try noArguments(args, after: word.rawValue, .help)
        }
    }

    static func parse(_ word: LightingWord,
                      _ args: [String]) throws(ProbeUsageError) -> ProbeCommand.LightingCommand {
        let after = "lighting \(word.rawValue)"
        switch word {
        case .info: return try noArguments(args, after: after, .info)
        case .scan: return try noArguments(args, after: after, .scan)
        case .static: return try parseStatic(args)
        case .off: return try noArguments(args, after: after, .effect(.off))
        case .spectrum: return try noArguments(args, after: after, .effect(.spectrum))
        case .breathing: return try noArguments(args, after: after, .effect(.breathing))
        case .wave: return try noArguments(args, after: after, .effect(.wave))
        case .fire: return try noArguments(args, after: after, .effect(.fire))
        case .wheel: return try noArguments(args, after: after, .effect(.wheel))
        case .frame: return try parseFrame(args)
        case .brightness: return try parseBrightness(args)
        case .mode: return try parseMode(args)
        }
    }

    /// Commands for the usage text: synopsis, then a one-line description.
    static let usageEntries: [(String, String)] = [
        ("monitor on|off [level]", "Turn hardware monitoring (sidetone) on or off; level is 0 to 1"),
        ("monitor hold [level]", "Start the mic, turn hardware monitoring on and hold until Return"),
        ("monitor swmon [level]", "Play the mic to the headphones in software and hold until Return"),
        ("route [seconds] [--device <name> | --input <uid or name>]",
         "Run the app's engine (5 s by default) and report what it saw"),
        ("inputs", "List the inputs, the default input and Automatic's choice"),
        ("listen <name> [seconds]", "Record the input matching <name> and report its peaks"),
        ("startup [--device <name>] [--trials N] [--pause S] [--no-fx | --fx-only]",
         "Measure cold mic startup and the Seiren FX overhead"),
        ("mix [seconds] [--app <bundle ID>]...", "Run the Stream Mixer, record Stream Mix and report its peaks"),
        ("procmon", "Watch which processes record audio"),
        ("driver-check", "Check the installed Seiren FX driver's devices"),
        ("lighting [info]", "Read the firmware, serial number, lighting mode and brightness"),
        ("lighting scan", "List the Razer HID collections"),
        ("lighting static RRGGBB", "Show one color"),
        ("lighting off|spectrum|breathing|wave|fire|wheel", "Turn the lighting off or start a built-in effect"),
        ("lighting frame RRGGBB[,...]", "Show one color on every LED, or 12 colors, one per LED"),
        ("lighting brightness 0-100", "Set the lighting brightness in percent"),
        ("lighting mode 0|3", "Set the device mode (3 = driver)"),
        ("help, -h, --help", "Print this text"),
    ]

    public static let usage: String = {
        let column = 31
        var lines = [
            "Usage: seiren-probe [command] [options]",
            "",
            "With no command, print a read-only dump of the Seiren's Core Audio controls.",
            "",
            "Commands:",
        ]
        for (synopsis, summary) in usageEntries {
            let lead = "  " + synopsis
            if lead.count <= column - 2 {
                lines.append(lead.padding(toLength: column, withPad: " ", startingAt: 0) + summary)
            } else {
                lines.append(lead)
                lines.append(String(repeating: " ", count: column) + summary)
            }
        }
        lines += [
            "",
            "Lighting commands other than scan need Input Monitoring permission for the terminal app.",
        ]
        return lines.joined(separator: "\n")
    }()

    // MARK: - commands

    static func parseMonitor(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        guard let word = args.first else {
            throw ProbeUsageError("monitor needs one of on, off, hold or swmon.")
        }
        guard let action = ProbeCommand.MonitorAction(rawValue: word.lowercased()) else {
            throw ProbeUsageError("Unknown monitor setting '\(word)'; use on, off, hold or swmon.")
        }
        guard args.count >= 2 else { return .monitor(action, level: nil) }
        try noArguments(Array(args.dropFirst(2)), after: "monitor \(word) \(args[1])", ())
        guard let level = Float(args[1]), level.isFinite, (0...1).contains(level) else {
            throw ProbeUsageError("The monitor level must be a number from 0 to 1, not '\(args[1])'.")
        }
        return .monitor(action, level: level)
    }

    static func parseRoute(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        var seconds: Double?
        var device: String?
        var input: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--device":
                device = try value(of: args, at: i); i += 2
            case "--input":
                input = try value(of: args, at: i); i += 2
            default:
                seconds = try positional(args[i], after: "route", seconds); i += 1
            }
        }
        if device != nil && input != nil { throw ProbeUsageError("Use either --device or --input.") }
        let target: ProbeCommand.RouteTarget = device.map { .device($0) } ?? input.map { .input($0) } ?? .automatic
        return .route(seconds: seconds ?? 5, target: target)
    }

    static func parseListen(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        guard let match = args.first else { throw ProbeUsageError("listen needs an input name.") }
        guard args.count >= 2 else { return .listen(match: match, seconds: 5) }
        try noArguments(Array(args.dropFirst(2)), after: "listen \(match) \(args[1])", ())
        return .listen(match: match, seconds: try duration(args[1], for: "listen"))
    }

    static func parseStartup(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        var options = ProbeCommand.StartupOptions()
        var i = 0
        while i < args.count {
            let option = args[i]
            switch option {
            case "--no-fx":
                options.noFX = true; i += 1; continue
            case "--fx-only":
                options.fxOnly = true; i += 1; continue
            case "--device":
                let name = try value(of: args, at: i)
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ProbeUsageError("--device needs a name.")
                }
                options.match = name
            case "--trials":
                let text = try value(of: args, at: i)
                guard let count = Int(text), count > 0 else {
                    throw ProbeUsageError("--trials needs a whole number above 0, not '\(text)'.")
                }
                options.trials = count
            case "--pause":
                let text = try value(of: args, at: i)
                guard let seconds = Double(text), seconds.isFinite, seconds >= 0 else {
                    throw ProbeUsageError("--pause needs a number of seconds, 0 or more, not '\(text)'.")
                }
                options.pause = seconds
            default:
                throw ProbeUsageError("Unknown startup option '\(option)'.")
            }
            i += 2
        }
        if options.noFX && options.fxOnly { throw ProbeUsageError("Use either --no-fx or --fx-only.") }
        return .startup(options)
    }

    static func parseMix(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        var seconds: Double?
        var apps: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "--app" {
                apps.append(try value(of: args, at: i)); i += 2
            } else {
                seconds = try positional(args[i], after: "mix", seconds); i += 1
            }
        }
        return .mix(seconds: seconds ?? 5, apps: apps)
    }

    static func parseLighting(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand {
        guard let word = args.first else { return .lighting(.info) }
        guard let subcommand = LightingWord(rawValue: word.lowercased()) else {
            throw ProbeUsageError("Unknown lighting command '\(word)'.")
        }
        return .lighting(try parse(subcommand, Array(args.dropFirst())))
    }

    // MARK: - lighting subcommands

    static func parseStatic(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand.LightingCommand {
        guard args.count == 1, let color = RGB(hex: args[0]) else {
            throw ProbeUsageError("lighting static needs one color as RRGGBB.")
        }
        return .static(color)
    }

    static func parseFrame(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand.LightingCommand {
        let ledCount = SeirenV3ProLighting.ledCount
        guard args.count == 1 else {
            throw ProbeUsageError("lighting frame needs 1 or \(ledCount) colors as RRGGBB,RRGGBB,...")
        }
        var colors = args[0].split(separator: ",").compactMap { RGB(hex: String($0)) }
        if colors.count == 1 { colors = Array(repeating: colors[0], count: ledCount) }
        guard colors.count == ledCount else { throw ProbeUsageError("Need 1 or \(ledCount) colors.") }
        return .frame(colors)
    }

    static func parseBrightness(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand.LightingCommand {
        guard args.count == 1, let percent = Int(args[0]) else {
            throw ProbeUsageError("lighting brightness needs a percentage from 0 to 100.")
        }
        return .brightness(percent)
    }

    static func parseMode(_ args: [String]) throws(ProbeUsageError) -> ProbeCommand.LightingCommand {
        guard args.count == 1, let mode = UInt8(args[0]), mode == 0 || mode == 3 else {
            throw ProbeUsageError("lighting mode needs 0 or 3.")
        }
        return .mode(mode)
    }

    // MARK: - helpers

    /// `result`, after checking nothing follows the command.
    static func noArguments<T>(_ args: [String], after command: String,
                               _ result: T) throws(ProbeUsageError) -> T {
        if let extra = args.first { throw unexpected(extra, after: command) }
        return result
    }

    static func unexpected(_ argument: String, after command: String) -> ProbeUsageError {
        ProbeUsageError("Unexpected argument '\(argument)' after '\(command)'.")
    }

    /// The value after the option at `index`; another option there counts as missing.
    static func value(of args: [String], at index: Int) throws(ProbeUsageError) -> String {
        guard index + 1 < args.count, !args[index + 1].hasPrefix("--") else {
            throw ProbeUsageError("\(args[index]) needs a value.")
        }
        return args[index + 1]
    }

    /// The one duration `route` and `mix` take, read from a word that is not one of their options.
    static func positional(_ text: String, after command: String,
                           _ seconds: Double?) throws(ProbeUsageError) -> Double {
        if text.hasPrefix("--") { throw ProbeUsageError("Unknown \(command) option '\(text)'.") }
        guard seconds == nil else { throw unexpected(text, after: command) }
        return try duration(text, for: command)
    }

    static func duration(_ text: String, for command: String) throws(ProbeUsageError) -> Double {
        guard let seconds = Double(text), seconds.isFinite, seconds > 0 else {
            throw ProbeUsageError("The \(command) duration must be a number of seconds above 0, not '\(text)'.")
        }
        return seconds
    }
}
