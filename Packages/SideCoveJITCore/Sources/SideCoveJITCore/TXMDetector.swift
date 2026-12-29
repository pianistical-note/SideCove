import Darwin
import Foundation

/// Detects whether Trusted Execution Monitor (TXM / SPTM) is active on the current device.
///
/// Primary detection dynamically queries `IODeviceTree:/chosen/memory-map` via `IOKit.framework`
/// without requiring private headers. Falls back to OS version + hardware identifier heuristics
/// when IOKit returns `.unknown`.
public enum TXMDetector {
    /// Hardware probe via IOKit on iOS devices; returns `.unknown` on Simulator or if unavailable.
    public static func probeHardwareTXM() -> TXMStatus {
        #if os(iOS) && !targetEnvironment(simulator)
        return probeIOKitMemoryMap()
        #else
        return .unknown
        #endif
    }

    /// Resolves effective TXM status, combining the IOKit probe with the OS/model fallback.
    public static func detectStatus() -> TXMStatus {
        let hardware = probeHardwareTXM()
        if hardware != .unknown {
            return hardware
        }
        return heuristicFallback()
    }

    /// Resolves whether a TXM breakpoint-RPC script should be executed for a session.
    public static func shouldUseTXMScript(override: TXMOverrideMode) -> Bool {
        switch override {
        case .forceTXM:
            return true
        case .forcePreTXM:
            return false
        case .automatic:
            return detectStatus() == .present
        }
    }

    /// Returns the raw hardware model string (e.g., `iPhone17,1`, `iPad16,3`).
    public static func hardwareMachineIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }

    // MARK: - IOKit Dynamic Lookup

    private static func probeIOKitMemoryMap() -> TXMStatus {
        typealias IORegistryEntryFromPathFn = @convention(c) (mach_port_t, UnsafePointer<CChar>) -> UInt32
        typealias IORegistryEntryCreateCFPropertyFn = @convention(c) (
            UInt32,
            CFString,
            CFAllocator?,
            UInt32
        ) -> Unmanaged<CFTypeRef>?
        typealias IOObjectReleaseFn = @convention(c) (UInt32) -> kern_return_t

        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            return .unknown
        }
        defer { dlclose(handle) }

        guard let fromPathSym = dlsym(handle, "IORegistryEntryFromPath"),
              let copyPropSym = dlsym(handle, "IORegistryEntryCreateCFProperty"),
              let releaseSym = dlsym(handle, "IOObjectRelease") else {
            return .unknown
        }

        let entryFromPath = unsafeBitCast(fromPathSym, to: IORegistryEntryFromPathFn.self)
        let copyProperty = unsafeBitCast(copyPropSym, to: IORegistryEntryCreateCFPropertyFn.self)
        let releaseObject = unsafeBitCast(releaseSym, to: IOObjectReleaseFn.self)

        // kIOMainPortDefault == MACH_PORT_NULL (0)
        let entry = "IODeviceTree:/chosen/memory-map".withCString { path in
            entryFromPath(0, path)
        }
        guard entry != 0 else {
            return .unknown
        }
        defer { _ = releaseObject(entry) }

        if let keysUnmanaged = copyProperty(entry, "IORegistryEntryPropertyKeys" as CFString, kCFAllocatorDefault, 0) {
            let keysRef = keysUnmanaged.takeRetainedValue()
            if let keys = keysRef as? [String] {
                return keys.contains(where: { $0.localizedCaseInsensitiveContains("TXM") })
                    ? .present
                    : .absent
            }
        }

        if let txmUnmanaged = copyProperty(entry, "TXM" as CFString, kCFAllocatorDefault, 0) {
            _ = txmUnmanaged.takeRetainedValue()
            return .present
        }

        return .unknown
    }

    // MARK: - OS + Hardware Model Heuristic Fallback

    private static func heuristicFallback() -> TXMStatus {
        #if targetEnvironment(simulator)
        return .absent
        #else
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let machine = hardwareMachineIdentifier()

        if version.majorVersion >= 27 {
            if machine == "iPad8,11" || machine == "iPad8,12" {
                return .absent
            }
            return .present
        }

        guard version.majorVersion >= 26 else {
            return .absent
        }

        if let (major, minor) = parseModelNumbers(machine, prefix: "iPhone") {
            return (major > 14 || (major == 14 && minor >= 2)) ? .present : .absent
        }
        if let (major, minor) = parseModelNumbers(machine, prefix: "iPad") {
            return (major > 14 || (major == 14 && minor >= 5)) ? .present : .absent
        }

        return .unknown
        #endif
    }

    private static func parseModelNumbers(_ machine: String, prefix: String) -> (Int, Int)? {
        guard machine.hasPrefix(prefix) else { return nil }
        let suffix = machine.dropFirst(prefix.count)
        let parts = suffix.split(separator: ",")
        guard parts.count == 2,
              let major = Int(parts[0]),
              let minor = Int(parts[1]) else {
            return nil
        }
        return (major, minor)
    }
}
