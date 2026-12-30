//
//  ContainerRuntimeHooks.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import Darwin
import Foundation
import ObjectiveC
import Security
import Zsign
import os

// MARK: - Host Snapshot & Guest Sandbox Context

/// Captures SideCove's real host paths and bundle identity before any guest hooks activate.
nonisolated struct ContainerHostSnapshot: Sendable {
    let hostBundleURL: URL
    let hostBundleIdentifier: String
    let hostHomeDirectoryPath: String
    let hostDocumentsURL: URL?
    let hostAppSupportURL: URL?
    let hostTemporaryURL: URL

    static func capture() -> ContainerHostSnapshot {
        // Resolve host paths purely from POSIX environment variables (`SIDECOVE_HOST_HOME` / `HOME` / `TMPDIR`)
        // so Foundation's `NSHomeDirectory()` / `NSSearchPathForDirectoriesInDomains` cache is NOT primed
        // with SideCove's host home before `setenv("HOME", ...)` switches to the guest container.
        let hostHomeURL = ContainerStorage.hostHomeURL
        let hostHomePath = hostHomeURL?.path ?? ContainerStorage.canonicalPath(NSHomeDirectory())
        let hostDocsURL = hostHomeURL?.appendingPathComponent("Documents", isDirectory: true)
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                .map { ContainerStorage.canonicalURL(for: $0, isDirectory: true) }
        let hostAppSupportURL = hostHomeURL?
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                .map { ContainerStorage.canonicalURL(for: $0, isDirectory: true) }

        let hostTmpURL: URL
        if let rawTmp = getenv("TMPDIR").map({ String(cString: $0) }), !rawTmp.isEmpty {
            hostTmpURL = URL(fileURLWithPath: ContainerStorage.canonicalPath(rawTmp), isDirectory: true)
        } else if let hostHomeURL {
            hostTmpURL = hostHomeURL.appendingPathComponent("tmp", isDirectory: true)
        } else {
            hostTmpURL = FileManager.default.temporaryDirectory
        }

        return ContainerHostSnapshot(
            hostBundleURL: ContainerStorage.canonicalURL(for: Bundle.main.bundleURL, isDirectory: true),
            hostBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.bertonicsoftwares.SideCove",
            hostHomeDirectoryPath: hostHomePath,
            hostDocumentsURL: hostDocsURL,
            hostAppSupportURL: hostAppSupportURL,
            hostTemporaryURL: hostTmpURL
        )
    }
}

/// Active runtime virtualization context describing the running guest app and its isolated sandbox.
nonisolated final class ContainerSandboxContext: @unchecked Sendable {
    let app: ContainerAppRecord
    let profile: ContainerDataProfile
    let guestBundleURL: URL
    let guestExecutableURL: URL
    let guestBundle: Bundle
    let guestDataRootURL: URL
    let appGroupDirectories: [String: URL]
    let tweakURLs: [URL]
    let hostSnapshot: ContainerHostSnapshot
    let guestSDKVersion: UInt32
    let guestMinOSVersion: UInt32
    let isolatedDefaultsSuiteName: String
    var isolatedUserDefaults: UserDefaults?
    var mergedGuestInfoDictionary: NSMutableDictionary?
    var injectedGuestInfoDictionary: NSMutableDictionary?
    var injectedUsageDescriptionKeys: [String] = []
    var fallbackUsageDescriptions: [String: AnyObject] = [:]

    init(
        app: ContainerAppRecord,
        profile: ContainerDataProfile,
        guestBundleURL: URL,
        guestExecutableURL: URL,
        guestBundle: Bundle,
        guestDataRootURL: URL,
        appGroupDirectories: [String: URL],
        tweakURLs: [URL],
        hostSnapshot: ContainerHostSnapshot,
        guestSDKVersion: UInt32 = 0,
        guestMinOSVersion: UInt32 = 0
    ) {
        self.app = app
        self.profile = profile
        self.guestBundleURL = guestBundleURL
        self.guestExecutableURL = guestExecutableURL
        self.guestBundle = guestBundle
        self.guestDataRootURL = guestDataRootURL
        self.appGroupDirectories = appGroupDirectories
        self.tweakURLs = tweakURLs
        self.hostSnapshot = hostSnapshot
        self.guestSDKVersion = guestSDKVersion
        self.guestMinOSVersion = guestMinOSVersion
        self.isolatedDefaultsSuiteName = app.bundleIdentifier
        self.isolatedUserDefaults = nil
        self.mergedGuestInfoDictionary = nil
    }

    var documentsURL: URL {
        guestDataRootURL.appendingPathComponent("Documents", isDirectory: true)
    }

    var libraryURL: URL {
        guestDataRootURL.appendingPathComponent("Library", isDirectory: true)
    }

    var cachesURL: URL {
        libraryURL.appendingPathComponent("Caches", isDirectory: true)
    }

    var applicationSupportURL: URL {
        libraryURL.appendingPathComponent("Application Support", isDirectory: true)
    }

    var preferencesURL: URL {
        libraryURL.appendingPathComponent("Preferences", isDirectory: true)
    }

    var temporaryURL: URL {
        guestDataRootURL.appendingPathComponent("tmp", isDirectory: true)
    }
}

// MARK: - Optional Low-Level C/dyld Hook Extension Point

/// Protocol for plugging in an optional low-level C symbol rebinding backend (e.g. `litehook` / `fishhook`
/// for `dyld4::_NSGetExecutablePath`, POSIX `open`/`stat`, and C `SecItem*` interception).
nonisolated protocol ContainerLowLevelHookProvider: Sendable {
    var providerName: String { get }
    func installHooks(for context: ContainerSandboxContext) throws
    func uninstallHooks()
}

// MARK: - Per-Profile Keychain Isolation Bridge

/// Provides deterministic Keychain namespace scoping and cleanup per `ContainerDataProfile`,
/// ensuring guest apps and multi-profiles cannot clobber SideCove's own Keychain items or each other.
nonisolated enum ContainerKeychainBridge {
    private static let keyPrefix = "sc.guest."

    static func scopedService(
        originalService: String,
        profile: ContainerDataProfile,
        mode: ContainerKeychainIsolationMode
    ) -> String {
        switch mode {
        case .namespacedPrefix:
            return "\(keyPrefix)\(profile.keychainNamespace).\(originalService)"
        case .accessGroupSlot, .sharedHost:
            return originalService
        }
    }

    /// Resolves a dedicated Keychain access group string when `.accessGroupSlot` mode is active.
    static func accessGroupIdentifier(
        for profile: ContainerDataProfile,
        teamID: String,
        hostBundleIdentifier: String
    ) -> String? {
        guard let slot = profile.keychainGroupSlot, slot >= 0, !teamID.isEmpty else {
            return nil
        }
        return "\(teamID).\(hostBundleIdentifier).shared.\(slot)"
    }

    /// Removes all namespaced Keychain entries created under `profile` (safe to call on profile deletion).
    static func purgeKeychainItems(for profile: ContainerDataProfile) {
        let prefix = "\(keyPrefix)\(profile.keychainNamespace)."
        let prefixData = Data(prefix.utf8)
        let classes: [CFString] = [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassKey]

        for secClass in classes {
            let query: [String: Any] = [
                kSecClass as String: secClass,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            var result: AnyObject?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let entries = result as? [[String: Any]] else {
                continue
            }

            let scopeAttrKey: String
            if secClass == kSecClassInternetPassword {
                scopeAttrKey = kSecAttrServer as String
            } else if secClass == kSecClassKey {
                scopeAttrKey = kSecAttrApplicationTag as String
            } else {
                scopeAttrKey = kSecAttrService as String
            }

            for entry in entries {
                let rawScope = entry[scopeAttrKey]
                let matchesPrefix: Bool
                if let scopedString = rawScope as? String {
                    matchesPrefix = scopedString.hasPrefix(prefix)
                } else if let scopedData = rawScope as? Data {
                    matchesPrefix = scopedData.starts(with: prefixData)
                } else {
                    matchesPrefix = false
                }
                guard matchesPrefix, let scopedValue = rawScope else { continue }

                var deleteQuery: [String: Any] = [
                    kSecClass as String: secClass,
                    scopeAttrKey: scopedValue,
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                if secClass == kSecClassKey {
                    if let keyClass = entry[kSecAttrKeyClass as String] {
                        deleteQuery[kSecAttrKeyClass as String] = keyClass
                    }
                    if let appLabel = entry[kSecAttrApplicationLabel as String] {
                        deleteQuery[kSecAttrApplicationLabel as String] = appLabel
                    }
                } else if let account = entry[kSecAttrAccount as String] as? String {
                    deleteQuery[kSecAttrAccount as String] = account
                }
                SecItemDelete(deleteQuery as CFDictionary)
            }
        }
    }
}

// MARK: - Objective-C Runtime Virtualization Hooks

/// Thread-safe Foundation/ObjC runtime hook layer that redirects `Bundle.main`, `FileManager`
/// sandbox/App-Group URLs, `UserDefaults.standard`, and `ProcessInfo` environment/arguments
/// to the active guest container without corrupting SideCove's own persisted state.
nonisolated enum ContainerRuntimeHooks {
    private struct HookState {
        var isSwizzled: Bool = false
        var activeContext: ContainerSandboxContext?
        var hostMainBundle: Bundle = .main
        var expectedContainerURLIMP: IMP?
        var expectedStandardDefaultsIMP: IMP?
    }

    private static let stateLock = OSAllocatedUnfairLock(initialState: HookState())

    static var activeContext: ContainerSandboxContext? {
        stateLock.withLock { $0.activeContext }
    }

    static var isActive: Bool {
        stateLock.withLock { $0.activeContext != nil }
    }

    /// Activates Foundation, CoreFoundation preference container, Keychain, and dyld/process hooks
    /// for `context`. Idempotent and reversible.
    static func activate(context: ContainerSandboxContext) {
        // Capture SideCove's real host Bundle.main before overwriting Foundation's cached
        // `NSBundle._MergedGlobals`, while still patching `_MergedGlobals` before swizzling
        // `+[NSBundle mainBundle]` so the instruction scanner sees Apple's original IMP.
        let hostBundle: Bundle = stateLock.withLock { state in
            if !state.isSwizzled {
                state.hostMainBundle = Bundle.main
            }
            return state.hostMainBundle
        }

        // Precompute guest privacy usage-description fallbacks before activating Bundle swizzles
        // so missing/legacy UsageDescription keys fall back cleanly to guest sibling keys or
        // SideCove's host Info.plist without mutating the guest's own defined strings.
        populateUsageDescriptionFallbacks(for: context, hostBundle: hostBundle)

        Zsign.setContainerBootstrapStage("overwrite-nsbundle")
        Zsign.overwriteMainNSBundle(context.guestBundle)

        Zsign.setContainerBootstrapStage("activate-swizzles")
        stateLock.withLock { state in
            if !state.isSwizzled {
                installObjectiveCSwizzles()
                state.expectedContainerURLIMP = class_getInstanceMethod(
                    FileManager.self,
                    #selector(FileManager.containerURL(forSecurityApplicationGroupIdentifier:))
                ).map(method_getImplementation)
                state.expectedStandardDefaultsIMP = class_getClassMethod(
                    UserDefaults.self,
                    #selector(getter: UserDefaults.standard)
                ).map(method_getImplementation)
                state.isSwizzled = true
            }
            state.activeContext = context
        }

        Zsign.setContainerBootstrapStage("overwrite-cfbundle")
        Zsign.overwriteMainCFBundle(context.guestBundle)

        Zsign.setContainerBootstrapStage("overwrite-execpath")
        Zsign.overwriteMainExecutablePath(context.guestExecutableURL.path)

        Zsign.setContainerBootstrapStage("install-userdefaults")
        if context.app.configuration.dataIsolationMode == .strictContainer {
            let guestDefaults = Zsign.installGuestUserDefaultsHooks(
                guestHomePath: context.guestDataRootURL.path,
                guestBundleIdentifier: context.app.bundleIdentifier,
                hostBundleIdentifier: context.hostSnapshot.hostBundleIdentifier
            )
            context.isolatedUserDefaults = guestDefaults
            Zsign.installGuestCookiesHook(
                hostHomePath: context.hostSnapshot.hostHomeDirectoryPath,
                guestHomePath: context.guestDataRootURL.path
            )
        } else {
            context.isolatedUserDefaults = nil
        }

        Zsign.setContainerBootstrapStage("install-lowlevel")
        let keychainNamespace = context.app.configuration.keychainIsolationMode == .namespacedPrefix
            ? context.profile.keychainNamespace
            : ""
        Zsign.installGuestLowLevelHooks(
            guestExecutablePath: context.guestExecutableURL.path,
            guestExecutableName: context.app.executableName,
            keychainNamespace: keychainNamespace,
            hostBundlePath: context.hostSnapshot.hostBundleURL.path
        )
        Zsign.setContainerBootstrapStage("install-sdk-compat")
        // Only spoof process-global dyld SDK queries when the guest lacks a
        // UIApplicationSceneManifest (legacy pre-scene apps that would otherwise hit
        // iOS 27's mandatory UIScene lifecycle trap) or when Fix Black Screen is enabled.
        // Modern scene-based apps keep the host's native dyld SDK/minos state so UIKit,
        // Foundation, and Swift bridging never observe a mid-process SDK version flip.
        let guestHasSceneManifest = context.guestBundle.infoDictionary?["UIApplicationSceneManifest"] != nil
        let shouldSpoofGuestSDK = !guestHasSceneManifest || context.app.configuration.fixBlackScreen
        Zsign.installGuestSDKCompatibilityHooks(
            guestSDKVersion: shouldSpoofGuestSDK ? context.guestSDKVersion : 0,
            guestMinOSVersion: 0
        )
        Zsign.installGuestMetalHooks()
        Zsign.installGuestDead10ccFix()
    }

    /// Re-asserts SideCove's critical container isolation ObjC hooks (`FileManager` App Group
    /// container redirection and `UserDefaults.standard`) after guest binaries and tweaks have
    /// finished `dlopen`, preventing bundled sideload-fix dylibs (such as `zxPluginsInject`) from
    /// silently replacing SideCove's sandbox hooks without chaining to `%orig`.
    static func reassertPostLoadHooks() {
        stateLock.withLock { state in
            guard state.activeContext?.app.configuration.dataIsolationMode == .strictContainer else {
                return
            }

            if let expectedContainerIMP = state.expectedContainerURLIMP,
               let method = class_getInstanceMethod(
                   FileManager.self,
                   #selector(FileManager.containerURL(forSecurityApplicationGroupIdentifier:))
               ),
               method_getImplementation(method) != expectedContainerIMP {
                method_setImplementation(method, expectedContainerIMP)
            }

            if let expectedDefaultsIMP = state.expectedStandardDefaultsIMP,
               let method = class_getClassMethod(
                   UserDefaults.self,
                   #selector(getter: UserDefaults.standard)
               ),
               method_getImplementation(method) != expectedDefaultsIMP {
                method_setImplementation(method, expectedDefaultsIMP)
            }
        }
    }

    /// Clears the active guest context so Foundation, preferences, Keychain, and dyld APIs
    /// immediately resolve back to SideCove's host sandbox.
    static func deactivate() {
        Zsign.restoreGuestSDKCompatibilityHooks()
        Zsign.restoreGuestMetalHooks()
        Zsign.restoreGuestLowLevelHooks()
        Zsign.restoreGuestCookiesHook()
        Zsign.restoreGuestUserDefaultsHooks()
        Zsign.restoreMainExecutablePath()
        Zsign.restoreMainCFBundle()
        Zsign.restoreMainNSBundle()
        stateLock.withLock { state in
            if let context = state.activeContext {
                if let injectedDict = context.injectedGuestInfoDictionary {
                    for key in context.injectedUsageDescriptionKeys {
                        injectedDict.removeObject(forKey: key as NSString)
                    }
                }
                context.injectedGuestInfoDictionary = nil
                context.injectedUsageDescriptionKeys = []
                context.mergedGuestInfoDictionary = nil
                context.fallbackUsageDescriptions = [:]
                context.isolatedUserDefaults = nil
            }
            state.activeContext = nil
        }
    }

    // MARK: - Swizzle Installation

    private static func installObjectiveCSwizzles() {
        // 1. Bundle.main
        swizzleClassMethod(
            Bundle.self,
            original: #selector(getter: Bundle.main),
            replacement: #selector(Bundle.sc_guestMainBundle)
        )

        // 2. Bundle.bundleIdentifier (spoofs guest bundle ID cleanly)
        swizzleInstanceMethod(
            Bundle.self,
            original: #selector(getter: Bundle.bundleIdentifier),
            replacement: #selector(Bundle.sc_guestBundleIdentifier)
        )

        // 2b. Bundle privacy usage-description fallbacks (legacy/modern keys & host Info.plist)
        swizzleInstanceMethod(
            Bundle.self,
            original: #selector(Bundle.object(forInfoDictionaryKey:)),
            replacement: #selector(Bundle.sc_guestObject(forInfoDictionaryKey:))
        )
        swizzleInstanceMethod(
            Bundle.self,
            original: #selector(getter: Bundle.infoDictionary),
            replacement: #selector(Bundle.sc_guestInfoDictionary)
        )

        // 3. FileManager.urls(for:in:)
        swizzleInstanceMethod(
            FileManager.self,
            original: #selector(FileManager.urls(for:in:)),
            replacement: #selector(FileManager.sc_urls(for:in:))
        )

        // 4. FileManager.url(for:in:appropriateFor:create:)
        swizzleInstanceMethod(
            FileManager.self,
            original: #selector(FileManager.url(for:in:appropriateFor:create:)),
            replacement: #selector(FileManager.sc_url(for:in:appropriateFor:create:))
        )

        // 5. FileManager.containerURL(forSecurityApplicationGroupIdentifier:)
        swizzleInstanceMethod(
            FileManager.self,
            original: #selector(FileManager.containerURL(forSecurityApplicationGroupIdentifier:)),
            replacement: #selector(FileManager.sc_containerURL(forSecurityApplicationGroupIdentifier:))
        )

        // 6. UserDefaults.standard
        swizzleClassMethod(
            UserDefaults.self,
            original: #selector(getter: UserDefaults.standard),
            replacement: #selector(UserDefaults.sc_guestStandardDefaults)
        )

        // 7. ProcessInfo.environment & arguments
        swizzleInstanceMethod(
            ProcessInfo.self,
            original: #selector(getter: ProcessInfo.environment),
            replacement: #selector(ProcessInfo.sc_guestEnvironment)
        )
        swizzleInstanceMethod(
            ProcessInfo.self,
            original: #selector(getter: ProcessInfo.arguments),
            replacement: #selector(ProcessInfo.sc_guestArguments)
        )
    }

    private static func swizzleClassMethod(_ cls: AnyClass, original: Selector, replacement: Selector) {
        guard let originalMethod = class_getClassMethod(cls, original),
              let replacementMethod = class_getClassMethod(cls, replacement) else {
            return
        }
        method_exchangeImplementations(originalMethod, replacementMethod)
    }

    private static func swizzleInstanceMethod(_ cls: AnyClass, original: Selector, replacement: Selector) {
        guard let originalMethod = class_getInstanceMethod(cls, original),
              let replacementMethod = class_getInstanceMethod(cls, replacement) else {
            return
        }
        method_exchangeImplementations(originalMethod, replacementMethod)
    }

    // MARK: - Redirect Resolution Helpers

    fileprivate static func redirectedDirectoryURL(
        for directory: FileManager.SearchPathDirectory,
        domainMask: FileManager.SearchPathDomainMask
    ) -> URL? {
        guard domainMask.contains(.userDomainMask),
              let context = activeContext,
              context.app.configuration.dataIsolationMode == .strictContainer else {
            return nil
        }

        switch directory {
        case .documentDirectory:
            return context.documentsURL
        case .libraryDirectory:
            return context.libraryURL
        case .cachesDirectory:
            return context.cachesURL
        case .applicationSupportDirectory:
            return context.applicationSupportURL
        default:
            return nil
        }
    }

    private static let usageDescriptionSiblingFallbacks: [String: [String]] = [
        "NSCalendarsFullAccessUsageDescription": ["NSCalendarsUsageDescription"],
        "NSCalendarsWriteOnlyAccessUsageDescription": ["NSCalendarsUsageDescription", "NSCalendarsFullAccessUsageDescription"],
        "NSCalendarsUsageDescription": ["NSCalendarsFullAccessUsageDescription"],
        "NSRemindersFullAccessUsageDescription": ["NSRemindersUsageDescription"],
        "NSRemindersUsageDescription": ["NSRemindersFullAccessUsageDescription"],
        "NSLocationAlwaysAndWhenInUseUsageDescription": [
            "NSLocationAlwaysUsageDescription",
            "NSLocationWhenInUseUsageDescription",
            "NSLocationUsageDescription"
        ],
        "NSLocationAlwaysUsageDescription": [
            "NSLocationAlwaysAndWhenInUseUsageDescription",
            "NSLocationWhenInUseUsageDescription"
        ],
        "NSLocationWhenInUseUsageDescription": [
            "NSLocationAlwaysAndWhenInUseUsageDescription",
            "NSLocationUsageDescription"
        ],
        "NSBluetoothAlwaysUsageDescription": ["NSBluetoothPeripheralUsageDescription"],
        "NSBluetoothPeripheralUsageDescription": ["NSBluetoothAlwaysUsageDescription"],
        "NSPhotoLibraryAddUsageDescription": ["NSPhotoLibraryUsageDescription"]
    ]

    private static func rawObjectiveCInfoDictionary(for bundle: Bundle) -> NSDictionary? {
        bundle.perform(#selector(getter: Bundle.infoDictionary))?.takeUnretainedValue() as? NSDictionary
    }

    private static func populateUsageDescriptionFallbacks(
        for context: ContainerSandboxContext,
        hostBundle: Bundle
    ) {
        let rawGuestInfo = rawObjectiveCInfoDictionary(for: context.guestBundle)
        let rawHostInfo = rawObjectiveCInfoDictionary(for: hostBundle)

        var fallbacks: [String: AnyObject] = [:]

        // 1. Bridge legacy <-> modern privacy keys using the guest's own localized/base strings first.
        for (targetKey, siblingKeys) in usageDescriptionSiblingFallbacks
        where rawGuestInfo?.object(forKey: targetKey as NSString) == nil {
            for sibling in siblingKeys {
                if let value = context.guestBundle.object(forInfoDictionaryKey: sibling)
                    ?? rawGuestInfo?.object(forKey: sibling as NSString) {
                    fallbacks[targetKey] = value as AnyObject
                    break
                }
            }
        }

        // 2. Fall back to SideCove's host privacy usage descriptions for any remaining missing keys
        //    (e.g., older-SDK guests or tweaks requesting Camera/Mic/Photos/Face ID/etc.).
        if let rawHostInfo {
            for (rawKey, rawValue) in rawHostInfo {
                guard let key = rawKey as? String,
                      key.hasSuffix("UsageDescription"),
                      rawGuestInfo?.object(forKey: key as NSString) == nil,
                      fallbacks[key] == nil else {
                    continue
                }
                fallbacks[key] = rawValue as AnyObject
            }
        }

        context.fallbackUsageDescriptions = fallbacks
        context.injectedGuestInfoDictionary = nil
        context.injectedUsageDescriptionKeys = []
        context.mergedGuestInfoDictionary = nil

        guard !fallbacks.isEmpty else {
            return
        }

        // Prefer injecting missing fallback keys directly into the guest bundle's underlying
        // mutable CFBundle info dictionary (`__NSDictionaryM`). This preserves Foundation's
        // native mutable dictionary identity (avoiding immutable `_SwiftDeferredNSDictionary`
        // crashes when Foundation/UIKit calls `setObject:forKey:` on `infoDictionary`) and
        // ensures C/CoreFoundation callers (`CFBundleGetInfoDictionary`) see the fallbacks too.
        if let mutableGuestInfo = rawGuestInfo as? NSMutableDictionary {
            var injectedKeys: [String] = []
            injectedKeys.reserveCapacity(fallbacks.count)
            for (key, value) in fallbacks {
                mutableGuestInfo.setObject(value, forKey: key as NSString)
                injectedKeys.append(key)
            }
            context.injectedGuestInfoDictionary = mutableGuestInfo
            context.injectedUsageDescriptionKeys = injectedKeys
        } else {
            // Defensive fallback if an OS version ever returns an immutable NSDictionary:
            // build a real Objective-C NSMutableDictionary so `setObject:forKey:` still works.
            let merged = (rawGuestInfo?.mutableCopy() as? NSMutableDictionary) ?? NSMutableDictionary()
            for (key, value) in fallbacks {
                merged.setObject(value, forKey: key as NSString)
            }
            context.mergedGuestInfoDictionary = merged
        }
    }
}

// MARK: - Swizzled Foundation Extensions

private extension Bundle {
    @objc dynamic class func sc_guestMainBundle() -> Bundle {
        if let context = ContainerRuntimeHooks.activeContext {
            return context.guestBundle
        }
        return sc_guestMainBundle()
    }

    @objc dynamic func sc_guestBundleIdentifier() -> NSString? {
        if let context = ContainerRuntimeHooks.activeContext,
           context.app.configuration.spoofBundleIdentifier,
           self === context.guestBundle {
            return context.app.bundleIdentifier as NSString
        }
        return sc_guestBundleIdentifier()
    }

    @objc dynamic func sc_guestObject(forInfoDictionaryKey key: NSString) -> AnyObject? {
        if let existing = sc_guestObject(forInfoDictionaryKey: key) {
            return existing
        }
        if key.hasSuffix("UsageDescription"),
           let context = ContainerRuntimeHooks.activeContext,
           self === context.guestBundle {
            return context.fallbackUsageDescriptions[key as String]
        }
        return nil
    }

    /// Returns Objective-C `NSDictionary?` directly (never Swift `[String: Any]?`) so Foundation's
    /// underlying mutable `__NSDictionaryM` is never bridged to an immutable
    /// `_SwiftDeferredNSDictionary<String, Any>` for either the guest bundle or system bundles.
    @objc dynamic func sc_guestInfoDictionary() -> NSDictionary? {
        if let context = ContainerRuntimeHooks.activeContext,
           self === context.guestBundle,
           let merged = context.mergedGuestInfoDictionary {
            return merged
        }
        return sc_guestInfoDictionary()
    }
}

private extension FileManager {
    @objc dynamic func sc_urls(
        for directory: FileManager.SearchPathDirectory,
        in domainMask: FileManager.SearchPathDomainMask
    ) -> NSArray {
        if let redirected = ContainerRuntimeHooks.redirectedDirectoryURL(for: directory, domainMask: domainMask) {
            return NSArray(object: redirected as NSURL)
        }
        return sc_urls(for: directory, in: domainMask)
    }

    @objc dynamic func sc_url(
        for directory: FileManager.SearchPathDirectory,
        in domainMask: FileManager.SearchPathDomainMask,
        appropriateFor url: URL?,
        create shouldCreate: Bool
    ) throws -> URL {
        if let redirected = ContainerRuntimeHooks.redirectedDirectoryURL(for: directory, domainMask: domainMask) {
            if shouldCreate {
                try createDirectory(at: redirected, withIntermediateDirectories: true)
            }
            return redirected
        }
        return try sc_url(for: directory, in: domainMask, appropriateFor: url, create: shouldCreate)
    }

    @objc dynamic func sc_containerURL(
        forSecurityApplicationGroupIdentifier groupIdentifier: String
    ) -> URL? {
        guard let context = ContainerRuntimeHooks.activeContext,
              context.app.configuration.dataIsolationMode == .strictContainer else {
            return sc_containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
        }

        let trimmed = groupIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if let existing = context.appGroupDirectories[trimmed] {
            return existing
        }
        return try? ContainerStorage.ensureAppGroupSandbox(groupIdentifier: trimmed, fileManager: self)
    }
}

private extension UserDefaults {
    @objc dynamic class func sc_guestStandardDefaults() -> UserDefaults {
        if let context = ContainerRuntimeHooks.activeContext,
           context.app.configuration.dataIsolationMode == .strictContainer,
           let guestDefaults = context.isolatedUserDefaults {
            return guestDefaults
        }
        return sc_guestStandardDefaults()
    }
}

private extension ProcessInfo {
    @objc dynamic func sc_guestEnvironment() -> NSDictionary {
        let orig = sc_guestEnvironment()
        guard let context = ContainerRuntimeHooks.activeContext else {
            return orig
        }
        let env = (orig.mutableCopy() as? NSMutableDictionary) ?? NSMutableDictionary(dictionary: orig)
        if context.app.configuration.dataIsolationMode == .strictContainer {
            let guestHome = context.guestDataRootURL.path as NSString
            env.setObject(guestHome, forKey: "HOME" as NSString)
            env.setObject(guestHome, forKey: "CFFIXED_USER_HOME" as NSString)
        }
        env.setObject(context.app.bundleIdentifier as NSString, forKey: "SIDECOVE_GUEST_BUNDLE_ID" as NSString)
        env.setObject(context.profile.id.uuidString as NSString, forKey: "SIDECOVE_DATA_PROFILE_ID" as NSString)
        for (key, value) in context.app.configuration.customEnvironment {
            env.setObject(value as NSString, forKey: key as NSString)
        }
        return env
    }

    @objc dynamic func sc_guestArguments() -> NSArray {
        let orig = sc_guestArguments()
        guard let context = ContainerRuntimeHooks.activeContext else {
            return orig
        }
        let guestExecPath = context.guestExecutableURL.path as NSString
        if orig.count == 0 {
            return NSArray(object: guestExecPath)
        }
        let args = (orig.mutableCopy() as? NSMutableArray) ?? NSMutableArray(array: orig as [AnyObject])
        args.replaceObject(at: 0, with: guestExecPath)
        return args
    }
}
