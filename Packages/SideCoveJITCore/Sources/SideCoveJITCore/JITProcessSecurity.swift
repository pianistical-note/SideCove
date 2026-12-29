import Darwin
import Foundation

/// Runtime code-signing & entitlement inspection helpers for the current host process.
public enum JITProcessSecurity {
    private static let csOpsStatus: UInt32 = 0
    private static let csDebuggedFlag: UInt32 = 0x1000_0000

    /// Returns `true` if the current process has `CS_DEBUGGED` set in its kernel code-signing flags.
    public static func isCurrentProcessDebugged() -> Bool {
        typealias CsopsFn = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else {
            return false
        }
        let csops = unsafeBitCast(sym, to: CsopsFn.self)
        var flags: UInt32 = 0
        let rc = csops(getpid(), csOpsStatus, &flags, MemoryLayout<UInt32>.size)
        return rc == 0 && (flags & csDebuggedFlag) != 0
    }

    /// Returns `true` if the current process carries `get-task-allow == true` in its entitlements.
    /// Must always be called from the target host process (never from a helper `.appex`).
    public static func currentProcessHasGetTaskAllow() -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        typealias SecTaskCreateFromSelfFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias SecTaskCopyValueForEntitlementFn = @convention(c) (
            CFTypeRef,
            CFString,
            UnsafeMutablePointer<Unmanaged<CFError>?>?
        ) -> Unmanaged<CFTypeRef>?

        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let createSym = dlsym(rtldDefault, "SecTaskCreateFromSelf"),
              let copySym = dlsym(rtldDefault, "SecTaskCopyValueForEntitlement") else {
            return false
        }

        let createFromSelf = unsafeBitCast(createSym, to: SecTaskCreateFromSelfFn.self)
        let copyEntitlement = unsafeBitCast(copySym, to: SecTaskCopyValueForEntitlementFn.self)

        guard let taskUnmanaged = createFromSelf(nil) else {
            return false
        }
        let task = taskUnmanaged.takeRetainedValue()

        guard let valueUnmanaged = copyEntitlement(task, "get-task-allow" as CFString, nil) else {
            return false
        }
        let value = valueUnmanaged.takeRetainedValue()
        return CFGetTypeID(value) == CFBooleanGetTypeID() && (value as! CFBoolean) == kCFBooleanTrue
        #endif
    }

    /// Polls until `CS_DEBUGGED` becomes set on the current process or the timeout elapses.
    public static func waitUntilDebugged(
        timeoutSeconds: Double,
        pollIntervalMilliseconds: UInt32 = 25
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if isCurrentProcessDebugged() {
                return true
            }
            usleep(pollIntervalMilliseconds * 1_000)
        }
        return isCurrentProcessDebugged()
    }
}
