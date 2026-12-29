//
//  SigningFlows.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Status Badges

struct OCSPStatusBadge: View {
    let status: OCSPStatus

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .checking:
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .foregroundStyle(.secondary)
            case .valid:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Valid")
                    .foregroundStyle(.green)
            case .revoked:
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                Text("Revoked")
                    .foregroundStyle(.red)
            case .error:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Check Failed")
                    .foregroundStyle(.orange)
            case .unknown:
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
                Text("Not Checked")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }
}

// MARK: - Apple ID Sign-In Sheet

@MainActor
@Observable
private final class NativeVerificationBridge {
    private var phoneContinuation: CheckedContinuation<Int64, Error>?
    private var codeContinuation: CheckedContinuation<String, Error>?

    func awaitPhoneSelection(onPrompt: @MainActor () -> Void) async throws -> Int64 {
        onPrompt()
        return try await withCheckedThrowingContinuation { continuation in
            phoneContinuation = continuation
        }
    }

    func submitPhoneSelection(_ phoneID: Int64) {
        let continuation = phoneContinuation
        phoneContinuation = nil
        continuation?.resume(returning: phoneID)
    }

    func awaitVerificationCode(onPrompt: @MainActor () -> Void) async throws -> String {
        onPrompt()
        return try await withCheckedThrowingContinuation { continuation in
            codeContinuation = continuation
        }
    }

    func submitVerificationCode(_ code: String) {
        let continuation = codeContinuation
        codeContinuation = nil
        continuation?.resume(returning: code)
    }

    func cancelAll() {
        let pendingPhone = phoneContinuation
        phoneContinuation = nil
        pendingPhone?.resume(throwing: CancellationError())

        let pendingCode = codeContinuation
        codeContinuation = nil
        pendingCode?.resume(throwing: CancellationError())
    }
}

struct AppleIDSignInSheet: View {
    private enum SignInStep {
        case credentials
        case nativeSelectPhone([TwoFactorPhoneOption])
        case nativeTwoFactorCode(viaSMS: Bool)
        case remoteTwoFactor(TwoFactorChallenge)
    }

    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss

    @State private var appleID = ""
    @State private var password = ""
    @State private var twoFactorCode = ""
    @State private var step: SignInStep = .credentials
    @State private var usedSMS = false
    @State private var isSubmitting = false
    @State private var statusMessage = ""
    @State private var errorMessage: String?
    @State private var showSwitchToNativeHint = false
    @State private var nativeBridge = NativeVerificationBridge()
    @State private var activeTask: Task<Void, Never>?

    private var navigationTitle: String {
        switch step {
        case .credentials:
            "Sign In with Apple ID"
        case .nativeSelectPhone:
            "Choose Phone Number"
        case .nativeTwoFactorCode, .remoteTwoFactor:
            "Two-Factor Verification"
        }
    }

    var body: some View {
        NavigationStack {
            List {
                switch step {
                case .credentials:
                    credentialsSections
                case .nativeSelectPhone(let phones):
                    phoneSelectionSections(phones: phones)
                case .nativeTwoFactorCode(let viaSMS):
                    nativeTwoFactorSections(viaSMS: viaSMS)
                case .remoteTwoFactor(let challenge):
                    remoteTwoFactorSections(challenge: challenge)
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelInFlightSignIn()
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSubmitting)
        .onDisappear {
            cancelInFlightSignIn()
        }
    }

    @ViewBuilder
    private var credentialsSections: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .frame(width: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Developer Authentication")
                        .font(.headline)
                    Text("Authenticates directly with Apple GrandSlam (SRP-6a) and syncs your team, tier, and registered App IDs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }

        Section {
            TextField("Apple ID (Email)", text: $appleID)
                .keyboardType(.emailAddress)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(isSubmitting)

            SecureField("Password", text: $password)
                .textContentType(.password)
                .disabled(isSubmitting)
        } header: {
            Text("Credentials")
        } footer: {
            Text("Your password is used only for the SRP-6a handshake and is never saved to disk. Session tokens are stored in the iOS Keychain.")
        }

        Section {
            NavigationLink {
                AnisetteSettingsView()
            } label: {
                LabeledContent("Anisette Engine", value: signingStore.anisetteSettingsSummary)
            }
        } header: {
            Text("Anisette")
        }

        if let errorMessage {
            Section {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)

                if showSwitchToNativeHint && signingStore.anisetteConfig.mode != .nativeOnDevice {
                    Button {
                        signingStore.switchToNativeAnisette()
                        self.errorMessage = nil
                        self.showSwitchToNativeHint = false
                    } label: {
                        Label("Switch to On-Device Anisette (apple-auth)", systemImage: "cpu")
                            .font(.subheadline.weight(.medium))
                    }
                }
            }
        }

        Section {
            Button {
                startCredentialsSignIn()
            } label: {
                HStack {
                    Spacer()
                    if isSubmitting {
                        ProgressView()
                            .padding(.trailing, 6)
                        Text(statusMessage.isEmpty ? "Signing In…" : statusMessage)
                    } else {
                        Text("Sign In")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(isSubmitting || appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
        }
    }

    @ViewBuilder
    private func phoneSelectionSections(phones: [TwoFactorPhoneOption]) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "message.badge.filled.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .frame(width: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("SMS Verification Required")
                        .font(.headline)
                    Text("Select a trusted phone number to receive a 6-digit verification code from Apple.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }

        Section {
            ForEach(phones) { phone in
                Button {
                    usedSMS = true
                    isSubmitting = true
                    statusMessage = "Sending SMS verification code…"
                    nativeBridge.submitPhoneSelection(phone.id)
                } label: {
                    HStack {
                        Label(phone.displayNumber, systemImage: "phone.fill")
                            .foregroundStyle(.primary)
                        Spacer()
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .disabled(isSubmitting)
            }
        } header: {
            Text("Trusted Phone Numbers")
        }
    }

    @ViewBuilder
    private func nativeTwoFactorSections(viaSMS: Bool) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .frame(width: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Verification Code Sent")
                        .font(.headline)
                    Text(
                        viaSMS
                            ? "Enter the 6-digit SMS code sent to your trusted phone number for \(appleID)."
                            : "Enter the 6-digit code sent to your trusted Apple devices for \(appleID)."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }

        Section {
            TextField("6-Digit Code", text: $twoFactorCode)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.title3.monospacedDigit())
                .disabled(isSubmitting)
        } header: {
            Text("Verification Code")
        }

        if let errorMessage {
            Section {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }

        Section {
            Button {
                isSubmitting = true
                errorMessage = nil
                statusMessage = "Verifying code & signing in…"
                nativeBridge.submitVerificationCode(twoFactorCode)
            } label: {
                HStack {
                    Spacer()
                    if isSubmitting {
                        ProgressView()
                            .padding(.trailing, 6)
                        Text(statusMessage.isEmpty ? "Verifying…" : statusMessage)
                    } else {
                        Text("Verify & Sign In")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(isSubmitting || twoFactorCode.filter(\.isNumber).count != 6)
        }
    }

    @ViewBuilder
    private func remoteTwoFactorSections(challenge: TwoFactorChallenge) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .frame(width: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Verification Code Sent")
                        .font(.headline)
                    Text("Enter the 6-digit code sent to your trusted Apple devices for \(challenge.appleID).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }

        Section {
            TextField("6-Digit Code", text: $twoFactorCode)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.title3.monospacedDigit())
                .disabled(isSubmitting)
        } header: {
            Text("Verification Code")
        }

        if let errorMessage {
            Section {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }

        Section {
            Button {
                activeTask = Task {
                    await submitRemoteTwoFactor(challenge: challenge)
                }
            } label: {
                HStack {
                    Spacer()
                    if isSubmitting {
                        ProgressView()
                            .padding(.trailing, 6)
                        Text(statusMessage.isEmpty ? "Verifying…" : statusMessage)
                    } else {
                        Text("Verify & Sign In")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(isSubmitting || twoFactorCode.filter(\.isNumber).count != 6)

            Button("Resend Code") {
                activeTask = Task {
                    await resendRemoteCode(challenge: challenge)
                }
            }
            .disabled(isSubmitting)
        }
    }

    private func startCredentialsSignIn() {
        activeTask?.cancel()
        activeTask = Task {
            if signingStore.anisetteConfig.mode == .nativeOnDevice {
                await submitNativeSignIn()
            } else {
                await submitRemoteCredentials()
            }
        }
    }

    private func submitNativeSignIn() async {
        isSubmitting = true
        errorMessage = nil
        showSwitchToNativeHint = false
        usedSMS = false
        statusMessage = "Connecting to Apple (On-Device ADI)…"

        let bridge = nativeBridge
        do {
            _ = try await signingStore.signInWithNativeAnisette(
                appleID: appleID,
                password: password,
                statusHandler: { status in
                    statusMessage = status
                },
                selectPhone: { phones in
                    try await MainActor.run {
                        bridge
                    }.awaitPhoneSelection {
                        step = .nativeSelectPhone(phones)
                        isSubmitting = false
                        errorMessage = nil
                    }
                },
                requestCode: {
                    try await MainActor.run {
                        bridge
                    }.awaitVerificationCode {
                        step = .nativeTwoFactorCode(viaSMS: usedSMS)
                        twoFactorCode = ""
                        isSubmitting = false
                        errorMessage = nil
                    }
                }
            )
            isSubmitting = false
            dismiss()
        } catch let authError as SideCoveAuthError where authError.isCancelled {
            isSubmitting = false
        } catch is CancellationError {
            isSubmitting = false
        } catch {
            isSubmitting = false
            step = .credentials
            errorMessage = error.localizedDescription
        }
    }

    private func submitRemoteCredentials() async {
        isSubmitting = true
        errorMessage = nil
        showSwitchToNativeHint = false
        statusMessage = "Connecting…"
        defer { isSubmitting = false }

        do {
            let outcome = try await signingStore.beginAppleIDSignIn(
                appleID: appleID,
                password: password
            ) { status in
                statusMessage = status
            }

            switch outcome {
            case .signedIn:
                dismiss()
            case .requiresTwoFactor(let challenge):
                step = .remoteTwoFactor(challenge)
                twoFactorCode = ""
            }
        } catch let authError as SideCoveAuthError {
            errorMessage = authError.localizedDescription
            showSwitchToNativeHint = authError.isEnvironmentMismatch
                || signingStore.anisetteConfig.mode == .remoteV3
        } catch {
            errorMessage = error.localizedDescription
            showSwitchToNativeHint = signingStore.anisetteConfig.mode == .remoteV3
        }
    }

    private func submitRemoteTwoFactor(challenge: TwoFactorChallenge) async {
        isSubmitting = true
        errorMessage = nil
        statusMessage = "Verifying…"
        defer { isSubmitting = false }

        do {
            _ = try await signingStore.completeTwoFactorSignIn(
                challenge: challenge,
                code: twoFactorCode
            ) { status in
                statusMessage = status
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func resendRemoteCode(challenge: TwoFactorChallenge) async {
        isSubmitting = true
        errorMessage = nil
        statusMessage = "Requesting new code…"
        defer { isSubmitting = false }

        do {
            let updated = try await signingStore.resendTwoFactorCode(challenge: challenge)
            step = .remoteTwoFactor(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func cancelInFlightSignIn() {
        nativeBridge.cancelAll()
        activeTask?.cancel()
        activeTask = nil
    }
}

private extension SideCoveAuthError {
    var isCancelled: Bool {
        if case .cancelled = self { return true }
        return false
    }
}

// MARK: - Certificate (.p12 + .mobileprovision) Import Sheet

struct ImportCertificateSheet: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss

    @State private var p12URL: URL?
    @State private var provisionURL: URL?
    @State private var password = ""
    @State private var isPickingP12 = false
    @State private var isPickingProvision = false
    @State private var preview: CertificateImportPreview?
    @State private var previewError: String?
    @State private var isImporting = false
    @State private var importError: String?

    private static var p12ContentTypes: [UTType] {
        var types: [UTType] = [.pkcs12]
        if let p12 = UTType(filenameExtension: "p12") {
            types.append(p12)
        }
        if let pfx = UTType(filenameExtension: "pfx") {
            types.append(pfx)
        }
        types.append(.data)
        return types
    }

    private static var mobileProvisionContentTypes: [UTType] {
        var types: [UTType] = []
        if let mp = UTType(filenameExtension: "mobileprovision") {
            types.append(mp)
        }
        types.append(.data)
        return types
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        isPickingP12 = true
                    } label: {
                        HStack {
                            Label("Certificate (.p12)", systemImage: "key.fill")
                            Spacer()
                            Text(p12URL?.lastPathComponent ?? "Choose File")
                                .foregroundStyle(p12URL == nil ? .secondary : .primary)
                                .lineLimit(1)
                        }
                    }

                    Button {
                        isPickingProvision = true
                    } label: {
                        HStack {
                            Label("Provisioning Profile", systemImage: "doc.text.fill")
                            Spacer()
                            Text(provisionURL?.lastPathComponent ?? "Choose File")
                                .foregroundStyle(provisionURL == nil ? .secondary : .primary)
                                .lineLimit(1)
                        }
                    }

                    SecureField("Certificate Password (optional)", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Signing Files")
                } footer: {
                    Text("Select a matching .p12 signing certificate and .mobileprovision profile. The password is saved securely in the iOS Keychain.")
                }

                if let preview {
                    Section {
                        LabeledContent("Certificate", value: preview.identity.leafCertificate.commonName)
                        LabeledContent("Profile", value: preview.profile.name)
                        LabeledContent("Team", value: "\(preview.profile.teamName) (\(preview.profile.teamID))")
                        LabeledContent("Type", value: preview.profile.provisionsAllDevices ? "Enterprise / Universal" : (preview.profile.getTaskAllow ? "Development" : "Ad-Hoc / Distribution"))
                        LabeledContent("Expires", value: preview.profile.expirationDate.formatted(date: .abbreviated, time: .omitted))
                        LabeledContent("JIT (get-task-allow)", value: preview.profile.getTaskAllow ? "Enabled" : "Not Present")

                        if preview.matchesProfile {
                            Label("Certificate matches provisioning profile", systemImage: "checkmark.seal.fill")
                                .font(.footnote)
                                .foregroundStyle(.green)
                        } else {
                            Label("Certificate does not match DeveloperCertificates in this provisioning profile", systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    } header: {
                        Text("Certificate Preview")
                    }
                } else if let previewError {
                    Section {
                        Label(previewError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                if let importError {
                    Section {
                        Label(importError, systemImage: "xmark.octagon.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task {
                            await performImport()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isImporting {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("Importing & Checking OCSP…")
                            } else {
                                Text("Import Certificate")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isImporting || p12URL == nil || provisionURL == nil)
                }
            }
            .navigationTitle("Import Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isImporting)
                }
            }
            .fileImporter(
                isPresented: $isPickingP12,
                allowedContentTypes: Self.p12ContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleFileSelection(result, target: .p12)
            }
            .fileImporter(
                isPresented: $isPickingProvision,
                allowedContentTypes: Self.mobileProvisionContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleFileSelection(result, target: .provision)
            }
            .onChange(of: password) { _, _ in
                refreshPreview()
            }
        }
        .interactiveDismissDisabled(isImporting)
    }

    private enum PickTarget {
        case p12
        case provision
    }

    private func handleFileSelection(_ result: Result<[URL], Error>, target: PickTarget) {
        switch result {
        case .success(let urls):
            guard let selected = urls.first else { return }
            switch target {
            case .p12: p12URL = selected
            case .provision: provisionURL = selected
            }
            importError = nil
            refreshPreview()
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    private func refreshPreview() {
        guard let p12URL, let provisionURL else {
            preview = nil
            previewError = nil
            return
        }

        do {
            preview = try signingStore.previewCertificateImport(
                p12URL: p12URL,
                provisionURL: provisionURL,
                password: password
            )
            previewError = nil
        } catch {
            preview = nil
            previewError = error.localizedDescription
        }
    }

    private func performImport() async {
        guard let p12URL, let provisionURL else { return }
        isImporting = true
        importError = nil
        defer { isImporting = false }

        do {
            _ = try await signingStore.importCertificate(
                p12URL: p12URL,
                provisionURL: provisionURL,
                password: password
            )
            dismiss()
        } catch {
            importError = error.localizedDescription
        }
    }
}

// MARK: - Apple ID Account Detail View

struct AppleIDAccountDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss

    let accountID: UUID
    @State private var isRefreshing = false
    @State private var refreshError: String?

    private var account: AppleIDAccount? {
        signingStore.appleAccounts.first { $0.id == accountID }
    }

    var body: some View {
        List {
            if let account {
                Section {
                    LabeledContent("Apple ID", value: account.appleID)
                    if let fullName = account.fullName {
                        LabeledContent("Name", value: fullName)
                    }
                    LabeledContent("Account Tier", value: account.accountTier.displayName)
                    LabeledContent("Team Name", value: account.teamName ?? "—")
                    LabeledContent("Team ID", value: account.teamID ?? "—")
                    LabeledContent("Active App Slots", value: signingStore.activeAppSlotsSummary(for: account))
                    LabeledContent("Registered App IDs", value: account.appIDsSummary)
                    if let synced = account.lastSyncedAt {
                        LabeledContent("Last Synced", value: synced.formatted(date: .abbreviated, time: .shortened))
                    }
                } header: {
                    Text("Account Details")
                }

                if let refreshError {
                    Section {
                        Label(refreshError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    if signingStore.activeAppleAccount?.id != account.id {
                        Button {
                            signingStore.setActiveAppleID(id: account.id)
                        } label: {
                            Label("Set as Active Apple ID", systemImage: "checkmark.circle")
                        }
                    }

                    Button {
                        Task {
                            await refreshAccount(id: account.id)
                        }
                    } label: {
                        HStack {
                            Label("Refresh Developer Portal", systemImage: "arrow.clockwise")
                            if isRefreshing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isRefreshing)
                }

                Section {
                    if account.registeredAppIDs.isEmpty {
                        Text("No registered App IDs reported by Apple Developer Portal.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(account.registeredAppIDs) { appID in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(appID.name)
                                    .font(.subheadline.weight(.medium))
                                Text(appID.bundleIdentifier)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                if let expiry = appID.expirationDate {
                                    Text("Expires \(expiry.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("Registered App IDs (\(account.registeredAppIDsCount))")
                }

                Section {
                    NavigationLink {
                        AppleIDCertificateManagementView(accountID: account.id)
                    } label: {
                        Label("Manage Certificates (Create, Revoke, Export)", systemImage: "checkmark.seal.text.page")
                    }

                    if account.developmentCertificates.isEmpty {
                        Text("No development certificates found on this team.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(account.developmentCertificates) { cert in
                            NavigationLink {
                                AppleIDCertificateManagementView(accountID: account.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(cert.name)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        if signingStore.hasLocalPrivateKey(for: account.id, serialNumber: cert.serialNumber) {
                                            Text("Local Key")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.green.opacity(0.15), in: Capsule())
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    Text("Serial: \(cert.serialNumber)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    if let expiry = cert.expirationDate {
                                        Text("Expires \(expiry.formatted(date: .abbreviated, time: .omitted))")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                } header: {
                    Text("Portal Certificates (\(account.developmentCertificates.count))")
                }

                Section {
                    Button(role: .destructive) {
                        signingStore.signOutAppleID(id: account.id)
                        dismiss()
                    } label: {
                        Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } else {
                ContentUnavailableView("Account Removed", systemImage: "person.slash")
            }
        }
        .navigationTitle(account?.displayTitle ?? "Apple ID")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func refreshAccount(id: UUID) async {
        isRefreshing = true
        refreshError = nil
        defer { isRefreshing = false }

        do {
            try await signingStore.refreshAppleIDAccount(id: id)
        } catch {
            refreshError = error.localizedDescription
        }
    }
}

// MARK: - Certificate Detail View

struct CertificateDetailView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss

    let certificateID: UUID

    @State private var exportDocument: SigningBinaryFileDocument?
    @State private var exportContentType: UTType = .data
    @State private var exportFilename = ""
    @State private var isShowingExporter = false
    @State private var exportError: String?

    private var certificate: SigningCertificate? {
        signingStore.certificates.first { $0.id == certificateID }
    }

    var body: some View {
        List {
            if let cert = certificate {
                Section {
                    LabeledContent("Common Name", value: cert.certificateCommonName)
                    LabeledContent("Team Name", value: cert.teamName)
                    LabeledContent("Team ID", value: cert.teamID)
                    LabeledContent("Distribution", value: cert.distributionTypeLabel)
                    LabeledContent("Expires", value: cert.expirationSummary)
                    LabeledContent("JIT (get-task-allow)", value: cert.getTaskAllow ? "Enabled" : "Not Present")
                } header: {
                    Text("Overview")
                }

                Section {
                    HStack {
                        Text("OCSP Status")
                        Spacer()
                        OCSPStatusBadge(status: cert.ocspStatus)
                    }

                    if let detail = cert.ocspStatus.detailDescription {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let ocspURL = cert.ocspURL {
                        LabeledContent("Responder", value: ocspURL)
                    }

                    if let lastCheck = cert.lastOCSPCheck {
                        LabeledContent("Last Checked", value: lastCheck.formatted(date: .abbreviated, time: .shortened))
                    }

                    Button {
                        Task {
                            await signingStore.recheckOCSP(for: cert.id)
                        }
                    } label: {
                        Label("Recheck OCSP Status", systemImage: "arrow.clockwise")
                    }
                    .disabled(cert.ocspStatus == .checking)
                } header: {
                    Text("Revocation Check")
                }

                Section {
                    LabeledContent("Profile Name", value: cert.profileName)
                    LabeledContent("App ID Name", value: cert.appIDName)
                    LabeledContent("Profile Match", value: cert.certificateMatchesProfile ? "Verified" : "Mismatch")
                    LabeledContent(
                        "Provisioned Devices",
                        value: cert.provisionsAllDevices ? "All Devices" : "\(cert.provisionedDeviceCount)"
                    )
                    LabeledContent("PPQ Check", value: cert.ppqCheck ? "Required" : "Not Set")
                    LabeledContent("Profile UUID", value: cert.profileUUID)
                } header: {
                    Text("Provisioning Profile")
                }

                Section {
                    LabeledContent("Issuer", value: cert.certificateIssuer)
                    LabeledContent("Serial Number", value: cert.certificateSerialNumber)
                    if let notBefore = cert.certificateNotBefore {
                        LabeledContent("Issued", value: notBefore.formatted(date: .abbreviated, time: .omitted))
                    }
                    if let notAfter = cert.certificateNotAfter {
                        LabeledContent("Cert Expires", value: notAfter.formatted(date: .abbreviated, time: .omitted))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA-256 Fingerprint")
                            .font(.subheadline)
                        Text(cert.certificateSHA256Fingerprint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("X.509 Metadata")
                }

                Section {
                    Button {
                        exportImportedFile(kind: .p12, certID: cert.id)
                    } label: {
                        Label("Export Certificate (.p12)", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        exportImportedFile(kind: .mobileProvision, certID: cert.id)
                    } label: {
                        Label("Export Provisioning Profile (.mobileprovision)", systemImage: "doc.badge.arrow.up")
                    }
                } header: {
                    Text("Export")
                }

                Section {
                    if signingStore.activeCertificate?.id != cert.id {
                        Button {
                            signingStore.setActiveCertificate(id: cert.id)
                        } label: {
                            Label("Set as Active Certificate", systemImage: "checkmark.circle")
                        }
                    }

                    Button(role: .destructive) {
                        signingStore.removeCertificate(id: cert.id)
                        dismiss()
                    } label: {
                        Label("Remove Certificate", systemImage: "trash")
                    }
                }
            } else {
                ContentUnavailableView("Certificate Removed", systemImage: "doc.badge.ellipsis")
            }
        }
        .navigationTitle(certificate?.displayName ?? "Certificate")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(
            isPresented: $isShowingExporter,
            document: exportDocument,
            contentType: exportContentType,
            defaultFilename: exportFilename
        ) { result in
            if case .failure(let error) = result {
                exportError = error.localizedDescription
            }
        }
        .alert(
            "Export Error",
            isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    private enum ImportedExportKind {
        case p12
        case mobileProvision
    }

    private func exportImportedFile(kind: ImportedExportKind, certID: UUID) {
        do {
            let files = try signingStore.exportImportedCertificateFiles(for: certID)
            switch kind {
            case .p12:
                exportDocument = SigningBinaryFileDocument(data: files.p12Data)
                exportContentType = .pkcs12
                exportFilename = files.p12Filename
            case .mobileProvision:
                exportDocument = SigningBinaryFileDocument(data: files.provisionData)
                exportContentType = SigningBinaryFileDocument.mobileProvisionUTType
                exportFilename = files.provisionFilename
            }
            isShowingExporter = true
        } catch {
            exportError = error.localizedDescription
        }
    }
}

// MARK: - Anisette Engine Configuration View

struct AnisetteSettingsView: View {
    @Environment(SigningStore.self) private var signingStore
    @State private var customURLText = ""
    @State private var isWorking = false
    @State private var actionMessage: String?
    @State private var actionIsError = false

    var body: some View {
        @Bindable var store = signingStore

        List {
            Section {
                Picker("Anisette Engine", selection: $store.anisetteConfig.mode) {
                    ForEach(AnisetteEngineMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Engine Mode")
            } footer: {
                if signingStore.anisetteConfig.mode == .nativeOnDevice {
                    Text("Runs Apple's Mac ADI authentication engine directly on your device using the MIT-licensed apple-auth library—no external Anisette server required and immune to shared-server -29004 rejections.")
                } else {
                    Text("Remote Anisette v3 provisions a per-server ADI identity (adi.pb) stored in your Keychain—compatible with SideStore and community v3 servers.")
                }
            }

            if let actionMessage {
                Section {
                    Label(
                        actionMessage,
                        systemImage: actionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(actionIsError ? .red : .green)
                }
            }

            if signingStore.anisetteConfig.mode == .nativeOnDevice {
                Section {
                    if let summary = signingStore.nativeDeviceSummary {
                        LabeledContent("Status", value: summary.isProvisioned ? "Provisioned" : "Ready (Auto-Provisions)")
                        LabeledContent("Virtual Machine", value: summary.modelDescription)
                        LabeledContent("OS Profile", value: summary.osDescription)
                        if summary.serialNumber != nil {
                            LabeledContent("Serial", value: summary.maskedSerial)
                        }
                        if let provisionedAt = summary.provisionedAt {
                            LabeledContent("Provisioned On", value: provisionedAt.formatted(date: .abbreviated, time: .shortened))
                        }
                    } else {
                        LabeledContent("Status", value: "Initializing…")
                    }

                    Button {
                        Task {
                            await provisionNative()
                        }
                    } label: {
                        HStack {
                            Label("Provision On-Device ADI Now", systemImage: "bolt.shield.fill")
                            if isWorking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isWorking)

                    Button("Reset On-Device ADI", role: .destructive) {
                        Task {
                            await resetNative()
                        }
                    }
                    .disabled(isWorking)
                } header: {
                    Text("On-Device Identity (Mac ADI)")
                } footer: {
                    Text("Resetting generates a fresh virtual Mac identity and clears local ADI state. Existing accounts may need to sign in again.")
                }
            } else {
                Section {
                    ForEach(AnisetteServerPreset.presets) { preset in
                        Button {
                            var updated = signingStore.anisetteConfig
                            updated.serverURL = preset.urlString
                            signingStore.updateAnisetteConfiguration(updated)
                            customURLText = preset.urlString
                            actionMessage = nil
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(preset.urlString)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text(preset.notes)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                if signingStore.anisetteConfig.serverURL.caseInsensitiveCompare(preset.urlString) == .orderedSame {
                                    Image(systemName: "checkmark")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.tint)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("Anisette v3 Servers")
                }

                Section {
                    TextField("https://new.ani.sidestore.io", text: $customURLText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button("Use Custom Server URL") {
                        let trimmed = customURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        var updated = signingStore.anisetteConfig
                        updated.serverURL = trimmed
                        signingStore.updateAnisetteConfiguration(updated)
                        actionMessage = nil
                    }
                    .disabled(customURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Custom Server")
                }

                Section {
                    LabeledContent(
                        "Provisioning Status",
                        value: signingStore.isAnisetteProvisionedForCurrentServer ? "Provisioned" : "Not Provisioned"
                    )
                    if let state = signingStore.anisetteProvisioningState {
                        LabeledContent("Provisioned On", value: state.provisionedAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Device ID", value: String(state.deviceID.prefix(8)) + "…")
                        LabeledContent("Routing Info", value: state.routingInfo)
                    }

                    Button {
                        Task {
                            await testRemoteServer()
                        }
                    } label: {
                        HStack {
                            Label("Test & Provision Server", systemImage: "network")
                            if isWorking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isWorking)

                    Button("Reset Server ADI Provisioning", role: .destructive) {
                        signingStore.resetAnisetteProvisioning()
                        actionMessage = "Cleared cached ADI state for this server."
                        actionIsError = false
                    }
                    .disabled(isWorking || !signingStore.isAnisetteProvisionedForCurrentServer)
                } header: {
                    Text("Device Identity (adi.pb)")
                }
            }
        }
        .navigationTitle("Anisette Engine")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            customURLText = signingStore.anisetteConfig.serverURL
            Task {
                await signingStore.refreshNativeDeviceSummary()
            }
        }
    }

    private func provisionNative() async {
        isWorking = true
        actionMessage = nil
        defer { isWorking = false }

        do {
            try await signingStore.provisionNativeAnisette()
            actionMessage = "On-device Mac ADI provisioned with Apple."
            actionIsError = false
        } catch {
            actionMessage = error.localizedDescription
            actionIsError = true
        }
    }

    private func resetNative() async {
        isWorking = true
        actionMessage = nil
        defer { isWorking = false }

        do {
            try await signingStore.resetNativeAnisette()
            actionMessage = "On-device ADI identity reset."
            actionIsError = false
        } catch {
            actionMessage = error.localizedDescription
            actionIsError = true
        }
    }

    private func testRemoteServer() async {
        isWorking = true
        actionMessage = nil
        defer { isWorking = false }

        do {
            try await signingStore.testAndProvisionRemoteServer()
            actionMessage = "Remote Anisette v3 server provisioned and returned valid headers."
            actionIsError = false
        } catch {
            actionMessage = error.localizedDescription
            actionIsError = true
        }
    }
}

// MARK: - Settings Management Subpages

struct AppleIDsManagementView: View {
    @Environment(SigningStore.self) private var signingStore
    @State private var isShowingSignInSheet = false

    var body: some View {
        List {
            if signingStore.appleAccounts.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Apple IDs Signed In", systemImage: "person.crop.circle.badge.key")
                    } description: {
                        Text("Sign in with one or more free or paid Apple Developer accounts for automatic signing and App ID tracking.")
                    } actions: {
                        Button("Sign In with Apple ID") {
                            isShowingSignInSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(signingStore.appleAccounts) { account in
                        NavigationLink {
                            AppleIDAccountDetailView(accountID: account.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.crop.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.blue)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(account.displayTitle)
                                            .font(.subheadline.weight(.medium))
                                        if signingStore.activeAppleAccount?.id == account.id {
                                            Text("Active")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.blue.opacity(0.15), in: Capsule())
                                                .foregroundStyle(.blue)
                                        }
                                    }
                                    Text("\(account.accountTier.shortBadge) • Team \(account.teamID ?? "—") • \(account.appIDsSummary) App IDs")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Sign Out", role: .destructive) {
                                signingStore.signOutAppleID(id: account.id)
                            }
                        }
                    }
                } header: {
                    Text("Connected Accounts")
                }

                Section {
                    Button {
                        isShowingSignInSheet = true
                    } label: {
                        Label("Add Another Apple ID", systemImage: "person.badge.plus")
                    }
                }
            }
        }
        .navigationTitle("Apple IDs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingSignInSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Sign In with Apple ID")
            }
        }
        .sheet(isPresented: $isShowingSignInSheet) {
            AppleIDSignInSheet()
        }
    }
}

struct CertificatesManagementView: View {
    @Environment(SigningStore.self) private var signingStore
    @State private var isShowingImportSheet = false

    var body: some View {
        List {
            if !signingStore.appleAccounts.isEmpty {
                Section {
                    ForEach(signingStore.appleAccounts) { account in
                        NavigationLink {
                            AppleIDCertificateManagementView(accountID: account.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.badge.shield.checkmark.fill")
                                    .font(.title2)
                                    .foregroundStyle(.blue)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayTitle)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("\(account.developmentCertificates.count) Portal Certificate\(account.developmentCertificates.count == 1 ? "" : "s") • Team \(account.teamID ?? "—")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("Apple ID Portal Certificates")
                } footer: {
                    Text("Create new Apple Development certificates, revoke existing ones, and export .p12 or .mobileprovision files.")
                }
            }

            if signingStore.certificates.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Certificates Imported", systemImage: "checkmark.seal")
                    } description: {
                        Text("Import a .p12 certificate and matching .mobileprovision profile to sign apps on-device.")
                    } actions: {
                        Button("Import .p12 & Profile") {
                            isShowingImportSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                } header: {
                    if !signingStore.appleAccounts.isEmpty {
                        Text("Imported Certificates (.p12)")
                    }
                }
            } else {
                Section {
                    ForEach(signingStore.certificates) { cert in
                        NavigationLink {
                            CertificateDetailView(certificateID: cert.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: cert.ocspStatus.isRevoked ? "xmark.seal.fill" : "checkmark.seal.fill")
                                    .font(.title2)
                                    .foregroundStyle(cert.ocspStatus.isRevoked ? .red : (cert.isExpired ? .orange : .indigo))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(cert.displayName)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        if signingStore.activeCertificate?.id == cert.id {
                                            Text("Active")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.indigo.opacity(0.15), in: Capsule())
                                                .foregroundStyle(.indigo)
                                        }
                                    }
                                    Text("\(cert.profileName) • \(cert.ocspStatus.displayLabel) • \(cert.expirationSummary)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Delete", role: .destructive) {
                                signingStore.removeCertificate(id: cert.id)
                            }
                        }
                    }
                } header: {
                    Text("Imported Certificates")
                }

                Section {
                    Button {
                        isShowingImportSheet = true
                    } label: {
                        Label("Import .p12 & Profile", systemImage: "doc.badge.plus")
                    }
                }
            }
        }
        .navigationTitle("Certificates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingImportSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Import Certificate")
            }
        }
        .sheet(isPresented: $isShowingImportSheet) {
            ImportCertificateSheet()
        }
    }
}

// MARK: - Binary FileDocument for .p12 and .mobileprovision Export

nonisolated struct SigningBinaryFileDocument: FileDocument {
    static let mobileProvisionUTType: UTType = UTType(filenameExtension: "mobileprovision") ?? .data
    static var readableContentTypes: [UTType] {
        [.pkcs12, mobileProvisionUTType, .data]
    }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - Apple ID Portal Certificate Management View

struct AppleIDCertificateManagementView: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(RPPairingStore.self) private var pairingStore

    let accountID: UUID

    @State private var isRefreshing = false
    @State private var revokingSerial: String?
    @State private var certPendingRevocation: PortalCertificateSummary?
    @State private var isShowingCreateSheet = false
    @State private var certForP12Export: PortalCertificateSummary?
    @State private var isShowingProvisionExportSheet = false
    @State private var noLocalKeyNoticeCert: PortalCertificateSummary?
    @State private var statusBanner: String?
    @State private var errorMessage: String?

    private var account: AppleIDAccount? {
        signingStore.appleAccounts.first { $0.id == accountID }
    }

    var body: some View {
        List {
            if let account {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "person.badge.shield.checkmark.fill")
                            .font(.title2)
                            .foregroundStyle(.blue)
                            .frame(width: 34)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(account.displayTitle)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(account.accountTier.shortBadge)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.blue.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.blue)
                            }
                            Text("\(account.appleID) • Team \(account.teamID ?? "—")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }

                if let statusBanner {
                    Section {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        isShowingCreateSheet = true
                    } label: {
                        Label("Create New Development Certificate", systemImage: "plus.circle.fill")
                    }
                    .disabled(isRefreshing || revokingSerial != nil)

                    Button {
                        isShowingProvisionExportSheet = true
                    } label: {
                        Label("Export Provisioning Profile (.mobileprovision)", systemImage: "doc.badge.arrow.up")
                    }
                    .disabled(isRefreshing || revokingSerial != nil)
                } header: {
                    Text("Actions")
                } footer: {
                    Text("Creating a certificate in SideCove generates an RSA-2048 private key in your iOS Keychain so you can export it as a .p12 file anytime.")
                }

                Section {
                    if account.developmentCertificates.isEmpty {
                        ContentUnavailableView {
                            Label("No Portal Certificates", systemImage: "checkmark.seal")
                        } description: {
                            Text("Create a new Apple Development certificate to sign apps and export .p12 files.")
                        } actions: {
                            Button("Create Certificate") {
                                isShowingCreateSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(account.developmentCertificates) { cert in
                            portalCertificateRow(cert: cert, account: account)
                                .swipeActions(edge: .trailing) {
                                    Button("Revoke", role: .destructive) {
                                        certPendingRevocation = cert
                                    }
                                    .disabled(revokingSerial != nil)
                                }
                        }
                    }
                } header: {
                    Text("Apple Developer Certificates (\(account.developmentCertificates.count))")
                } footer: {
                    Text("Apple enforces a limit on active development certificates per team (typically 2 for free accounts). Revoke unused certificates before creating new ones if you hit the limit.")
                }
            } else {
                ContentUnavailableView("Account Signed Out", systemImage: "person.slash")
            }
        }
        .navigationTitle("Manage Certificates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task {
                        await refreshPortal()
                    }
                } label: {
                    if isRefreshing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isRefreshing)
                .accessibilityLabel("Refresh Certificates")

                Button {
                    isShowingCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(account == nil || isRefreshing || revokingSerial != nil)
                .accessibilityLabel("Create Certificate")
            }
        }
        .refreshable {
            await refreshPortal()
        }
        .sheet(isPresented: $isShowingCreateSheet) {
            CreatePortalCertificateSheet(accountID: accountID) { created in
                statusBanner = "Created certificate \"\(created.name)\" (Serial \(created.serialNumber.prefix(8))…). Its private key is saved locally for .p12 export."
                errorMessage = nil
            }
        }
        .sheet(item: $certForP12Export) { cert in
            ExportPortalP12Sheet(accountID: accountID, certificate: cert)
        }
        .sheet(isPresented: $isShowingProvisionExportSheet) {
            ExportMobileProvisionSheet(accountID: accountID)
        }
        .confirmationDialog(
            "Revoke Certificate?",
            isPresented: Binding(
                get: { certPendingRevocation != nil },
                set: { if !$0 { certPendingRevocation = nil } }
            ),
            titleVisibility: .visible,
            presenting: certPendingRevocation
        ) { cert in
            Button("Revoke on Apple Developer Portal", role: .destructive) {
                Task {
                    await revokeCertificate(cert)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { cert in
            Text("Revoking \"\(cert.name)\" (Serial \(cert.serialNumber)) permanently invalidates it on Apple's servers and stops apps signed with it from launching.")
        }
        .alert(
            "Private Key Not Available Locally",
            isPresented: Binding(
                get: { noLocalKeyNoticeCert != nil },
                set: { if !$0 { noLocalKeyNoticeCert = nil } }
            ),
            presenting: noLocalKeyNoticeCert
        ) { _ in
            Button("Create New Certificate") {
                isShowingCreateSheet = true
            }
            Button("Cancel", role: .cancel) {}
        } message: { cert in
            Text("Apple Developer Portal only stores the public certificate for \"\(cert.name)\"—never the private key. Because this certificate was created on another device or tool, it cannot be exported as a .p12 here. Create a new certificate in SideCove to export a .p12 file.")
        }
    }

    @ViewBuilder
    private func portalCertificateRow(
        cert: PortalCertificateSummary,
        account: AppleIDAccount
    ) -> some View {
        let hasLocalKey = signingStore.hasLocalPrivateKey(for: account.id, serialNumber: cert.serialNumber)
        let isExpired = cert.expirationDate.map { $0 <= Date() } ?? false
        let isRevokingThis = revokingSerial == cert.serialNumber

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isExpired ? "xmark.seal.fill" : "checkmark.seal.fill")
                    .font(.title3)
                    .foregroundStyle(isExpired ? .orange : (hasLocalKey ? .green : .blue))
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(cert.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)

                        if hasLocalKey {
                            Text("Local Key")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.15), in: Capsule())
                                .foregroundStyle(.green)
                        } else {
                            Text("Remote Key")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let machine = cert.machineName, !machine.isEmpty {
                        Text("Machine: \(machine)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text("Serial: \(cert.serialNumber)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let expiry = cert.expirationDate {
                        Text(isExpired
                             ? "Expired \(expiry.formatted(date: .abbreviated, time: .omitted))"
                             : "Expires \(expiry.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption2)
                            .foregroundStyle(isExpired ? .red : .secondary)
                    }
                }

                Spacer(minLength: 4)

                if isRevokingThis {
                    ProgressView()
                }
            }

            HStack(spacing: 6) {
                Button {
                    if hasLocalKey {
                        certForP12Export = cert
                    } else {
                        noLocalKeyNoticeCert = cert
                    }
                } label: {
                    Text("Export .p12")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            (hasLocalKey ? Color.accentColor : Color.secondary).opacity(0.14),
                            in: Capsule()
                        )
                        .foregroundStyle(hasLocalKey ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(isRevokingThis)

                Button {
                    isShowingProvisionExportSheet = true
                } label: {
                    Text("Profile")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .disabled(isRevokingThis)

                Spacer(minLength: 4)

                Button(role: .destructive) {
                    certPendingRevocation = cert
                } label: {
                    Text("Revoke")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.red.opacity(0.14), in: Capsule())
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .disabled(revokingSerial != nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func refreshPortal() async {
        isRefreshing = true
        errorMessage = nil
        defer { isRefreshing = false }

        do {
            try await signingStore.refreshAppleIDAccount(id: accountID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func revokeCertificate(_ cert: PortalCertificateSummary) async {
        revokingSerial = cert.serialNumber
        errorMessage = nil
        statusBanner = nil
        defer { revokingSerial = nil }

        do {
            try await signingStore.revokePortalDevelopmentCertificate(
                for: accountID,
                serialNumber: cert.serialNumber,
                certificateId: cert.id
            )
            statusBanner = "Revoked \"\(cert.name)\" (Serial \(cert.serialNumber.prefix(8))…)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Create Portal Certificate Sheet

private struct CreatePortalCertificateSheet: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss

    let accountID: UUID
    let onCreated: (PortalCertificateSummary) -> Void

    @State private var machineName = "SideCove"
    @State private var isCreating = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.blue)
                            .frame(width: 34)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("New Apple Development Certificate")
                                .font(.headline)
                            Text("Generates an RSA-2048 private key and PKCS#10 CSR on-device, submits it to Apple, and stores the key securely in Keychain for signing and .p12 export.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    TextField("Machine / Label Name", text: $machineName)
                        .autocorrectionDisabled()
                        .disabled(isCreating)
                } header: {
                    Text("Certificate Label")
                } footer: {
                    Text("Appears as the machine name in Apple Developer Portal (e.g., SideCove).")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task {
                            await createCertificate()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isCreating {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("Generating Key & Requesting Certificate…")
                            } else {
                                Text("Create Certificate")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isCreating)
                }
            }
            .navigationTitle("New Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isCreating)
                }
            }
        }
        .interactiveDismissDisabled(isCreating)
    }

    private func createCertificate() async {
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }

        do {
            let created = try await signingStore.createPortalDevelopmentCertificate(
                for: accountID,
                machineName: machineName
            )
            onCreated(created)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Export Portal .p12 Sheet

private struct ExportPortalP12Sheet: View {
    @Environment(SigningStore.self) private var signingStore
    @Environment(\.dismiss) private var dismiss

    let accountID: UUID
    let certificate: PortalCertificateSummary

    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var isGenerating = false
    @State private var exportedDocument: SigningBinaryFileDocument?
    @State private var exportedFilename = "certificate.p12"
    @State private var tempShareURL: URL?
    @State private var isShowingExporter = false
    @State private var didSaveSuccessfully = false
    @State private var errorMessage: String?

    private var passwordsMatch: Bool {
        password == confirmPassword
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Certificate", value: certificate.name)
                    if let machine = certificate.machineName, !machine.isEmpty {
                        LabeledContent("Machine", value: machine)
                    }
                    LabeledContent("Serial", value: certificate.serialNumber)
                } header: {
                    Text("Selected Certificate")
                }

                Section {
                    SecureField("Export Password (optional)", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isGenerating)

                    if !password.isEmpty {
                        SecureField("Confirm Password", text: $confirmPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(isGenerating)
                    }
                } header: {
                    Text(".p12 Password")
                } footer: {
                    if !password.isEmpty && !passwordsMatch {
                        Text("Passwords do not match.")
                            .foregroundStyle(.red)
                    } else {
                        Text("Leave blank for a passwordless .p12, or set a passphrase to encrypt the exported PKCS#12 file.")
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if didSaveSuccessfully {
                    Section {
                        Label("Saved \(exportedFilename) to Files.", systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }

                Section {
                    if exportedDocument == nil {
                        Button {
                            Task {
                                await generateP12()
                            }
                        } label: {
                            HStack {
                                Spacer()
                                if isGenerating {
                                    ProgressView()
                                        .padding(.trailing, 6)
                                    Text("Building .p12 Archive…")
                                } else {
                                    Text("Generate & Export .p12")
                                        .fontWeight(.semibold)
                                }
                                Spacer()
                            }
                        }
                        .disabled(isGenerating || (!password.isEmpty && !passwordsMatch))
                    } else {
                        Button {
                            isShowingExporter = true
                        } label: {
                            Label("Save .p12 to Files", systemImage: "folder.badge.plus")
                        }

                        if let tempShareURL {
                            ShareLink(item: tempShareURL) {
                                Label("Share / AirDrop .p12", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Export .p12")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .disabled(isGenerating)
                }
            }
            .fileExporter(
                isPresented: $isShowingExporter,
                document: exportedDocument,
                contentType: .pkcs12,
                defaultFilename: exportedFilename
            ) { result in
                switch result {
                case .success:
                    didSaveSuccessfully = true
                    errorMessage = nil
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .onChange(of: password) { _, _ in
                invalidateGeneratedExport()
            }
            .onDisappear {
                cleanupTempShareFile()
            }
        }
        .interactiveDismissDisabled(isGenerating)
    }

    private func generateP12() async {
        isGenerating = true
        errorMessage = nil
        didSaveSuccessfully = false
        defer { isGenerating = false }

        do {
            let result = try await signingStore.exportPortalCertificateP12(
                for: accountID,
                serialNumber: certificate.serialNumber,
                password: password
            )
            exportedDocument = SigningBinaryFileDocument(data: result.data)
            exportedFilename = result.suggestedFilename
            tempShareURL = writeTempShareFile(data: result.data, filename: result.suggestedFilename)
            isShowingExporter = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func invalidateGeneratedExport() {
        exportedDocument = nil
        didSaveSuccessfully = false
        cleanupTempShareFile()
    }

    private func writeTempShareFile(data: Data, filename: String) -> URL? {
        cleanupTempShareFile()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SideCoveExport-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let fileURL = url.appendingPathComponent(filename)
            try data.write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            return nil
        }
    }

    private func cleanupTempShareFile() {
        if let tempShareURL {
            try? FileManager.default.removeItem(at: tempShareURL.deletingLastPathComponent())
            self.tempShareURL = nil
        }
    }
}

// MARK: - Export Portal .mobileprovision Sheet

private struct ExportMobileProvisionSheet: View {
    private enum TargetSelection: Hashable {
        case existingAppID(String)
        case wildcard
        case custom
    }

    @Environment(SigningStore.self) private var signingStore
    @Environment(RPPairingStore.self) private var pairingStore
    @Environment(\.dismiss) private var dismiss

    let accountID: UUID

    @State private var selection: TargetSelection = .custom
    @State private var customBundleID = ""
    @State private var isDownloading = false
    @State private var exportedDocument: SigningBinaryFileDocument?
    @State private var exportedFilename = "profile.mobileprovision"
    @State private var downloadedProfileName: String?
    @State private var tempShareURL: URL?
    @State private var isShowingExporter = false
    @State private var didSaveSuccessfully = false
    @State private var errorMessage: String?

    private var account: AppleIDAccount? {
        signingStore.appleAccounts.first { $0.id == accountID }
    }

    private var isPaidAccount: Bool {
        account?.accountTier.maxAppIDs == nil
    }

    var body: some View {
        NavigationStack {
            List {
                if let account {
                    Section {
                        if isPaidAccount,
                           !account.registeredAppIDs.contains(where: { $0.bundleIdentifier == "*" }) {
                            selectionRow(
                                target: .wildcard,
                                title: "Wildcard Profile (*)",
                                subtitle: "Works with any bundle identifier (Paid Developer)"
                            )
                        }

                        ForEach(account.registeredAppIDs) { appID in
                            selectionRow(
                                target: .existingAppID(appID.id),
                                title: appID.name,
                                subtitle: appID.bundleIdentifier
                            )
                        }

                        selectionRow(
                            target: .custom,
                            title: "Custom App ID",
                            subtitle: "Register or reuse a specific bundle identifier"
                        )

                        if selection == .custom {
                            TextField("com.example.app.\(account.teamID ?? "TEAM")", text: $customBundleID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.subheadline.monospaced())
                                .disabled(isDownloading)
                        }
                    } header: {
                        Text("Provisioning Profile App ID")
                    } footer: {
                        Text("Downloads a live iOS Team Provisioning Profile from Apple Developer Portal containing your team's active development certificates and registered devices.")
                    }

                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }

                    if let downloadedProfileName {
                        Section {
                            Label(
                                didSaveSuccessfully
                                    ? "Saved \(exportedFilename) to Files."
                                    : "Downloaded \"\(downloadedProfileName)\".",
                                systemImage: "checkmark.circle.fill"
                            )
                            .font(.footnote)
                            .foregroundStyle(.green)
                        }
                    }

                    Section {
                        if exportedDocument == nil {
                            Button {
                                Task {
                                    await downloadProfile()
                                }
                            } label: {
                                HStack {
                                    Spacer()
                                    if isDownloading {
                                        ProgressView()
                                            .padding(.trailing, 6)
                                        Text("Downloading .mobileprovision…")
                                    } else {
                                        Text("Download & Export .mobileprovision")
                                            .fontWeight(.semibold)
                                    }
                                    Spacer()
                                }
                            }
                            .disabled(isDownloading || (selection == .custom && customBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                        } else {
                            Button {
                                isShowingExporter = true
                            } label: {
                                Label("Save .mobileprovision to Files", systemImage: "folder.badge.plus")
                            }

                            if let tempShareURL {
                                ShareLink(item: tempShareURL) {
                                    Label("Share / AirDrop .mobileprovision", systemImage: "square.and.arrow.up")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Export .mobileprovision")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .disabled(isDownloading)
                }
            }
            .onAppear {
                configureDefaultSelection()
            }
            .onChange(of: selection) { _, _ in
                invalidateGeneratedExport()
            }
            .onChange(of: customBundleID) { _, _ in
                invalidateGeneratedExport()
            }
            .fileExporter(
                isPresented: $isShowingExporter,
                document: exportedDocument,
                contentType: SigningBinaryFileDocument.mobileProvisionUTType,
                defaultFilename: exportedFilename
            ) { result in
                switch result {
                case .success:
                    didSaveSuccessfully = true
                    errorMessage = nil
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .onDisappear {
                cleanupTempShareFile()
            }
        }
        .interactiveDismissDisabled(isDownloading)
    }

    @ViewBuilder
    private func selectionRow(target: TargetSelection, title: String, subtitle: String) -> some View {
        Button {
            selection = target
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if selection == target {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(.tint)
                }
            }
        }
        .disabled(isDownloading)
    }

    private func configureDefaultSelection() {
        guard let account else { return }
        if customBundleID.isEmpty {
            let team = account.teamID ?? "TEAM"
            customBundleID = "com.sidecove.profile.\(team)"
        }
        if let wildcard = account.registeredAppIDs.first(where: { $0.bundleIdentifier == "*" }) {
            selection = .existingAppID(wildcard.id)
        } else if isPaidAccount {
            selection = .wildcard
        } else if let first = account.registeredAppIDs.first {
            selection = .existingAppID(first.id)
        } else {
            selection = .custom
        }
    }

    private func downloadProfile() async {
        guard let account else { return }
        isDownloading = true
        errorMessage = nil
        didSaveSuccessfully = false
        defer { isDownloading = false }

        let targetAppID: RegisteredAppID?
        let targetBundleID: String?

        switch selection {
        case .existingAppID(let id):
            targetAppID = account.registeredAppIDs.first { $0.id == id }
            targetBundleID = nil
        case .wildcard:
            targetAppID = nil
            targetBundleID = "*"
        case .custom:
            targetAppID = nil
            targetBundleID = customBundleID
        }

        let pairingDevice: (name: String, udid: String)? = pairingStore.record?.peerDevice.map { peer in
            (name: peer.name, udid: peer.udid)
        }

        do {
            let result = try await signingStore.exportPortalMobileProvision(
                for: accountID,
                appID: targetAppID,
                customBundleID: targetBundleID,
                pairingDevice: pairingDevice
            )
            exportedDocument = SigningBinaryFileDocument(data: result.data)
            exportedFilename = result.suggestedFilename
            downloadedProfileName = result.profileName
            tempShareURL = writeTempShareFile(data: result.data, filename: result.suggestedFilename)
            isShowingExporter = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func invalidateGeneratedExport() {
        exportedDocument = nil
        downloadedProfileName = nil
        didSaveSuccessfully = false
        cleanupTempShareFile()
    }

    private func writeTempShareFile(data: Data, filename: String) -> URL? {
        cleanupTempShareFile()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SideCoveExport-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let fileURL = url.appendingPathComponent(filename)
            try data.write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            return nil
        }
    }

    private func cleanupTempShareFile() {
        if let tempShareURL {
            try? FileManager.default.removeItem(at: tempShareURL.deletingLastPathComponent())
            self.tempShareURL = nil
        }
    }
}
