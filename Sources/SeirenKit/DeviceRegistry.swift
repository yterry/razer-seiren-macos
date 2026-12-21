import Foundation

/// Known Seiren models. The protocol is the same across the line (HID Feature
/// report to a Razer-audio vendor collection); only the PID, the capabilities,
/// and the captured command bytes differ per model — so adding a model is just
/// data. Audio features (monitoring, EQ, noise suppression, Seiren FX) need no
/// entry at all: `MonitorEngine` finds any Seiren by its Core Audio name.
public enum DeviceRegistry {
    /// Built-in models, one per `devices/*.json` file. The texts come from
    /// `DeviceRegistry+Builtins.swift`, which `scripts/generate-device-registry.sh`
    /// writes; a text that does not decode is skipped (a test keeps such a
    /// file off `main`). Command tables are empty until captured.
    public static let builtins: [DeviceModel] = builtinFiles.compactMap {
        try? decodeModel(from: Data($0.text.utf8))
    }

    /// All known models: built-ins plus any user JSON overrides found in
    /// `~/Library/Application Support/seiren-mac/devices/*.json`. A user file
    /// with the same PID overrides the built-in (handy while capturing).
    public static func all() -> [DeviceModel] {
        var byPID: [UInt16: DeviceModel] = [:]
        for m in builtins { byPID[m.pid] = m }
        for m in loadUserModels() { byPID[m.pid] = m }
        return byPID.values.sorted { $0.name < $1.name }
    }

    public static func devicesDirectory() -> URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("seiren-mac/devices", isDirectory: true)
    }

    static func loadUserModels() -> [DeviceModel] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: devicesDirectory(), includingPropertiesForKeys: nil
        ) else { return [] }

        var models: [DeviceModel] = []
        for file in files where file.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: file),
                  let model = try? decodeModel(from: data)
            else { continue }
            models.append(model)
        }
        return models
    }

    /// Decodes one device JSON file: a built-in text or a user override.
    static func decodeModel(from data: Data) throws -> DeviceModel {
        try JSONDecoder().decode(DeviceModel.self, from: data)
    }
}
