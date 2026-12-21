@testable import seiren_mac

extension HostFacts {
    /// Seiren 1.2.3 outside an app bundle, with the given Seiren FX versions
    /// bundled and installed, or without that driver where the version is nil.
    static func fixed(bundled: String? = nil, installed: String? = nil) -> HostFacts {
        HostFacts(appVersion: "1.2.3", isAppBundle: false,
                  isDriverBundled: bundled != nil, isDriverInstalled: installed != nil,
                  bundledDriverVersion: bundled, installedDriverVersion: installed)
    }
}
