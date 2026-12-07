import Foundation
import IOKit
import IOKit.hid

/// Everything `LightingSession` and `LightingController` ask of one HID
/// device. The lighting code reaches IOKit only through this protocol and
/// `LightingHIDManager`, so tests can run it on a fake. `IOKitLightingDevice`
/// is the real implementation.
///
/// `Sendable` because `LightingController` holds a device on the main actor
/// and talks to it on its exchange queue. It reads `productID` and
/// `carriesUsagePage` once, when the device attaches, and makes every other
/// call on that queue, so no two calls on one device overlap.
package protocol LightingHIDDevice: AnyObject, Sendable {
    /// The USB product ID, or nil when the device does not report one.
    var productID: Int? { get }
    /// True when this HID collection declares the given usage page.
    func carriesUsagePage(_ usagePage: Int) -> Bool

    /// Open the device non-exclusively.
    func open() -> IOReturn
    func close()
    /// SET_REPORT of a Feature report.
    func setFeatureReport(_ bytes: [UInt8], reportID: UInt8) -> IOReturn
    /// GET_REPORT of a Feature report into a buffer of `maxLength` bytes.
    /// `bytes` holds only what the device returned.
    func getFeatureReport(reportID: UInt8, maxLength: Int) -> (status: IOReturn, bytes: [UInt8])
    /// Block for the time between two reply polls.
    func wait(microseconds: UInt32)
}

/// Delivers the attached Razer HID devices and their removal.
/// `IOKitLightingManager` is the real implementation.
@MainActor
package protocol LightingHIDManager: AnyObject {
    /// Start reporting devices on the main actor. Devices already attached
    /// are reported as attached. A removal passes the same object its attach did.
    func start(attached: @escaping @MainActor (any LightingHIDDevice) -> Void,
               removed: @escaping @MainActor (any LightingHIDDevice) -> Void)
}

/// One `IOHIDDevice`. Unchecked because `IOHIDDevice` is not `Sendable`: the
/// callers make one call at a time, as `LightingHIDDevice` describes.
package final class IOKitLightingDevice: LightingHIDDevice, @unchecked Sendable {
    package let device: IOHIDDevice

    package init(_ device: IOHIDDevice) { self.device = device }

    package var productID: Int? {
        IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int
    }

    package func carriesUsagePage(_ usagePage: Int) -> Bool {
        LightingSession.carriesRazerChannel(device, usagePage: usagePage)
    }

    package func open() -> IOReturn { IOHIDDeviceOpen(device, 0) }   // 0 = kIOHIDOptionsTypeNone

    package func close() { IOHIDDeviceClose(device, 0) }

    package func setFeatureReport(_ bytes: [UInt8], reportID: UInt8) -> IOReturn {
        bytes.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(reportID),
                                 $0.baseAddress!, bytes.count)
        }
    }

    package func getFeatureReport(reportID: UInt8, maxLength: Int) -> (status: IOReturn, bytes: [UInt8]) {
        var buf = [UInt8](repeating: 0, count: maxLength)
        var len = CFIndex(buf.count)
        let status = buf.withUnsafeMutableBufferPointer {
            IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(reportID),
                                 $0.baseAddress!, &len)
        }
        return (status, Array(buf.prefix(max(0, len))))
    }

    package func wait(microseconds: UInt32) { usleep(microseconds) }
}

/// An `IOHIDManager` matching every Razer HID device, scheduled on the main
/// run loop so its callbacks arrive on the main thread.
@MainActor
package final class IOKitLightingManager: LightingHIDManager {
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    /// The wrapper handed out for each attached device, so its removal can
    /// pass the same object.
    private var devices: [IOHIDDevice: IOKitLightingDevice] = [:]
    private var onAttach: (@MainActor (any LightingHIDDevice) -> Void)?
    private var onRemove: (@MainActor (any LightingHIDDevice) -> Void)?

    package init() {}

    package func start(attached: @escaping @MainActor (any LightingHIDDevice) -> Void,
                       removed: @escaping @MainActor (any LightingHIDDevice) -> Void) {
        onAttach = attached
        onRemove = removed
        IOHIDManagerSetDeviceMatching(
            manager, [kIOHIDVendorIDKey: SeirenController.razerVendorID] as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            let hid = Unmanaged<IOKitLightingManager>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { hid.attached(device) }
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let hid = Unmanaged<IOKitLightingManager>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { hid.removed(device) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(),
                                        CFRunLoopMode.defaultMode.rawValue)
        // Deliberately no IOHIDManagerOpen here: matching callbacks work
        // without it, and it is the *device* open that trips the Input
        // Monitoring permission. Deferring that to the first lighting change
        // means users who never touch Lighting never see the TCC prompt.
    }

    private func attached(_ device: IOHIDDevice) {
        let wrapper = IOKitLightingDevice(device)
        devices[device] = wrapper
        onAttach?(wrapper)
    }

    private func removed(_ device: IOHIDDevice) {
        guard let wrapper = devices.removeValue(forKey: device) else { return }
        onRemove?(wrapper)
    }
}
