import Foundation
import IDevice

private final class DDIMountProgressBox {
    let handler: (Double) -> Void
    init(_ handler: @escaping (Double) -> Void) {
        self.handler = handler
    }
}

private func ddiPersonalizedProgressTrampoline(
    _ progress: Int,
    _ total: Int,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let box = Unmanaged<DDIMountProgressBox>.fromOpaque(context).takeUnretainedValue()
    let fraction = total > 0 ? min(max(Double(progress) / Double(total), 0), 1) : 0
    box.handler(fraction)
}

/// Manages Developer Disk Image (DDI) status checks, downloads from `doronz88/DeveloperDiskImage`,
/// Cryptex1 DDI mounting (iOS 26.4+), and Personalized DDI mounting (iOS 17.0–26.3).
public enum DDIManager {
    private static let rawGitHubBaseURL = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages"

    /// Queries the target device's `ProductType` and `ProductVersion` via `lockdownd_connect_rsd`
    /// to pick the exact DDI variant (Cryptex on iOS/tvOS ≥ 26.4, Personalized on < 26.4).
    public static func resolveTargetVariant(over tunnel: RSDTunnelSession) -> DDIImageVariant {
        var lockdown: OpaquePointer?
        guard lockdownd_connect_rsd(tunnel.adapter, tunnel.handshake, &lockdown) == nil,
              let lockdown else {
            return .currentLocalOS
        }
        defer { lockdownd_client_free(lockdown) }

        let productType = fetchLockdownString(client: lockdown, key: "ProductType")
        if let versionStr = fetchLockdownString(client: lockdown, key: "ProductVersion"),
           let (major, minor) = parseOSVersion(versionStr) {
            return DDIImageVariant.resolve(productType: productType, majorVersion: major, minorVersion: minor)
        }
        return .currentLocalOS
    }

    /// Checks whether a Developer Disk Image is currently mounted on the device.
    public static func checkMountStatus(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        resolvedPort: UInt16? = nil
    ) throws -> (isMounted: Bool, variant: DDIImageVariant) {
        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration,
            resolvedPort: resolvedPort
        )
        defer { tunnel.close() }

        let variant = resolveTargetVariant(over: tunnel)
        let mounted = try isMounted(over: tunnel, method: variant.method)
        return (mounted, variant)
    }

    /// Checks mount state over an existing RSD tunnel.
    public static func isMounted(over tunnel: RSDTunnelSession, method: DDIMountMethod) throws -> Bool {
        if method == .personalized {
            return try isPersonalizedDDIMounted(over: tunnel)
        }

        // iOS 26.4+ Cryptex DDI check with fallback to image_mounter.
        var installed: UnsafeMutablePointer<InstalledCryptexC>?
        let cryptexErr = cryptexd_installed_ddi(tunnel.adapter, tunnel.handshake, &installed)
        defer { cryptexd_free_installed_cryptex(installed) }

        if cryptexErr == nil, installed != nil {
            return true
        }

        let cryptexFailure = cryptexErr.map {
            IdeviceFFIUtil.consumeError($0, fallback: "Failed to query cryptexd DDI status")
        }

        do {
            return try isPersonalizedDDIMounted(over: tunnel)
        } catch {
            // If cryptexd succeeded with nil `installed`, no DDI is mounted.
            if cryptexFailure == nil {
                return false
            }
            // Error codes 14/29 indicate unmounted / not installed in idevice's image mounter.
            if let failure = cryptexFailure, failure.code == 14 || failure.code == 29 {
                return false
            }
            throw JITError.ddiMountFailed(cryptexFailure?.message ?? error.localizedDescription)
        }
    }

    /// Ensures the right Developer Disk Image is downloaded and mounted on the target device.
    /// Synchronous and blocking — call from a dedicated serial background queue.
    @discardableResult
    public static func ensureMounted(
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        cachePaths: DDICachePaths,
        resolvedPort: UInt16? = nil,
        onStage: ((JITExecutionStage) -> Void)? = nil
    ) throws -> DDIImageVariant {
        let port = resolvedPort ?? RemotePairingPortResolver.resolvePort(for: configuration)

        // 1. Check current mount state first (DDI persists across the entire boot)
        onStage?(.checkingDDI)
        let checkResult = try checkMountStatus(
            pairingSource: pairingSource,
            configuration: configuration,
            resolvedPort: port
        )
        if checkResult.isMounted {
            return checkResult.variant
        }

        let variant = checkResult.variant

        // 2. Download missing DDI payload files into cache if needed
        if !cachePaths.allFilesUsable(for: variant) {
            try downloadAssetsSynchronously(
                for: variant,
                cachePaths: cachePaths,
                onProgress: { progress, detail in
                    onStage?(.downloadingDDI(progress: progress, detail: detail))
                }
            )
        }

        // 3. Mount via cryptexd (≥ 26.4) or personalized image_mounter (< 26.4)
        onStage?(.mountingDDI(progress: 0, detail: "Mounting \(variant.method.displayName)…"))
        let assetDirectory = cachePaths.directory(for: variant)
        switch variant.method {
        case .cryptex:
            try installCryptexDDI(
                from: assetDirectory,
                pairingSource: pairingSource,
                configuration: configuration,
                resolvedPort: port,
                onProgress: { fraction in
                    onStage?(.mountingDDI(
                        progress: fraction,
                        detail: fraction >= 1
                            ? "Cryptex DDI mounted."
                            : "Installing Cryptex DDI…"
                    ))
                }
            )
        case .personalized:
            try mountPersonalizedDDI(
                from: assetDirectory,
                pairingSource: pairingSource,
                configuration: configuration,
                resolvedPort: port,
                onProgress: { fraction in
                    onStage?(.mountingDDI(
                        progress: fraction,
                        detail: "Mounting Personalized DDI (\(Int((fraction * 100).rounded()))%)…"
                    ))
                }
            )
        }

        // 4. Verify mount succeeded
        let verify = try checkMountStatus(
            pairingSource: pairingSource,
            configuration: configuration,
            resolvedPort: port
        )
        guard verify.isMounted else {
            throw JITError.ddiMountFailed("Mount completed without error, but the Developer Disk Image was not reported as mounted.")
        }

        return variant
    }

    /// Removes all cached DDI payloads under `cachePaths`.
    public static func resetCache(at cachePaths: DDICachePaths) throws {
        try cachePaths.removeAllCachedFiles()
    }

    // MARK: - Cryptex1 Mount (iOS / tvOS 26.4+)

    private static func installCryptexDDI(
        from directory: URL,
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        resolvedPort: UInt16,
        onProgress: (Double) -> Void
    ) throws {
        onProgress(0.05)

        var assets: OpaquePointer?
        if let err = directory.path.withCString({ cryptex1_assets_load($0, &assets) }) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to load Cryptex1 DDI assets").message
            throw JITError.ddiFilesMissing(detail)
        }
        guard let loadedAssets = assets else {
            throw JITError.ddiFilesMissing("Cryptex1 DDI assets could not be loaded from \(directory.lastPathComponent).")
        }
        defer { cryptex1_assets_free(loadedAssets) }

        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration,
            resolvedPort: resolvedPort
        )
        defer { tunnel.close() }

        onProgress(0.25)

        if let err = cryptexd_install_ddi(tunnel.adapter, tunnel.handshake, loadedAssets, nil) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to install Cryptex DDI").message
            throw JITError.ddiMountFailed(detail)
        }

        onProgress(1.0)
    }

    // MARK: - Personalized Mount (iOS / tvOS 17.0–26.3)

    private static func isPersonalizedDDIMounted(over tunnel: RSDTunnelSession) throws -> Bool {
        var client: OpaquePointer?
        if let err = image_mounter_connect_rsd(tunnel.adapter, tunnel.handshake, &client) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to mobile_image_mounter").message
            throw JITError.ddiMountFailed(detail)
        }
        guard let mounter = client else {
            throw JITError.serviceUnavailable("mobile_image_mounter client was not created.")
        }
        defer { image_mounter_free(mounter) }

        var devices: UnsafeMutablePointer<plist_t?>?
        var count: Int = 0
        if let err = image_mounter_copy_devices(mounter, &devices, &count) {
            let info = IdeviceFFIUtil.consumeError(err, fallback: "Failed to query mounted images")
            if info.code == 14 || info.code == 29 {
                return false
            }
            throw JITError.ddiMountFailed(info.message)
        }
        if let devices {
            for index in 0..<count {
                plist_free(devices[index])
            }
            idevice_data_free(
                UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                UInt(count * MemoryLayout<plist_t?>.stride)
            )
        }
        return count > 0
    }

    private static func mountPersonalizedDDI(
        from directory: URL,
        pairingSource: JITPairingSource,
        configuration: JITEndpointConfiguration,
        resolvedPort: UInt16,
        onProgress: @escaping (Double) -> Void
    ) throws {
        let imageData = try readMappedFile(directory.appendingPathComponent("Image.dmg"), label: "Image.dmg")
        let trustcacheData = try readMappedFile(directory.appendingPathComponent("Image.dmg.trustcache"), label: "Image.dmg.trustcache")
        let manifestData = try readMappedFile(directory.appendingPathComponent("BuildManifest.plist"), label: "BuildManifest.plist")

        let tunnel = try RSDTunnelSession.open(
            pairingSource: pairingSource,
            configuration: configuration,
            resolvedPort: resolvedPort
        )
        defer { tunnel.close() }

        let uniqueChipID = try fetchUniqueChipID(over: tunnel)

        var client: OpaquePointer?
        if let err = image_mounter_connect_rsd(tunnel.adapter, tunnel.handshake, &client) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to mobile_image_mounter").message
            throw JITError.ddiMountFailed(detail)
        }
        guard let mounter = client else {
            throw JITError.serviceUnavailable("mobile_image_mounter client was not created.")
        }
        defer { image_mounter_free(mounter) }

        let progressBox = DDIMountProgressBox(onProgress)
        let context = Unmanaged.passUnretained(progressBox).toOpaque()

        let mountErr: UnsafeMutablePointer<IdeviceFfiError>? = imageData.withUnsafeBytes { imgBuf in
            trustcacheData.withUnsafeBytes { tcBuf in
                manifestData.withUnsafeBytes { mfBuf in
                    image_mounter_mount_personalized_with_callback_rsd(
                        mounter,
                        tunnel.adapter,
                        tunnel.handshake,
                        imgBuf.bindMemory(to: UInt8.self).baseAddress,
                        imageData.count,
                        tcBuf.bindMemory(to: UInt8.self).baseAddress,
                        trustcacheData.count,
                        mfBuf.bindMemory(to: UInt8.self).baseAddress,
                        manifestData.count,
                        nil,
                        uniqueChipID,
                        ddiPersonalizedProgressTrampoline,
                        context
                    )
                }
            }
        }
        withExtendedLifetime(progressBox) {}

        if let mountErr {
            let detail = IdeviceFFIUtil.consumeError(mountErr, fallback: "Failed to mount Personalized DDI").message
            throw JITError.ddiMountFailed(detail)
        }
    }

    // MARK: - Download & File Helpers

    private static func downloadAssetsSynchronously(
        for variant: DDIImageVariant,
        cachePaths: DDICachePaths,
        onProgress: (Double, String) -> Void
    ) throws {
        let fm = FileManager.default
        let destinationDir = cachePaths.directory(for: variant)
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let files = variant.requiredFilenames
        let total = Double(files.count)
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 30
        sessionConfig.timeoutIntervalForResource = 300
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        for (index, filename) in files.enumerated() {
            let destination = destinationDir.appendingPathComponent(filename)
            if fm.isReadableFile(atPath: destination.path),
               let attrs = try? fm.attributesOfItem(atPath: destination.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value > 0 {
                continue
            }

            guard let url = URL(string: "\(rawGitHubBaseURL)/\(variant.rawValue)/\(filename)") else {
                throw JITError.ddiDownloadFailed("Invalid DDI asset URL for \(filename).")
            }

            onProgress(Double(index) / total, "Downloading \(filename)…")
            try downloadSingleFile(session: session, from: url, to: destination)
            onProgress(Double(index + 1) / total, "Downloaded \(filename)")
        }
    }

    private static func downloadSingleFile(
        session: URLSession,
        from url: URL,
        to destination: URL
    ) throws {
        let semaphore = DispatchSemaphore(value: 0)
        final class DownloadOutcome: @unchecked Sendable {
            var error: Error?
        }
        let outcome = DownloadOutcome()

        let task = session.downloadTask(with: url) { tempURL, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome.error = JITError.ddiDownloadFailed(error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                outcome.error = JITError.ddiDownloadFailed("Invalid HTTP response for \(url.lastPathComponent).")
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                outcome.error = JITError.ddiDownloadFailed("HTTP \(http.statusCode) while downloading \(url.lastPathComponent).")
                return
            }
            guard let tempURL else {
                outcome.error = JITError.ddiDownloadFailed("Empty download for \(url.lastPathComponent).")
                return
            }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: tempURL, to: destination)
            } catch {
                outcome.error = JITError.ddiDownloadFailed(error.localizedDescription)
            }
        }
        task.resume()
        semaphore.wait()

        if let error = outcome.error {
            throw error
        }
    }

    private static func readMappedFile(_ url: URL, label: String) throws -> Data {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw JITError.ddiFilesMissing("\(label) not found.")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty else {
            throw JITError.ddiFilesMissing("\(label) is empty.")
        }
        return data
    }

    private static func fetchLockdownString(client: OpaquePointer, key: String) -> String? {
        var node: plist_t?
        let err = key.withCString { lockdownd_get_value(client, $0, nil, &node) }
        if let err {
            idevice_error_free(err)
            return nil
        }
        guard let node else { return nil }
        defer { plist_free(node) }
        return IdeviceFFIUtil.decodeString(node)
    }

    private static func fetchUniqueChipID(over tunnel: RSDTunnelSession) throws -> UInt64 {
        var client: OpaquePointer?
        if let err = lockdownd_connect_rsd(tunnel.adapter, tunnel.handshake, &client) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to connect to lockdownd").message
            throw JITError.ddiMountFailed(detail)
        }
        guard let lockdown = client else {
            throw JITError.serviceUnavailable("lockdownd client was not created.")
        }
        defer { lockdownd_client_free(lockdown) }

        var node: plist_t?
        if let err = "UniqueChipID".withCString({ lockdownd_get_value(lockdown, $0, nil, &node) }) {
            let detail = IdeviceFFIUtil.consumeError(err, fallback: "Failed to query UniqueChipID").message
            throw JITError.ddiMountFailed(detail)
        }
        guard let node else {
            throw JITError.ddiMountFailed("lockdownd did not return UniqueChipID.")
        }
        defer { plist_free(node) }

        guard let ecid = IdeviceFFIUtil.decodeUInt64(node), ecid != 0 else {
            throw JITError.ddiMountFailed("Could not decode device UniqueChipID.")
        }
        return ecid
    }

    private static func parseOSVersion(_ version: String) -> (Int, Int)? {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard let major = parts.first else { return nil }
        let minor = parts.count > 1 ? parts[1] : 0
        return (major, minor)
    }
}
