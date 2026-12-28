//
//  AppleAuthEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import AppleAuth
import CommonCrypto
import CryptoKit
import Foundation
import Security

enum SideCoveAuthError: LocalizedError {
    case invalidServerURL(String)
    case anisetteRequestFailed(String)
    case anisetteProvisioningFailed(String)
    case environmentMismatch(code: Int, detail: String)
    case invalidCredentials(String)
    case gsaProtocolError(String)
    case twoFactorVerificationFailed(String)
    case developerPortalError(String)
    case sessionExpired(String)
    case cryptoError(String)
    case cancelled

    var isEnvironmentMismatch: Bool {
        if case .environmentMismatch = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidServerURL(let url):
            "Invalid Anisette server URL: \(url)"
        case .anisetteRequestFailed(let detail):
            "Anisette server error: \(detail)"
        case .anisetteProvisioningFailed(let detail):
            "Anisette device provisioning failed: \(detail)"
        case .environmentMismatch(let code, let detail):
            "\(detail) (Error \(code))"
        case .invalidCredentials(let detail):
            detail
        case .gsaProtocolError(let detail):
            "Apple authentication failed: \(detail)"
        case .twoFactorVerificationFailed(let detail):
            "Two-factor verification failed: \(detail)"
        case .developerPortalError(let detail):
            "Apple Developer Portal error: \(detail)"
        case .sessionExpired(let detail):
            detail
        case .cryptoError(let detail):
            "Cryptographic error: \(detail)"
        case .cancelled:
            "Sign-in was cancelled."
        }
    }

    static func fromNativeError(_ error: Error) -> SideCoveAuthError {
        if error is CancellationError {
            return .cancelled
        }
        if let existing = error as? SideCoveAuthError {
            return existing
        }
        if let nativeError = error as? AppleAuth.AppleAuthError {
            let message = nativeError.message
            if message.localizedCaseInsensitiveContains("cancel") {
                return .cancelled
            }
            if message.contains("-29004") {
                return .environmentMismatch(
                    code: -29004,
                    detail: "Apple rejected the Anisette environment. Reset On-Device ADI in Anisette Settings and try again."
                )
            }
            if message.contains("-22410") {
                return .environmentMismatch(
                    code: -22410,
                    detail: "Anisette provisioning state expired. Reset On-Device ADI in Anisette Settings and try again."
                )
            }
            if message.contains("-80045") || message.contains("-80046") {
                let code = message.contains("-80046") ? -80046 : -80045
                return .environmentMismatch(
                    code: code,
                    detail: "Apple rejected the ADI machine identity (\(code)). Reset On-Device ADI in Anisette Settings and try again."
                )
            }
            if message.contains("-22411") {
                return .sessionExpired(
                    "Apple rejected the session (-22411). Sign in again in Settings → Apple IDs, or ensure this Apple ID has signed into iCloud on an Apple device."
                )
            }
            if message.contains("-22406") || message.contains("-20101") {
                return .invalidCredentials(message)
            }
            if message.localizedCaseInsensitiveContains("verification")
                || message.localizedCaseInsensitiveContains("two-factor")
                || message.localizedCaseInsensitiveContains("security code") {
                return .twoFactorVerificationFailed(message)
            }
            return .gsaProtocolError(message)
        }
        return .gsaProtocolError(error.localizedDescription)
    }
}

// MARK: - Native On-Device Anisette & Auth Provider (`apple-auth` C++20 Mac ADI)

struct RefreshedDeveloperHeaders: Sendable {
    let developerHeaders: [String: String]
    let developerToken: String
    let expiresAtMs: Int64
    let usedCachedSession: Bool
}

struct NativeSignInResult: Sendable {
    let accountSessionPlist: Data
    let adsid: String
    let passwordEquivalentToken: String
    let developerToken: String
    let developerTokenExpiresAtMs: Int64
    let developerHeaders: [String: String]
    let firstName: String?
    let lastName: String?
}

actor NativeAppleAuthProvider {
    static let shared = NativeAppleAuthProvider()

    /// The native C++20 Mac ADI `apple-auth` XCFramework is compiled and linked into this target.
    nonisolated static var isAvailable: Bool { true }

    private static let keychainService = "com.bertonicsoftwares.SideCove.signing"
    private static let deviceEncryptionKeyAccount = "apple-auth-device-key-v1"
    private static let nativeModel = "MacBookPro18,3"
    private static let nativeMacOSVersion = "15.3.1"
    private static let nativeMacOSBuild = "24D70"
    private static let nativeUserAgent = "akd/1.0 CFNetwork/1568.300.101 Darwin/24.3.0"
    private static let nativeClientInfo = "<MacBookPro18,3> <Mac OS X;15.3.1;24D70> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"

    private let deviceDirectory: URL
    private var cachedDevice: AppleAuth.Device?

    init(directory: URL? = nil) {
        if let directory {
            self.deviceDirectory = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.deviceDirectory = appSupport
                .appendingPathComponent("SideCove", isDirectory: true)
                .appendingPathComponent("AppleAuthDevice", isDirectory: true)
        }
    }

    func deviceSummary(provisionedAt: Date?) -> NativeDeviceSummary? {
        guard let device = try? getOrCreateDevice() else { return nil }
        let info = device.info
        let isProvisioned = provisionedAt != nil || hasProvisioningArtifacts()
        return NativeDeviceSummary(
            platform: info.platform,
            model: info.model,
            osVersion: info.osVersion,
            osBuild: info.osBuild,
            serialNumber: info.serialNumber,
            isProvisioned: isProvisioned,
            provisionedAt: provisionedAt
        )
    }

    func provision() async throws -> NativeDeviceSummary {
        do {
            let device = try getOrCreateDevice()
            try await device.provision()
            let now = Date()
            let info = device.info
            return NativeDeviceSummary(
                platform: info.platform,
                model: info.model,
                osVersion: info.osVersion,
                osBuild: info.osBuild,
                serialNumber: info.serialNumber,
                isProvisioned: true,
                provisionedAt: now
            )
        } catch {
            throw SideCoveAuthError.fromNativeError(error)
        }
    }

    func fetchAnisetteData() async throws -> AnisetteData {
        do {
            let device = try getOrCreateDevice()
            let headers = try await device.headers()
            return try Self.parseAnisetteData(from: headers)
        } catch {
            throw SideCoveAuthError.fromNativeError(error)
        }
    }

    func signIn(
        appleID: String,
        password: String,
        selectPhone: @escaping @Sendable ([TwoFactorPhoneOption]) async throws -> Int64,
        requestCode: @escaping @Sendable () async throws -> String
    ) async throws -> NativeSignInResult {
        do {
            let device = try getOrCreateDevice()
            let verification = Verification(
                method: .automatic,
                recoverSMSDelivery: true,
                selectPhone: { phones in
                    let options = phones.map {
                        TwoFactorPhoneOption(
                            id: $0.id,
                            displayNumber: $0.displayNumber,
                            allowsTrustedDevice: $0.allowsTrustedDevice ?? false
                        )
                    }
                    return try await selectPhone(options)
                },
                code: {
                    let raw = try await requestCode()
                    return raw.filter(\.isNumber)
                }
            )

            let accountSession = try await device.login(
                email: appleID.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password,
                verification: verification
            )

            let devSession = try await device.developerSession(account: accountSession)
            let devHeaders = try await device.developerHeaders(session: devSession)
            let (firstName, lastName) = Self.extractNameFields(from: accountSession.plist)

            return NativeSignInResult(
                accountSessionPlist: accountSession.plist,
                adsid: accountSession.accountID,
                passwordEquivalentToken: accountSession.passwordEquivalentToken,
                developerToken: devSession.token,
                developerTokenExpiresAtMs: devSession.expiresAtMilliseconds,
                developerHeaders: devHeaders,
                firstName: firstName,
                lastName: lastName
            )
        } catch {
            throw SideCoveAuthError.fromNativeError(error)
        }
    }

    func freshDeveloperHeaders(
        accountPlist: Data,
        cachedAccountID: String? = nil,
        cachedDeveloperToken: String? = nil,
        cachedExpiresAtMs: Int64? = nil,
        forceRefreshSession: Bool = false
    ) async throws -> RefreshedDeveloperHeaders {
        do {
            let device = try getOrCreateDevice()

            // Reuse the saved DeveloperSession whenever it is still valid.
            // `device.developerHeaders(session:)` generates fresh local Anisette OTP headers
            // without calling GSA `o = "apptokens"`, which Apple rejects with `-22411` once
            // the short-lived login cookie inside `accountPlist` expires.
            if !forceRefreshSession,
               let adsid = cachedAccountID, !adsid.isEmpty,
               let token = cachedDeveloperToken, !token.isEmpty {
                let expMs = max(0, cachedExpiresAtMs ?? 0)
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let safetyMarginMs: Int64 = 120_000
                let isUsable = (expMs == 0) || (expMs > nowMs + safetyMarginMs)

                if isUsable,
                   let cachedSession = Self.makeDeveloperSession(
                       accountID: adsid,
                       token: token,
                       expiresAtMilliseconds: expMs
                   ),
                   let devHeaders = try? await device.developerHeaders(session: cachedSession) {
                    return RefreshedDeveloperHeaders(
                        developerHeaders: devHeaders,
                        developerToken: cachedSession.token,
                        expiresAtMs: cachedSession.expiresAtMilliseconds,
                        usedCachedSession: true
                    )
                }
            }

            let accountSession: AccountSession
            if let fromPlist = try? AccountSession(plist: accountPlist) {
                accountSession = fromPlist
            } else if let stored = try? await device.loadSession() {
                accountSession = stored
            } else {
                throw SideCoveAuthError.sessionExpired(
                    "Saved Apple ID session could not be loaded. Open Settings → Apple IDs and sign in again."
                )
            }

            let devSession = try await device.developerSession(account: accountSession)
            let devHeaders = try await device.developerHeaders(session: devSession)
            return RefreshedDeveloperHeaders(
                developerHeaders: devHeaders,
                developerToken: devSession.token,
                expiresAtMs: devSession.expiresAtMilliseconds,
                usedCachedSession: false
            )
        } catch let nativeError as AppleAuth.AppleAuthError where nativeError.message.contains("-22411") {
            throw SideCoveAuthError.sessionExpired(
                "Your Apple ID session has expired (-22411). Open Settings → Apple IDs and sign in again to continue signing."
            )
        } catch {
            throw SideCoveAuthError.fromNativeError(error)
        }
    }

    private static func makeDeveloperSession(
        accountID: String,
        token: String,
        expiresAtMilliseconds: Int64
    ) -> DeveloperSession? {
        struct Payload: Encodable {
            let account_id: String
            let token: String
            let expires_at_ms: Int64
        }
        guard let encoded = try? JSONEncoder().encode(
            Payload(
                account_id: accountID,
                token: token,
                expires_at_ms: max(0, expiresAtMilliseconds)
            )
        ) else {
            return nil
        }
        return try? DeveloperSession.deserialize(encoded)
    }

    func resetDevice() async throws {
        if let device = cachedDevice {
            try? await device.close()
            cachedDevice = nil
        }
        if FileManager.default.fileExists(atPath: deviceDirectory.path) {
            try FileManager.default.removeItem(at: deviceDirectory)
        }
    }

    // MARK: - Private Native Helpers

    private func getOrCreateDevice() throws -> AppleAuth.Device {
        if let cachedDevice {
            return cachedDevice
        }
        try FileManager.default.createDirectory(at: deviceDirectory, withIntermediateDirectories: true)
        let key = try loadOrCreateEncryptionKey()
        let identityPath = deviceDirectory.appendingPathComponent("identity.json").path
        let device: AppleAuth.Device
        if FileManager.default.fileExists(atPath: identityPath) {
            device = try AppleAuth.Device.open(
                directory: deviceDirectory,
                model: Self.nativeModel,
                macOSVersion: Self.nativeMacOSVersion,
                macOSBuild: Self.nativeMacOSBuild,
                userAgent: Self.nativeUserAgent,
                clientInfo: Self.nativeClientInfo,
                encryptionKey: key
            )
        } else {
            device = try AppleAuth.Device(
                directory: deviceDirectory,
                platform: .mac,
                model: Self.nativeModel,
                macOSVersion: Self.nativeMacOSVersion,
                macOSBuild: Self.nativeMacOSBuild,
                userAgent: Self.nativeUserAgent,
                clientInfo: Self.nativeClientInfo,
                encryptionKey: key
            )
        }
        cachedDevice = device
        return device
    }

    private func hasProvisioningArtifacts() -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: deviceDirectory.path) else {
            return false
        }
        return items.contains { name in
            let lower = name.lowercased()
            return lower.contains("adi") || lower.hasSuffix(".pb") || lower.contains("provisioning")
        }
    }

    private func loadOrCreateEncryptionKey() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.deviceEncryptionKeyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           data.count == 32 {
            return data
        }

        let newKey = try SessionCrypto.generateKey()
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.deviceEncryptionKeyAccount
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        var addQuery = deleteQuery
        addQuery[kSecValueData as String] = newKey
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
        return newKey
    }

    private static func extractNameFields(from plistData: Data) -> (String?, String?) {
        guard let dict = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            return (nil, nil)
        }
        let first = (dict["fn"] as? String) ?? (dict["firstName"] as? String)
        let last = (dict["ln"] as? String) ?? (dict["lastName"] as? String)
        return (first, last)
    }

    private static func parseAnisetteData(from headers: [String: String]) throws -> AnisetteData {
        func header(_ name: String) -> String? {
            if let exact = headers[name] { return exact }
            return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        guard let machineID = header("X-Apple-I-MD-M"),
              let otp = header("X-Apple-I-MD"),
              let localUserID = header("X-Apple-I-MD-LU"),
              let deviceID = header("X-Mme-Device-Id")
        else {
            throw SideCoveAuthError.anisetteRequestFailed("On-device Anisette headers were incomplete.")
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        let rawClientInfo = header("X-MMe-Client-Info")
            ?? "<MacBookPro18,3> <Mac OS X;15.3.1;24D70> <com.apple.AuthKit/1 (com.apple.dt.Xcode/23503)>"
        let normalizedClientInfo = rawClientInfo.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")

        return AnisetteData(
            machineID: machineID,
            oneTimePassword: otp,
            localUserID: localUserID,
            routingInfo: header("X-Apple-I-MD-RINFO") ?? "33883392",
            deviceUniqueIdentifier: deviceID,
            clientInfo: normalizedClientInfo,
            userAgent: header("User-Agent") ?? "akd/1.0 CFNetwork/1568.300.101 Darwin/24.3.0",
            timestamp: header("X-Apple-I-Client-Time") ?? formatter.string(from: Date()),
            timeZone: header("X-Apple-I-TimeZone") ?? (TimeZone.current.abbreviation() ?? "UTC"),
            locale: header("X-Apple-I-Locale")
                ?? header("X-Apple-Locale")
                ?? Locale.current.identifier.replacingOccurrences(of: "-", with: "_"),
            serialNumber: header("X-Apple-I-SRL-NO") ?? "0"
        )
    }
}

// MARK: - Remote Anisette v3 Client

nonisolated struct RemoteAnisetteV3Client {
    private static let gsaLookupURL = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!

    private struct ClientInfoResponse: Decodable {
        let clientInfo: String?
        let userAgent: String?

        enum CodingKeys: String, CodingKey {
            case clientInfoSnake = "client_info"
            case userAgentSnake = "user_agent"
            case clientInfoHeader = "X-MMe-Client-Info"
            case userAgentHeader = "User-Agent"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            clientInfo = (try? container.decodeIfPresent(String.self, forKey: .clientInfoSnake))
                ?? (try? container.decodeIfPresent(String.self, forKey: .clientInfoHeader))
            userAgent = (try? container.decodeIfPresent(String.self, forKey: .userAgentSnake))
                ?? (try? container.decodeIfPresent(String.self, forKey: .userAgentHeader))
        }
    }

    private struct ProvisioningMessage: Decodable {
        let result: String
        let cpim: String?
        let adi_pb: String?
        let message: String?
    }

    private struct FlexibleString: Decodable {
        let value: String

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                value = str
            } else if let intVal = try? container.decode(Int64.self) {
                value = String(intVal)
            } else if let uintVal = try? container.decode(UInt64.self) {
                value = String(uintVal)
            } else {
                throw DecodingError.typeMismatch(
                    String.self,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected String or integer")
                )
            }
        }
    }

    private struct GetHeadersResponse: Decodable {
        let result: String?
        let message: String?
        let machineID: String?
        let oneTimePassword: String?
        let routingInfo: FlexibleString?
        let serialNumber: String?

        enum CodingKeys: String, CodingKey {
            case result
            case message
            case machineID = "X-Apple-I-MD-M"
            case oneTimePassword = "X-Apple-I-MD"
            case routingInfo = "X-Apple-I-MD-RINFO"
            case serialNumber = "X-Apple-I-SRL-NO"
        }
    }

    static func normalizeServerURL(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Derives a consistent Anisette v3 identity from 16 raw seed bytes:
    /// - `deviceID`: lowercase hyphenated UUID formatted directly from the 16 seed bytes.
    /// - `localUserID`: 64-character lowercase hex SHA-256 of the raw 16 seed bytes.
    static func deriveIdentity(from identifierBytes: Data) -> (identifierBase64: String, deviceID: String, localUserID: String) {
        let bytes = Array(identifierBytes.prefix(16))
        let padded = bytes.count == 16 ? bytes : (bytes + Array(repeating: UInt8(0), count: 16 - bytes.count))
        let uuid = UUID(uuid: (
            padded[0], padded[1], padded[2], padded[3],
            padded[4], padded[5], padded[6], padded[7],
            padded[8], padded[9], padded[10], padded[11],
            padded[12], padded[13], padded[14], padded[15]
        ))
        let deviceID = uuid.uuidString.lowercased()
        let digest = SHA256.hash(data: identifierBytes)
        let localUserID = digest.map { String(format: "%02x", $0) }.joined()
        return (identifierBytes.base64EncodedString(), deviceID, localUserID)
    }

    static func fetchAnisetteData(
        serverURLString: String,
        cachedState: AnisetteProvisioningState?,
        forceReprovision: Bool = false
    ) async throws -> (data: AnisetteData, updatedState: AnisetteProvisioningState?) {
        let normalizedBase = normalizeServerURL(serverURLString)
        guard let baseURL = URL(string: normalizedBase),
              let scheme = baseURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http"
        else {
            throw SideCoveAuthError.invalidServerURL(serverURLString)
        }

        let clientInfoPayload = try await fetchClientInfo(baseURL: baseURL)
        let clientInfo = normalizeClientInfo(clientInfoPayload.clientInfo)
        let userAgent = clientInfoPayload.userAgent

        // Re-provision if forced, server URL changed, client_info changed, or cached state came from legacy format
        // (legacy states lacked clientInfo or used uppercase deviceID / base64 X-Apple-I-MD-LU).
        let cachedIsCompatible: Bool
        if !forceReprovision,
           let cachedState,
           cachedState.serverURL.caseInsensitiveCompare(normalizedBase) == .orderedSame,
           let cachedClientInfo = cachedState.clientInfo,
           cachedClientInfo == clientInfo,
           cachedState.deviceID == cachedState.deviceID.lowercased(),
           let rawSeed = Data(base64Encoded: cachedState.identifierBase64),
           rawSeed.count == 16 {
            cachedIsCompatible = true
        } else {
            cachedIsCompatible = false
        }

        var state: AnisetteProvisioningState
        var updatedState: AnisetteProvisioningState?
        if cachedIsCompatible, let cachedState {
            state = cachedState
        } else {
            state = try await provisionDevice(
                baseURL: baseURL,
                normalizedBase: normalizedBase,
                clientInfo: clientInfo,
                userAgent: userAgent
            )
            updatedState = state
        }

        do {
            let headers = try await requestHeaders(
                baseURL: baseURL,
                state: state,
                clientInfo: clientInfo,
                userAgent: userAgent
            )
            return (headers, updatedState)
        } catch {
            // Re-provision once if server reports stale/invalid adi_pb state.
            state = try await provisionDevice(
                baseURL: baseURL,
                normalizedBase: normalizedBase,
                clientInfo: clientInfo,
                userAgent: userAgent
            )
            let headers = try await requestHeaders(
                baseURL: baseURL,
                state: state,
                clientInfo: clientInfo,
                userAgent: userAgent
            )
            return (headers, state)
        }
    }

    /// Ensures `X-MMe-Client-Info` uses `Mac OS X;` rather than `macOS;` to avoid GSA HTTP 503 rejections,
    /// while leaving Windows or other non-macOS ADI client strings untouched.
    private static func normalizeClientInfo(_ raw: String) -> String {
        raw.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
    }

    private static func makeFreshSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }

    private static func currentClientMetadata() -> (timestamp: String, locale: String, timeZone: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: Date())
        let locale = Locale.current.identifier.replacingOccurrences(of: "-", with: "_")
        let timeZone = TimeZone.current.abbreviation() ?? "UTC"
        return (timestamp, locale, timeZone)
    }

    private static func fetchClientInfo(baseURL: URL) async throws -> (clientInfo: String, userAgent: String) {
        let url = baseURL.appendingPathComponent("v3/client_info")
        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("close", forHTTPHeaderField: "Connection")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SideCoveAuthError.anisetteRequestFailed(
                "Could not reach \(url.host ?? "Anisette server")/v3/client_info: \(error.localizedDescription)"
            )
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SideCoveAuthError.anisetteRequestFailed(
                "\(url.host ?? "Anisette server") returned HTTP \(http.statusCode) for /v3/client_info. Ensure it is an Anisette v3 server."
            )
        }

        guard let decoded = try? JSONDecoder().decode(ClientInfoResponse.self, from: data),
              let clientInfo = decoded.clientInfo, !clientInfo.isEmpty,
              let userAgent = decoded.userAgent, !userAgent.isEmpty
        else {
            throw SideCoveAuthError.anisetteRequestFailed(
                "\(url.host ?? "Anisette server") did not return valid client_info/user_agent JSON."
            )
        }
        return (clientInfo, userAgent)
    }

    private static func provisionDevice(
        baseURL: URL,
        normalizedBase: String,
        clientInfo: String,
        userAgent: String
    ) async throws -> AnisetteProvisioningState {
        let (startURL, finishURL) = try await fetchProvisioningURLs(
            clientInfo: clientInfo,
            userAgent: userAgent
        )

        var components = URLComponents(url: baseURL.appendingPathComponent("v3/provisioning_session"), resolvingAgainstBaseURL: false)
        components?.scheme = (baseURL.scheme?.lowercased() == "http") ? "ws" : "wss"
        guard let wsURL = components?.url else {
            throw SideCoveAuthError.invalidServerURL(normalizedBase)
        }

        var identifierBytes = Data(count: 16)
        _ = identifierBytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 16, ptr.baseAddress!)
        }
        let identity = deriveIdentity(from: identifierBytes)

        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        let wsTask = session.webSocketTask(with: wsURL)
        wsTask.resume()

        var routingInfo = "50660608"

        while true {
            let wsMessage = try await wsTask.receive()
            let messageData: Data
            switch wsMessage {
            case .string(let text):
                messageData = Data(text.utf8)
            case .data(let data):
                messageData = data
            @unknown default:
                throw SideCoveAuthError.anisetteProvisioningFailed("Unexpected WebSocket frame from Anisette server.")
            }

            let decoded: ProvisioningMessage
            do {
                decoded = try JSONDecoder().decode(ProvisioningMessage.self, from: messageData)
            } catch {
                throw SideCoveAuthError.anisetteProvisioningFailed("Invalid JSON response from Anisette server.")
            }

            switch decoded.result {
            case "GiveIdentifier":
                try await sendJSON(["identifier": identity.identifierBase64], over: wsTask)

            case "GiveStartProvisioningData":
                let spim = try await callStartProvisioning(
                    url: startURL,
                    clientInfo: clientInfo,
                    userAgent: userAgent,
                    deviceID: identity.deviceID,
                    localUserID: identity.localUserID
                )
                try await sendJSON(["spim": spim], over: wsTask)

            case "GiveEndProvisioningData":
                guard let cpim = decoded.cpim else {
                    throw SideCoveAuthError.anisetteProvisioningFailed("Anisette server omitted cpim payload.")
                }
                let finishResult = try await callFinishProvisioning(
                    url: finishURL,
                    cpim: cpim,
                    clientInfo: clientInfo,
                    userAgent: userAgent,
                    deviceID: identity.deviceID,
                    localUserID: identity.localUserID
                )
                if let rinfo = finishResult.routingInfo, !rinfo.isEmpty {
                    routingInfo = rinfo
                }
                try await sendJSON(["ptm": finishResult.ptm, "tk": finishResult.tk], over: wsTask)

            case "ProvisioningSuccess":
                wsTask.cancel(with: .normalClosure, reason: nil)
                guard let adiPB = decoded.adi_pb else {
                    throw SideCoveAuthError.anisetteProvisioningFailed("Anisette server did not return adi_pb.")
                }
                return AnisetteProvisioningState(
                    serverURL: normalizedBase,
                    identifierBase64: identity.identifierBase64,
                    adiPBBase64: adiPB,
                    routingInfo: routingInfo,
                    deviceID: identity.deviceID,
                    provisionedAt: Date(),
                    clientInfo: clientInfo,
                    userAgent: userAgent
                )

            default:
                wsTask.cancel(with: .goingAway, reason: nil)
                let detail = decoded.message ?? decoded.result
                throw SideCoveAuthError.anisetteProvisioningFailed(detail)
            }
        }
    }

    private static func requestHeaders(
        baseURL: URL,
        state: AnisetteProvisioningState,
        clientInfo: String,
        userAgent: String
    ) async throws -> AnisetteData {
        let url = baseURL.appendingPathComponent("v3/get_headers")
        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": state.identifierBase64,
            "adi_pb": state.adiPBBase64
        ])

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SideCoveAuthError.anisetteRequestFailed("HTTP \(http.statusCode) from \(url.host ?? "Anisette server").")
        }

        let decoded = try JSONDecoder().decode(GetHeadersResponse.self, from: data)
        if let result = decoded.result, result != "Headers" && result != "OK" && result != "Success" {
            throw SideCoveAuthError.anisetteRequestFailed(decoded.message ?? result)
        }

        guard let machineID = decoded.machineID, let otp = decoded.oneTimePassword else {
            throw SideCoveAuthError.anisetteRequestFailed(decoded.message ?? "Missing X-Apple-I-MD headers in server response.")
        }

        guard let rawIdentifierBytes = Data(base64Encoded: state.identifierBase64), rawIdentifierBytes.count == 16 else {
            throw SideCoveAuthError.anisetteRequestFailed("Stored Anisette identifier seed is invalid.")
        }
        let identity = deriveIdentity(from: rawIdentifierBytes)
        let meta = currentClientMetadata()

        return AnisetteData(
            machineID: machineID,
            oneTimePassword: otp,
            localUserID: identity.localUserID,
            routingInfo: decoded.routingInfo?.value ?? state.routingInfo,
            deviceUniqueIdentifier: state.deviceID.lowercased(),
            clientInfo: clientInfo,
            userAgent: userAgent,
            timestamp: meta.timestamp,
            timeZone: meta.timeZone,
            locale: meta.locale,
            serialNumber: decoded.serialNumber ?? "0"
        )
    }

    private static func fetchProvisioningURLs(
        clientInfo: String,
        userAgent: String
    ) async throws -> (start: URL, finish: URL) {
        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: gsaLookupURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let (data, _) = try await session.data(for: request)
        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let urls = plist["urls"] as? [String: String],
              let startStr = urls["midStartProvisioning"],
              let finishStr = urls["midFinishProvisioning"],
              let startURL = URL(string: startStr),
              let finishURL = URL(string: finishStr)
        else {
            throw SideCoveAuthError.anisetteProvisioningFailed("Could not resolve Apple midStartProvisioning URLs.")
        }
        return (startURL, finishURL)
    }

    private static func callStartProvisioning(
        url: URL,
        clientInfo: String,
        userAgent: String,
        deviceID: String,
        localUserID: String
    ) async throws -> String {
        let body: [String: Any] = ["Header": [:], "Request": [:]]
        let plistData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        let meta = currentClientMetadata()

        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpBody = plistData
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.setValue(clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(deviceID, forHTTPHeaderField: "X-Mme-Device-Id")
        request.setValue(localUserID, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue(meta.timestamp, forHTTPHeaderField: "X-Apple-I-Client-Time")
        request.setValue(meta.locale, forHTTPHeaderField: "X-Apple-I-Locale")
        request.setValue(meta.timeZone, forHTTPHeaderField: "X-Apple-I-TimeZone")

        let (data, _) = try await session.data(for: request)
        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let response = plist["Response"] as? [String: Any],
              let spim = response["spim"] as? String
        else {
            throw SideCoveAuthError.anisetteProvisioningFailed("Apple midStartProvisioning did not return spim.")
        }
        return spim
    }

    private static func callFinishProvisioning(
        url: URL,
        cpim: String,
        clientInfo: String,
        userAgent: String,
        deviceID: String,
        localUserID: String
    ) async throws -> (ptm: String, tk: String, routingInfo: String?) {
        let body: [String: Any] = ["Header": [:], "Request": ["cpim": cpim]]
        let plistData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        let meta = currentClientMetadata()

        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpBody = plistData
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.setValue(clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(deviceID, forHTTPHeaderField: "X-Mme-Device-Id")
        request.setValue(localUserID, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue(meta.timestamp, forHTTPHeaderField: "X-Apple-I-Client-Time")
        request.setValue(meta.locale, forHTTPHeaderField: "X-Apple-I-Locale")
        request.setValue(meta.timeZone, forHTTPHeaderField: "X-Apple-I-TimeZone")

        let (data, urlResponse) = try await session.data(for: request)
        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let response = plist["Response"] as? [String: Any],
              let ptm = response["ptm"] as? String,
              let tk = response["tk"] as? String
        else {
            throw SideCoveAuthError.anisetteProvisioningFailed("Apple midFinishProvisioning did not return ptm/tk.")
        }

        let rinfo: String?
        if let str = response["X-Apple-I-MD-RINFO"] as? String, !str.isEmpty {
            rinfo = str
        } else if let num = response["X-Apple-I-MD-RINFO"] as? NSNumber {
            rinfo = num.stringValue
        } else if let http = urlResponse as? HTTPURLResponse {
            rinfo = http.value(forHTTPHeaderField: "X-Apple-I-MD-RINFO")
        } else {
            rinfo = nil
        }

        return (ptm, tk, rinfo)
    }

    private static func sendJSON(
        _ payload: [String: String],
        over task: URLSessionWebSocketTask
    ) async throws {
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let text = String(data: data, encoding: .utf8) else {
            throw SideCoveAuthError.anisetteProvisioningFailed("Could not encode WebSocket JSON payload.")
        }
        try await task.send(.string(text))
    }
}

// MARK: - Apple GrandSlam (GSA) SRP-6a Client (Remote Anisette v3 Path)

nonisolated enum GSAClient {
    private static let gsaURL = URL(string: "https://gsa.apple.com/grandslam/GsService2")!
    private static let trustedDeviceAuthURL = URL(string: "https://gsa.apple.com/auth/verify/trusteddevice")!
    private static let trustedDeviceSecurityCodeURL = URL(string: "https://gsa.apple.com/auth/verify/trusteddevice/securitycode")!
    private static let validate2FAURL = URL(string: "https://gsa.apple.com/grandslam/GsService2/validate")!
    private static let xcodeAuthApp = "com.apple.gs.xcode.auth"

    struct AuthenticatedSession: Sendable {
        let tokens: AppleIDSessionTokens
        let firstName: String?
        let lastName: String?
    }

    enum AuthResult: Sendable {
        case authenticated(AuthenticatedSession)
        case requiresTwoFactor(TwoFactorChallenge)
    }

    struct TrustedDeviceTriggerResult: Sendable {
        let cookies: [HTTPCookie]
        let sessionID: String?
        let scnt: String?
    }

    static func buildCPD(anisette: AnisetteData) -> [String: Any] {
        [
            "bootstrap": true,
            "icscrec": true,
            "pbe": false,
            "prkgen": true,
            "svct": "iCloud",
            "loc": anisette.locale,
            "X-Apple-Locale": anisette.locale,
            "X-Apple-I-Client-Time": anisette.timestamp,
            "X-Apple-I-TimeZone": anisette.timeZone,
            "X-Apple-I-MD": anisette.oneTimePassword,
            "X-Apple-I-MD-LU": anisette.localUserID,
            "X-Apple-I-MD-M": anisette.machineID,
            "X-Apple-I-MD-RINFO": anisette.routingInfo,
            "X-Apple-I-SRL-NO": anisette.serialNumber,
            "X-MMe-Client-Info": anisette.clientInfo,
            "X-Mme-Device-Id": anisette.deviceUniqueIdentifier
        ]
    }

    static func authenticate(
        appleID: String,
        password: String,
        anisette: AnisetteData,
        refreshAnisette: (@Sendable () async throws -> AnisetteData)? = nil
    ) async throws -> AuthResult {
        let email = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let srp = SRP6aClient()
        let cpd = buildCPD(anisette: anisette)

        // 1. SRP-6a Init (`o = "init"`)
        let initRequest: [String: Any] = [
            "A2k": srp.publicKeyA,
            "cpd": cpd,
            "o": "init",
            "ps": ["s2k", "s2k_fo"],
            "u": email
        ]
        let initResponse = try await sendGSARequest(body: initRequest, anisette: anisette)

        guard let salt = initResponse["s"] as? Data,
              let serverPublicB = initResponse["B"] as? Data,
              let iterationsNumber = initResponse["i"] as? NSNumber,
              let cookie = initResponse["c"] as? String,
              let selectedProtocol = initResponse["sp"] as? String
        else {
            throw SideCoveAuthError.gsaProtocolError("Incomplete SRP init response from Apple.")
        }

        // 2. Password derivation (`s2k` / `s2k_fo`) + SRP-6a proof `M1`
        let derivedPassword = try GSACrypto.deriveSRPPassword(
            password: password,
            salt: salt,
            iterations: iterationsNumber.uint32Value,
            protocolName: selectedProtocol
        )
        let handshake = try srp.computeProof(
            username: email,
            derivedPassword: derivedPassword,
            salt: salt,
            serverPublicB: serverPublicB
        )

        // 3. SRP-6a Complete (`o = "complete"`)
        let completeRequest: [String: Any] = [
            "M1": handshake.m1,
            "c": cookie,
            "cpd": cpd,
            "o": "complete",
            "u": email
        ]
        let completeResponse = try await sendGSARequest(body: completeRequest, anisette: anisette)

        if let serverM2 = completeResponse["M2"] as? Data, serverM2 != handshake.expectedM2 {
            throw SideCoveAuthError.gsaProtocolError("Server proof verification (M2) failed.")
        }

        guard let encryptedSPD = completeResponse["spd"] as? Data else {
            throw SideCoveAuthError.gsaProtocolError("Missing encrypted session data (spd) from Apple.")
        }

        let spd = try GSACrypto.decryptSPD(encryptedSPD: encryptedSPD, sessionKeyK: handshake.sessionKeyK)
        guard let adsid = spd["adsid"] as? String,
              let idmsToken = spd["GsIdmsToken"] as? String
        else {
            throw SideCoveAuthError.gsaProtocolError("Decrypted session payload missing adsid or GsIdmsToken.")
        }

        let firstName = spd["fn"] as? String
        let lastName = spd["ln"] as? String

        // Check if 2FA (`secondaryAuth` / `trustedDeviceSecondaryAuth`) or auto-pushed 2FA (`hsc == 409` without `au`) is required
        if let status = completeResponse["Status"] as? [String: Any] {
            let authAction = (status["au"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hsc = (status["hsc"] as? NSNumber)?.intValue

            if authAction == "trustedDeviceSecondaryAuth" || authAction == "secondaryAuth" {
                let triggerAnisette = (try? await refreshAnisette?()) ?? anisette
                let triggered = try await triggerTrustedDevice2FA(
                    adsid: adsid,
                    idmsToken: idmsToken,
                    anisette: triggerAnisette
                )
                return .requiresTwoFactor(
                    TwoFactorChallenge(
                        appleID: email,
                        password: password,
                        adsid: adsid,
                        idmsToken: idmsToken,
                        anisette: triggerAnisette,
                        cookies: triggered.cookies,
                        sessionID: triggered.sessionID,
                        scnt: triggered.scnt
                    )
                )
            } else if hsc == 409 && (authAction == nil || authAction?.isEmpty == true) {
                // Apple already auto-pushed the 6-digit verification code to trusted devices;
                // do not send a redundant trigger call (which can fail with HTTP 401/403).
                let freshAnisette = (try? await refreshAnisette?()) ?? anisette
                return .requiresTwoFactor(
                    TwoFactorChallenge(
                        appleID: email,
                        password: password,
                        adsid: adsid,
                        idmsToken: idmsToken,
                        anisette: freshAnisette,
                        cookies: [],
                        sessionID: nil,
                        scnt: nil
                    )
                )
            } else if let unknownAction = authAction, !unknownAction.isEmpty {
                throw SideCoveAuthError.gsaProtocolError(
                    "Apple requires an additional sign-in step ('\(unknownAction)'). Sign in at account.apple.com or switch to On-Device Anisette."
                )
            }
        }

        // 4. Fetch `com.apple.gs.xcode.auth` app token (`o = "apptokens"`) with fresh Anisette headers
        guard let sk = spd["sk"] as? Data,
              let spdCookie = spd["c"] as? Data
        else {
            throw SideCoveAuthError.gsaProtocolError("Session missing sk or cookie for app token exchange.")
        }

        let tokenAnisette = (try? await refreshAnisette?()) ?? anisette
        let tokenCPD = buildCPD(anisette: tokenAnisette)
        let xcodeToken = try await fetchXcodeAppToken(
            adsid: adsid,
            sk: sk,
            cookie: spdCookie,
            cpd: tokenCPD,
            anisette: tokenAnisette
        )

        let tokens = AppleIDSessionTokens(
            adsid: adsid,
            idmsToken: idmsToken,
            xcodeGSToken: xcodeToken,
            sessionKey: sk,
            authenticatedAt: Date(),
            authEngine: .remoteV3
        )
        return .authenticated(
            AuthenticatedSession(tokens: tokens, firstName: firstName, lastName: lastName)
        )
    }

    static func triggerTrustedDevice2FA(
        adsid: String,
        idmsToken: String,
        anisette: AnisetteData
    ) async throws -> TrustedDeviceTriggerResult {
        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: trustedDeviceAuthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        applyAnisetteHeaders(to: &request, anisette: anisette)
        let identityToken = Data("\(adsid):\(idmsToken)".utf8).base64EncodedString()
        request.setValue(identityToken, forHTTPHeaderField: "X-Apple-Identity-Token")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let (_, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode >= 400 && http.statusCode != 409 {
                throw SideCoveAuthError.twoFactorVerificationFailed(
                    "Could not trigger trusted-device 2FA prompt (HTTP \(http.statusCode))."
                )
            }
            let cookies: [HTTPCookie]
            if let fields = http.allHeaderFields as? [String: String], let url = http.url {
                cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            } else {
                cookies = []
            }
            return TrustedDeviceTriggerResult(
                cookies: cookies,
                sessionID: http.value(forHTTPHeaderField: "X-Apple-ID-Session-Id"),
                scnt: http.value(forHTTPHeaderField: "scnt")
            )
        }
        return TrustedDeviceTriggerResult(cookies: [], sessionID: nil, scnt: nil)
    }

    static func submitTwoFactorCode(
        challenge: TwoFactorChallenge,
        code: String,
        freshAnisette: AnisetteData? = nil
    ) async throws {
        let sanitizedCode = code.filter(\.isNumber)
        guard sanitizedCode.count == 6 else {
            throw SideCoveAuthError.twoFactorVerificationFailed(
                "Enter the 6-digit verification code sent to your trusted device."
            )
        }

        let activeAnisette = freshAnisette ?? challenge.anisette
        let identityToken = Data("\(challenge.adsid):\(challenge.idmsToken)".utf8).base64EncodedString()

        // Primary path: GET /grandslam/GsService2/validate
        let primarySession = makeFreshSession()
        defer { primarySession.invalidateAndCancel() }

        var request = URLRequest(url: validate2FAURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        applyAnisetteHeaders(to: &request, anisette: activeAnisette)
        request.setValue(identityToken, forHTTPHeaderField: "X-Apple-Identity-Token")
        request.setValue(sanitizedCode, forHTTPHeaderField: "security-code")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("close", forHTTPHeaderField: "Connection")
        if let sessionID = challenge.sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "X-Apple-ID-Session-Id")
        }
        if let scnt = challenge.scnt {
            request.setValue(scnt, forHTTPHeaderField: "scnt")
        }
        if !challenge.cookies.isEmpty {
            let cookieHeaders = HTTPCookie.requestHeaderFields(with: challenge.cookies)
            for (k, v) in cookieHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
        }

        let (data, response) = try await primarySession.data(for: request)
        if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               let status = plist["Status"] as? [String: Any],
               let ec = (status["ec"] as? NSNumber)?.intValue,
               ec != 0 {
                let em = (status["em"] as? String) ?? "Invalid verification code (error \(ec))."
                throw SideCoveAuthError.twoFactorVerificationFailed(em)
            }
            return
        }

        // Fallback path: POST /auth/verify/trusteddevice/securitycode
        let fallbackSession = makeFreshSession()
        defer { fallbackSession.invalidateAndCancel() }

        var fallbackRequest = URLRequest(url: trustedDeviceSecurityCodeURL)
        fallbackRequest.httpMethod = "POST"
        fallbackRequest.timeoutInterval = 20
        applyAnisetteHeaders(to: &fallbackRequest, anisette: activeAnisette)
        fallbackRequest.setValue(identityToken, forHTTPHeaderField: "X-Apple-Identity-Token")
        fallbackRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        fallbackRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        fallbackRequest.setValue("close", forHTTPHeaderField: "Connection")
        if let sessionID = challenge.sessionID {
            fallbackRequest.setValue(sessionID, forHTTPHeaderField: "X-Apple-ID-Session-Id")
        }
        if let scnt = challenge.scnt {
            fallbackRequest.setValue(scnt, forHTTPHeaderField: "scnt")
        }
        if !challenge.cookies.isEmpty {
            let cookieHeaders = HTTPCookie.requestHeaderFields(with: challenge.cookies)
            for (k, v) in cookieHeaders {
                fallbackRequest.setValue(v, forHTTPHeaderField: k)
            }
        }
        fallbackRequest.httpBody = try JSONSerialization.data(
            withJSONObject: ["securityCode": ["code": sanitizedCode]]
        )

        let (_, fallbackResponse) = try await fallbackSession.data(for: fallbackRequest)
        if let http = fallbackResponse as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            return
        }

        let codeStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        throw SideCoveAuthError.twoFactorVerificationFailed(
            "Verification code was rejected (HTTP \(codeStatus)). Check the 6-digit code and try again."
        )
    }

    private static func fetchXcodeAppToken(
        adsid: String,
        sk: Data,
        cookie: Data,
        cpd: [String: Any],
        anisette: AnisetteData
    ) async throws -> String {
        let apps = [xcodeAuthApp]
        let checksum = GSACrypto.createAppTokensChecksum(sk: sk, adsid: adsid, apps: apps)
        let requestBody: [String: Any] = [
            "app": apps,
            "c": cookie,
            "checksum": checksum,
            "cpd": cpd,
            "o": "apptokens",
            "t": adsid,
            "u": adsid
        ]

        let response = try await sendGSARequest(body: requestBody, anisette: anisette)
        guard let encryptedToken = response["et"] as? Data else {
            throw SideCoveAuthError.gsaProtocolError("Apple did not return an encrypted Xcode auth token.")
        }

        let decryptedData = try GSACrypto.decryptAppTokenGCM(sk: sk, encryptedToken: encryptedToken)
        guard let plist = try PropertyListSerialization.propertyList(from: decryptedData, options: [], format: nil) as? [String: Any],
              let tokensMap = plist["t"] as? [String: Any],
              let xcodeEntry = tokensMap[xcodeAuthApp] as? [String: Any],
              let token = xcodeEntry["token"] as? String
        else {
            throw SideCoveAuthError.gsaProtocolError("Could not extract com.apple.gs.xcode.auth token from GSA response.")
        }
        return token
    }

    /// Uses a fresh ephemeral `URLSession` with `Connection: close` per GSA request to avoid
    /// Apple's keep-alive 3rd-request HTTP 503 failure (`SideStore#1446`).
    private static func sendGSARequest(
        body: [String: Any],
        anisette: AnisetteData
    ) async throws -> [String: Any] {
        let envelope: [String: Any] = [
            "Header": ["Version": "1.0.1"],
            "Request": body
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: envelope, format: .xml, options: 0)

        let session = makeFreshSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: gsaURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.httpBody = plistData
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.setValue(anisette.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(anisette.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(anisette.timestamp, forHTTPHeaderField: "X-Apple-I-Client-Time")
        request.setValue(anisette.locale, forHTTPHeaderField: "X-Apple-I-Locale")
        request.setValue(anisette.timeZone, forHTTPHeaderField: "X-Apple-I-TimeZone")
        request.setValue(anisette.deviceUniqueIdentifier, forHTTPHeaderField: "X-Mme-Device-Id")

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SideCoveAuthError.gsaProtocolError(
                "Apple GSA returned HTTP \(http.statusCode). Switch to On-Device Anisette or try another server."
            )
        }

        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let responseDict = plist["Response"] as? [String: Any]
        else {
            throw SideCoveAuthError.gsaProtocolError("Unexpected response format from Apple GSA.")
        }

        if let status = responseDict["Status"] as? [String: Any],
           let ec = (status["ec"] as? NSNumber)?.intValue,
           ec != 0 {
            let em = (status["em"] as? String) ?? "Authentication rejected (code \(ec))."
            switch ec {
            case -22406, -20101:
                throw SideCoveAuthError.invalidCredentials(em)
            case -20209:
                throw SideCoveAuthError.invalidCredentials(
                    "This Apple ID is locked for security reasons (-20209). Unlock it at iforgot.apple.com."
                )
            case -29004, -22410, -22421, -80045, -80046:
                throw SideCoveAuthError.environmentMismatch(
                    code: ec,
                    detail: "\(em). This remote Anisette server was rejected by Apple—switch to On-Device Anisette or another server."
                )
            case -22411:
                throw SideCoveAuthError.sessionExpired(
                    "\(em) (code -22411). Sign in again, ensure this Apple ID has signed into iCloud on an Apple device, or switch to On-Device Anisette."
                )
            default:
                throw SideCoveAuthError.gsaProtocolError("\(em) (code \(ec))")
            }
        }

        return responseDict
    }

    private static func makeFreshSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }

    static func applyAnisetteHeaders(to request: inout URLRequest, anisette: AnisetteData) {
        request.setValue(anisette.oneTimePassword, forHTTPHeaderField: "X-Apple-I-MD")
        request.setValue(anisette.machineID, forHTTPHeaderField: "X-Apple-I-MD-M")
        request.setValue(anisette.localUserID, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue(anisette.routingInfo, forHTTPHeaderField: "X-Apple-I-MD-RINFO")
        request.setValue(anisette.serialNumber, forHTTPHeaderField: "X-Apple-I-SRL-NO")
        request.setValue(anisette.deviceUniqueIdentifier, forHTTPHeaderField: "X-Mme-Device-Id")
        request.setValue(anisette.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(anisette.timestamp, forHTTPHeaderField: "X-Apple-I-Client-Time")
        request.setValue(anisette.locale, forHTTPHeaderField: "X-Apple-I-Locale")
        request.setValue(anisette.timeZone, forHTTPHeaderField: "X-Apple-I-TimeZone")
        request.setValue(anisette.userAgent, forHTTPHeaderField: "User-Agent")
    }
}

// MARK: - Apple Developer Portal (`QH65B2`) Client

nonisolated enum AppleDeveloperPortalClient {
    private static let baseURL = "https://developerservices2.apple.com/services/QH65B2"
    private static let servicesV1BaseURL = "https://developerservices2.apple.com/services/v1"
    private static let clientID = "XABBG36SBA"
    private static let xcodeVersion = "27.2 (27B52)"

    struct TeamSummary: Sendable {
        let teamID: String
        let teamName: String
        let tier: AppleAccountTier
    }

    struct PortalDevice: Sendable {
        let deviceID: String
        let name: String
        let udid: String
    }

    struct DownloadedProvisioningProfile: Sendable {
        let uuid: String
        let name: String
        let profileData: Data
        let expirationDate: Date?
    }

    // MARK: Native (`apple-auth` developerHeaders) Entry Points

    static func fetchTeamSummary(headers: [String: String]) async throws -> TeamSummary? {
        let response = try await postAction(
            path: "listTeams.action",
            extraBody: [:],
            rawHeaders: headers
        )
        return parseTeamSummary(from: response)
    }

    static func fetchAppIDs(teamID: String, headers: [String: String]) async throws -> [RegisteredAppID] {
        let response = try await postAction(
            path: "ios/listAppIds.action",
            extraBody: ["teamId": teamID],
            rawHeaders: headers
        )
        return parseAppIDs(from: response)
    }

    static func fetchDevelopmentCertificates(
        teamID: String,
        headers: [String: String]
    ) async throws -> [PortalCertificateSummary] {
        let response = try await postAction(
            path: "ios/listAllDevelopmentCerts.action",
            extraBody: ["teamId": teamID],
            rawHeaders: headers
        )
        return parseDevelopmentCertificates(from: response)
    }

    static func fetchDevelopmentCertificatesWithRawDER(
        teamID: String,
        headers: [String: String]
    ) async throws -> [(summary: PortalCertificateSummary, certContent: Data?)] {
        let response = try await postAction(
            path: "ios/listAllDevelopmentCerts.action",
            extraBody: ["teamId": teamID],
            rawHeaders: headers
        )
        guard let rawCerts = response["certificates"] as? [[String: Any]] else {
            return []
        }
        return rawCerts.compactMap { entry in
            guard let serial = entry["serialNumber"] as? String else { return nil }
            let id = (entry["certificateId"] as? String) ?? serial
            let name = (entry["name"] as? String) ?? "Apple Development"
            let machineName = entry["machineName"] as? String
            let expirationDate = parseFlexibleDate(entry["expirationDate"])
            let certContent = entry["certContent"] as? Data
            let summary = PortalCertificateSummary(
                id: id,
                name: name,
                serialNumber: serial,
                machineName: machineName,
                expirationDate: expirationDate
            )
            return (summary, certContent)
        }
    }

    static func listDevices(teamID: String, headers: [String: String]) async throws -> [PortalDevice] {
        let response = try await postAction(
            path: "ios/listDevices.action",
            extraBody: ["teamId": teamID],
            rawHeaders: headers
        )
        guard let rawDevices = response["devices"] as? [[String: Any]] else {
            return []
        }
        return rawDevices.compactMap { entry in
            guard let udid = entry["deviceNumber"] as? String else { return nil }
            let id = (entry["deviceId"] as? String) ?? udid
            let name = (entry["name"] as? String) ?? "iOS Device"
            return PortalDevice(deviceID: id, name: name, udid: udid)
        }
    }

    static func addDevice(
        teamID: String,
        name: String,
        udid: String,
        headers: [String: String]
    ) async throws -> PortalDevice {
        let response = try await postAction(
            path: "ios/addDevice.action",
            extraBody: [
                "teamId": teamID,
                "deviceNumber": udid,
                "name": name
            ],
            rawHeaders: headers
        )
        let deviceDict = response["device"] as? [String: Any]
        let id = (deviceDict?["deviceId"] as? String) ?? udid
        let resolvedName = (deviceDict?["name"] as? String) ?? name
        let resolvedUDID = (deviceDict?["deviceNumber"] as? String) ?? udid
        return PortalDevice(deviceID: id, name: resolvedName, udid: resolvedUDID)
    }

    static func submitDevelopmentCSR(
        teamID: String,
        csrContent: String,
        machineName: String = "SideCove",
        headers: [String: String]
    ) async throws {
        _ = try await postAction(
            path: "ios/submitDevelopmentCSR.action",
            extraBody: [
                "teamId": teamID,
                "csrContent": csrContent,
                "machineId": UUID().uuidString.uppercased(),
                "machineName": machineName
            ],
            rawHeaders: headers
        )
    }

    static func revokeDevelopmentCertificate(
        teamID: String,
        serialNumber: String,
        certificateId: String? = nil,
        headers: [String: String]
    ) async throws {
        // 1. Try the legacy QH65B2 iOS endpoint first (handles legacy "iOS Development" certificates).
        let legacyError: Error
        do {
            _ = try await postAction(
                path: "ios/revokeDevelopmentCert.action",
                extraBody: [
                    "teamId": teamID,
                    "serialNumber": serialNumber
                ],
                rawHeaders: headers
            )
            return
        } catch SideCoveAuthError.sessionExpired(let detail) {
            throw SideCoveAuthError.sessionExpired(detail)
        } catch {
            legacyError = error
        }

        // 2. Fallback to Apple's Xcode JSON:API (`POST /services/v1/certificates/<id>` with
        // `X-HTTP-Method-Override: DELETE`). `ios/listAllDevelopmentCerts.action` returns
        // cross-platform "Apple Development" certificates (created by Xcode and modern tools on
        // free accounts), which `ios/revokeDevelopmentCert.action` rejects with error 7252
        // ("There is no 'ios' certificate with serial number ...").
        var attemptedIDs: Set<String> = []
        var lastV1Error: Error?

        func tryDeleteByID(_ rawID: String) async throws -> Bool {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, attemptedIDs.insert(trimmed).inserted else {
                return false
            }
            do {
                try await deleteCertificateV1(
                    teamID: teamID,
                    certificateId: trimmed,
                    headers: headers
                )
                return true
            } catch SideCoveAuthError.sessionExpired(let detail) {
                throw SideCoveAuthError.sessionExpired(detail)
            } catch let v1Err as ServicesV1HTTPError where v1Err.statusCode == 404 {
                lastV1Error = v1Err.asAuthError
                return false
            } catch let v1Err as ServicesV1HTTPError {
                throw v1Err.asAuthError
            }
        }

        // Candidate A: caller-supplied certificateId (only when it isn't a fallback serial copy).
        if let passedID = certificateId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !passedID.isEmpty,
           !serialNumbersMatch(passedID, serialNumber) {
            if try await tryDeleteByID(passedID) {
                return
            }
        }

        // Candidate B: resolve certificateId from QH65B2 listAllDevelopmentCerts.
        if let listed = try? await fetchDevelopmentCertificatesWithRawDER(
            teamID: teamID,
            headers: headers
        ),
           let matched = listed.first(where: { serialNumbersMatch($0.summary.serialNumber, serialNumber) }),
           !serialNumbersMatch(matched.summary.id, serialNumber) {
            if try await tryDeleteByID(matched.summary.id) {
                return
            }
        }

        // Candidate C: resolve canonical JSON:API resource `id` from `services/v1/certificates`.
        if let v1Certs = try? await listCertificatesV1(teamID: teamID, headers: headers),
           let matchedV1 = v1Certs.first(where: { serialNumbersMatch($0.serialNumber, serialNumber) }) {
            if try await tryDeleteByID(matchedV1.id) {
                return
            }
        }

        throw lastV1Error ?? legacyError
    }

    private struct ServicesV1CertificateEntry: Sendable {
        let id: String
        let serialNumber: String
    }

    private struct ServicesV1HTTPError: Error {
        let statusCode: Int
        let message: String

        var asAuthError: SideCoveAuthError {
            if statusCode == 401 {
                return .sessionExpired("Apple Developer session expired (HTTP 401). Sign in again to refresh.")
            }
            return .developerPortalError(message)
        }
    }

    private static func deleteCertificateV1(
        teamID: String,
        certificateId: String,
        headers: [String: String]
    ) async throws {
        let encodedID = certificateId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? certificateId
        let encodedTeam = teamID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? teamID
        _ = try await sendServicesV1Request(
            path: "certificates/\(encodedID)",
            methodOverride: "DELETE",
            urlEncodedQueryParams: "teamId=\(encodedTeam)",
            rawHeaders: headers
        )
    }

    private static func listCertificatesV1(
        teamID: String,
        headers: [String: String]
    ) async throws -> [ServicesV1CertificateEntry] {
        let encodedTeam = teamID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? teamID
        let queries = [
            "teamId=\(encodedTeam)&limit=200",
            "teamId=\(encodedTeam)&filter%5BcertificateType%5D=DEVELOPMENT,IOS_DEVELOPMENT&limit=200"
        ]

        var collected: [ServicesV1CertificateEntry] = []
        var seenIDs: Set<String> = []

        for query in queries {
            guard let json = try? await sendServicesV1Request(
                path: "certificates",
                methodOverride: "GET",
                urlEncodedQueryParams: query,
                rawHeaders: headers
            ),
                  let dataArray = json["data"] as? [[String: Any]] else {
                continue
            }

            for item in dataArray {
                guard let id = item["id"] as? String, !id.isEmpty,
                      let attributes = item["attributes"] as? [String: Any],
                      let serial = attributes["serialNumber"] as? String, !serial.isEmpty else {
                    continue
                }
                if seenIDs.insert(id).inserted {
                    collected.append(ServicesV1CertificateEntry(id: id, serialNumber: serial))
                }
            }

            if !collected.isEmpty {
                break
            }
        }

        return collected
    }

    @discardableResult
    private static func sendServicesV1Request(
        path: String,
        methodOverride: String,
        urlEncodedQueryParams: String,
        rawHeaders: [String: String]
    ) async throws -> [String: Any] {
        guard let url = URL(string: "\(servicesV1BaseURL)/\(path)") else {
            throw SideCoveAuthError.developerPortalError("Invalid Developer Services v1 endpoint.")
        }

        let payload: [String: Any] = [
            "urlEncodedQueryParams": urlEncodedQueryParams
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: payload)

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.httpBody = bodyData
        for (key, value) in rawHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        request.setValue(methodOverride, forHTTPHeaderField: "X-HTTP-Method-Override")
        request.setValue("Xcode", forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")
        if request.value(forHTTPHeaderField: "X-Xcode-Version") == nil {
            request.setValue(xcodeVersion, forHTTPHeaderField: "X-Xcode-Version")
        }
        if request.value(forHTTPHeaderField: "X-Apple-App-Info") == nil {
            request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        }

        let (data, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        let parsedJSON: [String: Any]?
        let trimmedText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedText.isEmpty {
            parsedJSON = nil
        } else {
            parsedJSON = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        if let errors = parsedJSON?["errors"] as? [[String: Any]], !errors.isEmpty {
            let messages: [String] = errors.compactMap { entry in
                let code = (entry["code"] as? String) ?? ""
                let detail = (entry["detail"] as? String) ?? ""
                let title = (entry["title"] as? String) ?? ""
                if !detail.isEmpty {
                    return code.isEmpty ? detail : "\(detail) (\(code))"
                }
                if !title.isEmpty {
                    return code.isEmpty ? title : "\(title) (\(code))"
                }
                return code.isEmpty ? nil : code
            }
            let combined = messages.isEmpty
                ? "Developer Services v1 returned HTTP \(statusCode)."
                : messages.joined(separator: "; ")

            let hasSessionError = statusCode == 401 || errors.contains { entry in
                let resultCode = (entry["resultCode"] as? NSNumber)?.intValue
                return resultCode == 1100 || resultCode == -22411
            }
            if hasSessionError {
                throw SideCoveAuthError.sessionExpired("Apple Developer session expired. Sign in again to refresh.")
            }
            throw ServicesV1HTTPError(statusCode: statusCode, message: combined)
        }

        if !(200..<300).contains(statusCode) {
            if statusCode == 401 {
                throw SideCoveAuthError.sessionExpired("Apple Developer session expired (HTTP 401). Sign in again to refresh.")
            }
            throw ServicesV1HTTPError(
                statusCode: statusCode,
                message: "Developer Services v1 returned HTTP \(statusCode)."
            )
        }

        return parsedJSON ?? [:]
    }

    private static func serialNumbersMatch(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if a.isEmpty || b.isEmpty { return false }
        if a == b { return true }
        let aTrimmed = a.drop(while: { $0 == "0" })
        let bTrimmed = b.drop(while: { $0 == "0" })
        return !aTrimmed.isEmpty && aTrimmed == bTrimmed
    }

    static func addAppID(
        teamID: String,
        name: String,
        identifier: String,
        headers: [String: String]
    ) async throws -> RegisteredAppID {
        let cleanName = name
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "SideCove App" : String(cleanName.prefix(48))

        let response = try await postAction(
            path: "ios/addAppId.action",
            extraBody: [
                "teamId": teamID,
                "name": finalName,
                "identifier": identifier
            ],
            rawHeaders: headers
        )

        if let appIDDict = response["appId"] as? [String: Any],
           let appIdId = appIDDict["appIdId"] as? String {
            return RegisteredAppID(
                id: appIdId,
                name: (appIDDict["name"] as? String) ?? finalName,
                bundleIdentifier: (appIDDict["identifier"] as? String) ?? identifier,
                expirationDate: parseFlexibleDate(appIDDict["expirationDate"])
            )
        }

        // Fallback: re-list App IDs to retrieve the newly registered record
        let all = try await fetchAppIDs(teamID: teamID, headers: headers)
        if let found = all.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(identifier) == .orderedSame }) {
            return found
        }
        throw SideCoveAuthError.developerPortalError("Apple registered App ID '\(identifier)' but did not return its identifier.")
    }

    static func downloadTeamProvisioningProfile(
        teamID: String,
        appIdId: String,
        headers: [String: String]
    ) async throws -> DownloadedProvisioningProfile {
        let response = try await postAction(
            path: "ios/downloadTeamProvisioningProfile.action",
            extraBody: [
                "teamId": teamID,
                "appIdId": appIdId
            ],
            rawHeaders: headers
        )

        guard let profileDict = response["provisioningProfile"] as? [String: Any],
              let encodedProfile = profileDict["encodedProfile"] as? Data else {
            throw SideCoveAuthError.developerPortalError("Apple Developer Portal did not return a provisioning profile.")
        }

        let uuid = (profileDict["UUID"] as? String) ?? UUID().uuidString
        let name = (profileDict["name"] as? String) ?? "iOS Team Provisioning Profile"
        let expiration = parseFlexibleDate(profileDict["dateExpire"])
        return DownloadedProvisioningProfile(
            uuid: uuid,
            name: name,
            profileData: encodedProfile,
            expirationDate: expiration
        )
    }

    // MARK: Remote Anisette v3 Entry Points

    static func fetchTeamSummary(
        tokens: AppleIDSessionTokens,
        anisette: AnisetteData
    ) async throws -> TeamSummary? {
        let response = try await postAction(
            path: "listTeams.action",
            extraBody: [:],
            rawHeaders: makeHeaders(tokens: tokens, anisette: anisette)
        )
        return parseTeamSummary(from: response)
    }

    static func fetchAppIDs(
        teamID: String,
        tokens: AppleIDSessionTokens,
        anisette: AnisetteData
    ) async throws -> [RegisteredAppID] {
        let response = try await postAction(
            path: "ios/listAppIds.action",
            extraBody: ["teamId": teamID],
            rawHeaders: makeHeaders(tokens: tokens, anisette: anisette)
        )
        return parseAppIDs(from: response)
    }

    static func fetchDevelopmentCertificates(
        teamID: String,
        tokens: AppleIDSessionTokens,
        anisette: AnisetteData
    ) async throws -> [PortalCertificateSummary] {
        let response = try await postAction(
            path: "ios/listAllDevelopmentCerts.action",
            extraBody: ["teamId": teamID],
            rawHeaders: makeHeaders(tokens: tokens, anisette: anisette)
        )
        return parseDevelopmentCertificates(from: response)
    }

    // MARK: Shared Request & Parsing

    static func makeHeaders(
        tokens: AppleIDSessionTokens,
        anisette: AnisetteData
    ) -> [String: String] {
        [
            "X-Apple-I-MD": anisette.oneTimePassword,
            "X-Apple-I-MD-M": anisette.machineID,
            "X-Apple-I-MD-LU": anisette.localUserID,
            "X-Apple-I-MD-RINFO": anisette.routingInfo,
            "X-Apple-I-SRL-NO": anisette.serialNumber,
            "X-Mme-Device-Id": anisette.deviceUniqueIdentifier,
            "X-MMe-Client-Info": anisette.clientInfo,
            "X-Apple-I-Client-Time": anisette.timestamp,
            "X-Apple-I-Locale": anisette.locale,
            "X-Apple-I-TimeZone": anisette.timeZone,
            "User-Agent": "Xcode",
            "X-Apple-App-Info": "com.apple.gs.xcode.auth",
            "X-Apple-GS-Token": tokens.xcodeGSToken,
            "X-Apple-I-Identity-Id": tokens.adsid,
            "X-Xcode-Version": xcodeVersion
        ]
    }

    private static func postAction(
        path: String,
        extraBody: [String: Any],
        rawHeaders: [String: String]
    ) async throws -> [String: Any] {
        guard let url = URL(string: "\(baseURL)/\(path)?clientId=\(clientID)") else {
            throw SideCoveAuthError.developerPortalError("Invalid Developer Portal endpoint.")
        }

        let locale = rawHeaders.first { $0.key.caseInsensitiveCompare("X-Apple-I-Locale") == .orderedSame }?.value
            ?? Locale.current.identifier.replacingOccurrences(of: "-", with: "_")

        var body: [String: Any] = [
            "clientId": clientID,
            "protocolVersion": "QH65B2",
            "requestId": UUID().uuidString.uppercased(),
            "userLocale": [locale]
        ]
        for (k, v) in extraBody {
            body[k] = v
        }

        let plistData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.httpBody = plistData
        for (key, value) in rawHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("close", forHTTPHeaderField: "Connection")
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue("Xcode", forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "X-Xcode-Version") == nil {
            request.setValue(xcodeVersion, forHTTPHeaderField: "X-Xcode-Version")
        }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if http.statusCode == 401 {
                throw SideCoveAuthError.sessionExpired("Apple Developer session expired (HTTP 401). Sign in again to refresh.")
            }
            throw SideCoveAuthError.developerPortalError("Developer Portal returned HTTP \(http.statusCode).")
        }

        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw SideCoveAuthError.developerPortalError("Could not parse Developer Portal response plist.")
        }

        if let resultCode = (plist["resultCode"] as? NSNumber)?.intValue, resultCode != 0 {
            let message = (plist["userString"] as? String)
                ?? (plist["resultString"] as? String)
                ?? "Developer Portal error code \(resultCode)."
            if resultCode == 1100 || resultCode == -22411 {
                throw SideCoveAuthError.sessionExpired("Apple Developer session expired (\(resultCode)). Sign in again to refresh.")
            }
            throw SideCoveAuthError.developerPortalError(message)
        }

        return plist
    }

    private static func parseTeamSummary(from response: [String: Any]) -> TeamSummary? {
        guard let teams = response["teams"] as? [[String: Any]], !teams.isEmpty else {
            return nil
        }

        let parsed: [TeamSummary] = teams.map { entry in
            let teamID = (entry["teamId"] as? String) ?? "—"
            let teamName = (entry["name"] as? String) ?? "Personal Team"
            let type = (entry["type"] as? String) ?? ""
            let memberships = (entry["memberships"] as? [[String: Any]]) ?? []
            let membershipNames = memberships.compactMap { $0["name"] as? String }

            let tier: AppleAccountTier
            if membershipNames.contains(where: { $0.localizedCaseInsensitiveContains("Enterprise") }) {
                tier = .enterprise
            } else if membershipNames.contains(where: { $0.localizedCaseInsensitiveContains("Free") }) {
                tier = .free
            } else if type.localizedCaseInsensitiveContains("Company") || type.localizedCaseInsensitiveContains("Organization") {
                tier = .paidOrganization
            } else if type.localizedCaseInsensitiveContains("Individual") {
                tier = memberships.isEmpty ? .free : .paidIndividual
            } else {
                tier = .free
            }
            return TeamSummary(teamID: teamID, teamName: teamName, tier: tier)
        }

        // Prefer paid/enterprise team over personal free team when multiple teams exist
        return parsed.first(where: { $0.tier != .free && $0.tier != .unknown }) ?? parsed.first
    }

    private static func parseAppIDs(from response: [String: Any]) -> [RegisteredAppID] {
        guard let rawAppIDs = response["appIds"] as? [[String: Any]] else {
            return []
        }

        return rawAppIDs.compactMap { entry in
            guard let id = entry["appIdId"] as? String,
                  let identifier = entry["identifier"] as? String
            else {
                return nil
            }
            let name = (entry["name"] as? String) ?? identifier
            let expirationDate = parseFlexibleDate(entry["expirationDate"])
            return RegisteredAppID(
                id: id,
                name: name,
                bundleIdentifier: identifier,
                expirationDate: expirationDate
            )
        }
    }

    private static func parseDevelopmentCertificates(from response: [String: Any]) -> [PortalCertificateSummary] {
        guard let rawCerts = response["certificates"] as? [[String: Any]] else {
            return []
        }

        return rawCerts.compactMap { entry in
            guard let serial = entry["serialNumber"] as? String else { return nil }
            let id = (entry["certificateId"] as? String) ?? serial
            let name = (entry["name"] as? String) ?? "Apple Development"
            let machineName = entry["machineName"] as? String
            let expirationDate = parseFlexibleDate(entry["expirationDate"])
            return PortalCertificateSummary(
                id: id,
                name: name,
                serialNumber: serial,
                machineName: machineName,
                expirationDate: expirationDate
            )
        }
    }

    private static func parseFlexibleDate(_ value: Any?) -> Date? {
        if let date = value as? Date { return date }
        if let num = value as? NSNumber {
            let seconds = num.doubleValue
            return seconds > 1_000_000_000_000
                ? Date(timeIntervalSince1970: seconds / 1000.0)
                : Date(timeIntervalSince1970: seconds)
        }
        if let str = value as? String {
            let iso = ISO8601DateFormatter()
            if let d = iso.date(from: str) { return d }
        }
        return nil
    }
}

// MARK: - GSA Crypto Primitives (PBKDF2, AES-256-CBC, AES-GCM, HMAC)

private nonisolated enum GSACrypto {
    static func deriveSRPPassword(
        password: String,
        salt: Data,
        iterations: UInt32,
        protocolName: String
    ) throws -> Data {
        let sha256Digest = Data(SHA256.hash(data: Data(password.utf8)))

        let pbkdf2Input: Data
        switch protocolName {
        case "s2k":
            pbkdf2Input = sha256Digest
        case "s2k_fo":
            // Apple GSA `s2k_fo` feeds lowercase ASCII hex of SHA256(password) into PBKDF2
            let hex = sha256Digest.map { String(format: "%02x", $0) }.joined()
            pbkdf2Input = Data(hex.utf8)
        default:
            throw SideCoveAuthError.gsaProtocolError("Unsupported SRP password protocol '\(protocolName)'.")
        }

        var derived = Data(count: 32)
        let status = derived.withUnsafeMutableBytes { derivedBytes in
            pbkdf2Input.withUnsafeBytes { passBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.bindMemory(to: Int8.self).baseAddress,
                        pbkdf2Input.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBytes.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw SideCoveAuthError.cryptoError("PBKDF2 derivation failed (\(status)).")
        }
        return derived
    }

    static func createSessionSubkey(sessionKeyK: Data, label: String) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(label.utf8),
            using: SymmetricKey(data: sessionKeyK)
        )
        return Data(mac)
    }

    static func decryptSPD(encryptedSPD: Data, sessionKeyK: Data) throws -> [String: Any] {
        let key = createSessionSubkey(sessionKeyK: sessionKeyK, label: "extra data key:")
        let iv = Data(createSessionSubkey(sessionKeyK: sessionKeyK, label: "extra data iv:").prefix(kCCBlockSizeAES128))
        var decrypted = try aes256CBCDecrypt(ciphertext: encryptedSPD, key: key, iv: iv)

        // Prepend standard XML plist header if Apple omitted it in `spd`
        if let text = String(data: decrypted, encoding: .utf8),
           !text.contains("<?xml") && !text.contains("<plist") {
            let wrapped = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\">\(text)</plist>"
            decrypted = Data(wrapped.utf8)
        }

        guard let plist = try PropertyListSerialization.propertyList(from: decrypted, options: [], format: nil) as? [String: Any] else {
            throw SideCoveAuthError.gsaProtocolError("Could not decode decrypted spd plist.")
        }
        return plist
    }

    private static func aes256CBCDecrypt(ciphertext: Data, key: Data, iv: Data) throws -> Data {
        var outLength = 0
        var outData = Data(count: ciphertext.count + kCCBlockSizeAES128)
        let outCapacity = outData.count

        let status = outData.withUnsafeMutableBytes { outBytes in
            ciphertext.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress,
                            ciphertext.count,
                            outBytes.baseAddress,
                            outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw SideCoveAuthError.cryptoError("AES-256-CBC decryption failed (\(status)).")
        }
        outData.removeSubrange(outLength..<outData.count)
        return outData
    }

    static func createAppTokensChecksum(sk: Data, adsid: String, apps: [String]) -> Data {
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: sk))
        hmac.update(data: Data("apptokens".utf8))
        hmac.update(data: Data(adsid.utf8))
        for app in apps {
            hmac.update(data: Data(app.utf8))
        }
        return Data(hmac.finalize())
    }

    static func decryptAppTokenGCM(sk: Data, encryptedToken: Data) throws -> Data {
        guard encryptedToken.count >= 35 else {
            throw SideCoveAuthError.cryptoError("Encrypted app token blob is too short.")
        }
        let header = encryptedToken.prefix(3)
        guard header == Data("XYZ".utf8) else {
            throw SideCoveAuthError.cryptoError("Unexpected encrypted app token header.")
        }
        let nonce = try AES.GCM.Nonce(data: encryptedToken[3..<19])
        let ciphertext = encryptedToken[19..<(encryptedToken.count - 16)]
        let tag = encryptedToken.suffix(16)
        let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try AES.GCM.open(sealedBox, using: SymmetricKey(data: sk), authenticating: header)
    }
}

// MARK: - RFC 5054 2048-Bit SRP-6a Client (Apple GSA Variant)

private nonisolated struct SRP6aClient {
    struct HandshakeResult {
        let sessionKeyK: Data
        let m1: Data
        let expectedM2: Data
    }

    /// RFC 5054 2048-bit safe prime N.
    private static let primeHex =
        "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050" +
        "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50" +
        "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8" +
        "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B" +
        "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748" +
        "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6" +
        "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6" +
        "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73"

    private static let primeBytes = Data(hexString: primeHex)
    private static let primeN = BigUInt(bigEndianData: primeBytes)
    private static let generatorG = BigUInt(2)
    private static let generatorPadded = BigUInt(2).bigEndianData(paddedTo: 256)

    private let privateA: BigUInt
    let publicKeyA: Data

    init() {
        var randomBytes = Data(count: 32)
        _ = randomBytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 32, ptr.baseAddress!)
        }
        let a = BigUInt(bigEndianData: randomBytes)
        let bigA = BigUInt.modPow(Self.generatorG, a, Self.primeN)
        self.privateA = a
        self.publicKeyA = bigA.bigEndianData(paddedTo: 256)
    }

    func computeProof(
        username: String,
        derivedPassword: Data,
        salt: Data,
        serverPublicB: Data
    ) throws -> HandshakeResult {
        let bigB = BigUInt(bigEndianData: serverPublicB)
        guard !bigB.isZero, bigB < Self.primeN else {
            throw SideCoveAuthError.gsaProtocolError("Invalid server SRP ephemeral key B.")
        }

        let paddedB = bigB.bigEndianData(paddedTo: 256)

        // k = H(N || pad(g))
        let kHash = Data(SHA256.hash(data: Self.primeBytes + Self.generatorPadded))
        let k = BigUInt(bigEndianData: kHash)

        // u = H(pad(A) || pad(B))
        let uHash = Data(SHA256.hash(data: publicKeyA + paddedB))
        let u = BigUInt(bigEndianData: uHash)
        guard !u.isZero else {
            throw SideCoveAuthError.gsaProtocolError("Invalid SRP scrambling parameter u.")
        }

        // Apple GSA `no_username_in_x`: x = H(s || H(":" || derivedPassword))
        let identityHash = Data(SHA256.hash(data: Data(":".utf8) + derivedPassword))
        let xHash = Data(SHA256.hash(data: salt + identityHash))
        let x = BigUInt(bigEndianData: xHash)

        // S = (B - k * g^x mod N)^(a + u * x) mod N
        let gx = BigUInt.modPow(Self.generatorG, x, Self.primeN)
        let kgx = (k * gx) % Self.primeN
        let base: BigUInt = bigB >= kgx ? (bigB - kgx) : (Self.primeN + bigB - kgx)
        let exponent = privateA + (u * x)
        let sharedSecretS = BigUInt.modPow(base, exponent, Self.primeN)
        let sharedSecretBytes = sharedSecretS.bigEndianData(paddedTo: 256)

        // K = H(S)
        let sessionKeyK = Data(SHA256.hash(data: sharedSecretBytes))

        // M1 = H((H(N) XOR H(pad(g))) || H(username) || s || A || B || K)
        let hN = Data(SHA256.hash(data: Self.primeBytes))
        let hG = Data(SHA256.hash(data: Self.generatorPadded))
        let xorNG = Data(zip(hN, hG).map(^))
        let hUser = Data(SHA256.hash(data: Data(username.utf8)))

        var m1Input = Data()
        m1Input.append(xorNG)
        m1Input.append(hUser)
        m1Input.append(salt)
        m1Input.append(publicKeyA)
        m1Input.append(paddedB)
        m1Input.append(sessionKeyK)
        let m1 = Data(SHA256.hash(data: m1Input))

        // M2 = H(A || M1 || K)
        var m2Input = Data()
        m2Input.append(publicKeyA)
        m2Input.append(m1)
        m2Input.append(sessionKeyK)
        let expectedM2 = Data(SHA256.hash(data: m2Input))

        return HandshakeResult(sessionKeyK: sessionKeyK, m1: m1, expectedM2: expectedM2)
    }
}

// MARK: - Minimal Arbitrary-Precision Unsigned Integer (for RFC 5054 2048-bit SRP-6a)

private nonisolated struct BigUInt: Comparable {
    /// Little-endian 64-bit limbs with no trailing zeros.
    private var limbs: [UInt64]

    init(_ value: UInt64 = 0) {
        self.limbs = value == 0 ? [] : [value]
    }

    init(bigEndianData data: Data) {
        let bytes = Array(data.drop(while: { $0 == 0 }))
        guard !bytes.isEmpty else {
            self.limbs = []
            return
        }
        var result: [UInt64] = []
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 8)
            var word: UInt64 = 0
            for idx in start..<i {
                word = (word << 8) | UInt64(bytes[idx])
            }
            result.append(word)
            i = start
        }
        self.limbs = result
        normalize()
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let last = limbs.last else { return 0 }
        return (limbs.count - 1) * 64 + (64 - last.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let limbIndex = index / 64
        guard limbIndex < limbs.count else { return false }
        return ((limbs[limbIndex] >> (index % 64)) & 1) != 0
    }

    func bigEndianData(paddedTo byteCount: Int? = nil) -> Data {
        var bytes: [UInt8] = []
        for word in limbs.reversed() {
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8((word >> shift) & 0xFF))
            }
        }
        let trimmed = Array(bytes.drop(while: { $0 == 0 }))
        if let byteCount {
            if trimmed.count >= byteCount {
                return Data(trimmed.suffix(byteCount))
            }
            return Data(repeating: 0, count: byteCount - trimmed.count) + Data(trimmed)
        }
        return Data(trimmed.isEmpty ? [0] : trimmed)
    }

    private mutating func normalize() {
        while limbs.last == 0 {
            limbs.removeLast()
        }
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        let maxCount = max(lhs.limbs.count, rhs.limbs.count)
        var result: [UInt64] = []
        result.reserveCapacity(maxCount + 1)
        var carry: UInt64 = 0
        for i in 0..<maxCount {
            let a = i < lhs.limbs.count ? lhs.limbs[i] : 0
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (sum1, ov1) = a.addingReportingOverflow(b)
            let (sum2, ov2) = sum1.addingReportingOverflow(carry)
            result.append(sum2)
            carry = (ov1 ? 1 : 0) + (ov2 ? 1 : 0)
        }
        if carry > 0 {
            result.append(carry)
        }
        var out = BigUInt()
        out.limbs = result
        out.normalize()
        return out
    }

    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(lhs >= rhs)
        var result: [UInt64] = []
        result.reserveCapacity(lhs.limbs.count)
        var borrow: UInt64 = 0
        for i in 0..<lhs.limbs.count {
            let a = lhs.limbs[i]
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (diff1, ov1) = a.subtractingReportingOverflow(b)
            let (diff2, ov2) = diff1.subtractingReportingOverflow(borrow)
            result.append(diff2)
            borrow = (ov1 ? 1 : 0) + (ov2 ? 1 : 0)
        }
        var out = BigUInt()
        out.limbs = result
        out.normalize()
        return out
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.isZero || rhs.isZero { return BigUInt(0) }
        var result = [UInt64](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            let a = lhs.limbs[i]
            for j in 0..<rhs.limbs.count {
                let prod = a.multipliedFullWidth(by: rhs.limbs[j])
                let (s1, ov1) = result[i + j].addingReportingOverflow(prod.low)
                let (s2, ov2) = s1.addingReportingOverflow(carry)
                result[i + j] = s2
                carry = prod.high &+ (ov1 ? 1 : 0) &+ (ov2 ? 1 : 0)
            }
            result[i + rhs.limbs.count] &+= carry
        }
        var out = BigUInt()
        out.limbs = result
        out.normalize()
        return out
    }

    private func shiftedLeft(by bits: Int) -> BigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 64
        let bitShift = bits % 64
        var result = [UInt64](repeating: 0, count: limbs.count + wordShift + (bitShift > 0 ? 1 : 0))
        if bitShift == 0 {
            for i in 0..<limbs.count {
                result[i + wordShift] = limbs[i]
            }
        } else {
            var carry: UInt64 = 0
            for i in 0..<limbs.count {
                let w = limbs[i]
                result[i + wordShift] = (w << bitShift) | carry
                carry = w >> (64 - bitShift)
            }
            if carry != 0 {
                result[limbs.count + wordShift] = carry
            }
        }
        var out = BigUInt()
        out.limbs = result
        out.normalize()
        return out
    }

    private mutating func shiftRightOneBit() {
        var carry: UInt64 = 0
        for i in stride(from: limbs.count - 1, through: 0, by: -1) {
            let nextCarry = limbs[i] << 63
            limbs[i] = (limbs[i] >> 1) | carry
            carry = nextCarry
        }
        normalize()
    }

    static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(!rhs.isZero)
        if lhs < rhs { return lhs }
        var remainder = lhs
        let shift = remainder.bitWidth - rhs.bitWidth
        var divisor = rhs.shiftedLeft(by: shift)
        for _ in 0...shift {
            if remainder >= divisor {
                remainder = remainder - divisor
            }
            divisor.shiftRightOneBit()
        }
        return remainder
    }

    static func modPow(_ base: BigUInt, _ exponent: BigUInt, _ modulus: BigUInt) -> BigUInt {
        var result = BigUInt(1)
        var currentBase = base % modulus
        let totalBits = exponent.bitWidth
        for bitIndex in 0..<totalBits {
            if exponent.bit(at: bitIndex) {
                result = (result * currentBase) % modulus
            }
            currentBase = (currentBase * currentBase) % modulus
        }
        return result
    }
}

private extension Data {
    nonisolated init(hexString: String) {
        var data = Data()
        data.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let nextIndex = hexString.index(index, offsetBy: 2, limitedBy: hexString.endIndex) ?? hexString.endIndex
            if let byte = UInt8(hexString[index..<nextIndex], radix: 16) {
                data.append(byte)
            }
            index = nextIndex
        }
        self = data
    }
}
