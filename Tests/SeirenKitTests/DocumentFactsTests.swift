import Foundation
import SeirenKit
import XCTest

/// Facts the documents state that the code decides.
final class DocumentFactsTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func lines(of path: String) throws -> [String] {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
    }

    /// Every `swift run seiren-probe` example is a command the tool accepts.
    func testDocumentedProbeCommandsParse() throws {
        let docs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("docs").path)
            .filter { $0.hasSuffix(".md") }.sorted().map { "docs/" + $0 }
        var count = 0
        var results: [String: Result<ProbeCommand, ProbeUsageError>] = [:]
        for path in ["README.md", "CONTRIBUTING.md"] + docs {
            for (index, line) in try lines(of: path).enumerated() {
                // Up to the closing backtick, a # outside quotes, or the end of the line.
                for match in line.matches(of: #/swift run seiren-probe((?:"[^"`]*"|[^`#])*)/#) {
                    let text = match.1.trimmingCharacters(in: .whitespaces)
                    // "Quoted text" and a <placeholder with spaces> are one argument each.
                    let arguments = text.matches(of: #/"([^"]*)"|<[^>]*>|\S+/#).map { String($0.1 ?? $0.0) }
                    let result = ProbeArguments.parse(arguments)
                    if case .failure(let error) = result {
                        XCTFail("\(path):\(index + 1): swift run seiren-probe \(text): \(error.message)")
                    }
                    results[text] = result
                    count += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(count, 37, "Expected the documented seiren-probe commands")
        XCTAssertEqual(results["mix 5 --app <bundle id>"], .success(.mix(seconds: 5, apps: ["<bundle id>"])))
        XCTAssertEqual(results[#"listen "Seiren FX" 10"#], .success(.listen(match: "Seiren FX", seconds: 10)))
        XCTAssertEqual(results[#"route 5 --device "<name>""#], .success(.route(seconds: 5, target: .device("<name>"))))
    }

    /// The V3 Pro's control report has one row in the table of section 1, with the size the code sends.
    func testProtocolTableStatesTheControlReportSize() throws {
        let protocolNotes = try lines(of: "docs/PROTOCOL.md")
        let start = try XCTUnwrap(protocolNotes.firstIndex { $0.hasPrefix("## 1.") }, "Missing section 1")
        let end = try XCTUnwrap(protocolNotes.firstIndex { $0.hasPrefix("## 2.") }, "Missing section 2")
        // Report ID, usage page, direction, size, notes.
        let rows = protocolNotes[start..<end].filter { $0.hasPrefix("|") }.map { line in
            line.filter { $0 != "*" && $0 != "`" }.dropFirst()
                .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }.filter { $0.count > 3 && $0[0] == "0x07" && $0[1].hasPrefix("0xFF53") }
        XCTAssertEqual(rows.count, 1, "Expected one row for report 0x07 on usage page 0xFF53")
        XCTAssertEqual(rows.first?[3], "\(RazerReport.bodyLength) B")
    }
}
