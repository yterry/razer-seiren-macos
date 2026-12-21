import Foundation

/// What the menu needs to know about this copy of the app and the Seiren FX
/// driver on this Mac. Tests pass fixed values.
@MainActor
struct HostFacts {
    var appVersion: String
    /// False for a bare `swift run` build.
    var isAppBundle: Bool
    var isDriverBundled: Bool
    var isDriverInstalled: Bool
    /// The driver versions are nil when there is no such driver or its version can't be read.
    var bundledDriverVersion: String?
    var installedDriverVersion: String?

    var driverUpdateAvailable: Bool {
        DriverInstaller.offersUpdate(bundledVersion: bundledDriverVersion, installedVersion: installedDriverVersion,
                                     isInstalled: isDriverInstalled)
    }

    /// The installed driver's version as text; nil when it is not installed.
    var installedDriverDescription: String? {
        installedDriverVersion ?? (isDriverInstalled ? "unknown version" : nil)
    }

    /// The real facts, read again on each call: an install or uninstall changes them.
    static func current() -> HostFacts {
        HostFacts(appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
                  isAppBundle: Bundle.main.bundleURL.pathExtension == "app",
                  isDriverBundled: DriverInstaller.isBundled,
                  isDriverInstalled: DriverInstaller.isInstalled,
                  bundledDriverVersion: DriverInstaller.bundledVersion,
                  installedDriverVersion: DriverInstaller.installedVersion)
    }
}
