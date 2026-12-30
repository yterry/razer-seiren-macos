import XCTest

/// Settings that live only in this object. A `UserDefaults` suite, even one in
/// a temporary directory, is kept in a file outside the test process, and can
/// go back to an earlier value from it after a test has saved a new one.
///
/// Reads and writes of a typed value, such as `integer(forKey:)`, go through
/// the methods here, so `UserDefaults` still converts them as it does in the app.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }

    override func set(_ value: Any?, forKey defaultName: String) {
        if let value {
            // A suite raises an exception for a value it cannot save.
            XCTAssertTrue(PropertyListSerialization.propertyList(value, isValidFor: .binary),
                          "\(defaultName) cannot be saved: \(value)")
        }
        values[defaultName] = value
    }

    override func removeObject(forKey defaultName: String) { values[defaultName] = nil }

    override func dictionaryRepresentation() -> [String: Any] { values }
}
