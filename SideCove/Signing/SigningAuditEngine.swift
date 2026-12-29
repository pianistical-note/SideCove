//
//  SigningAuditEngine.swift
//  SideCove
//
//  Created by Berton Yang on 12/28/26.
//

import Foundation
import UIKit

nonisolated enum SigningAuditSeverity: Int, Comparable, Hashable, Sendable {
    case pass = 0
    case warning = 1
    case error = 2

    static func < (lhs: SigningAuditSeverity, rhs: SigningAuditSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated struct SigningAuditCheck: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let detail: String
    let severity: SigningAuditSeverity
}

nonisolated struct SigningAuditReport: Hashable, Sendable {
    let checks: [SigningAuditCheck]

    var errors: [SigningAuditCheck] {
        checks.filter { $0.severity == .error }
    }

    var warnings: [SigningAuditCheck] {
        checks.filter { $0.severity == .warning }
    }

    var hasBlockingErrors: Bool {
        !errors.isEmpty
    }

    var summaryText: String {
        if !errors.isEmpty {
            return errors.count == 1 ? "1 Blocking Issue" : "\(errors.count) Blocking Issues"
        }
        if !warnings.isEmpty {
            return warnings.count == 1 ? "1 Warning" : "\(warnings.count) Warnings"
        }
        return "All \(checks.count) Checks Passed"
    }

    var blockingErrorSummary: String {
        errors.map { "\($0.title): \($0.detail)" }.joined(separator: "\n")
    }
}

enum SigningAuditEngine {
    static func audit(
        bundle: InspectedIPABundle,
        options: IPACustomizationOptions,
        identityChoice: SigningIdentityChoice?,
        signingStore: SigningStore,
        pairingStore: RPPairingStore
    ) -> SigningAuditReport {
        var checks: [SigningAuditCheck] = []

        // 1. Mach-O FairPlay encryption check
        let mainBinaryURL = bundle.appBundleURL.appendingPathComponent(bundle.executableName)
        if let inspection = try? ContainerMachOPatcher.inspect(binaryURL: mainBinaryURL) {
            if inspection.isEncrypted {
                checks.append(
                    SigningAuditCheck(
                        id: "macho-encryption",
                        title: "Encrypted App Binary",
                        detail: "\(bundle.executableName) is FairPlay-encrypted (cryptid != 0) and cannot be re-signed until decrypted.",
                        severity: .error
                    )
                )
            } else {
                checks.append(
                    SigningAuditCheck(
                        id: "macho-encryption",
                        title: "Decrypted Mach-O Binary",
                        detail: "\(bundle.executableName) is unencrypted and ready for code signing.",
                        severity: .pass
                    )
                )
            }
        }

        // 2. Minimum iOS version check
        if let minOS = bundle.minimumOSVersion, !minOS.isEmpty {
            let currentOS = UIDevice.current.systemVersion
            if minOS.compare(currentOS, options: .numeric) == .orderedDescending {
                checks.append(
                    SigningAuditCheck(
                        id: "min-os",
                        title: "Requires Newer iOS (\(minOS))",
                        detail: "This device is running iOS \(currentOS). iOS may reject installation or crash on launch.",
                        severity: .warning
                    )
                )
            } else {
                checks.append(
                    SigningAuditCheck(
                        id: "min-os",
                        title: "iOS Compatibility",
                        detail: "Targets iOS \(minOS)+ (this device runs iOS \(currentOS)).",
                        severity: .pass
                    )
                )
            }
        }

        // 3. Bundle identifier validation
        let rawBundleID = options.customBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawBundleID.isEmpty || rawBundleID.contains(" ") {
            checks.append(
                SigningAuditCheck(
                    id: "bundle-id",
                    title: "Invalid Bundle Identifier",
                    detail: "Bundle identifier must be non-empty and cannot contain spaces.",
                    severity: .error
                )
            )
        }

        // 4. Signing identity & provisioning profile checks
        switch identityChoice {
        case nil:
            checks.append(
                SigningAuditCheck(
                    id: "identity-missing",
                    title: "No Signing Identity",
                    detail: "Sign in with an Apple ID or import a .p12 certificate before signing.",
                    severity: .error
                )
            )

        case .certificate(let certificateID):
            auditCertificate(
                certificateID: certificateID,
                options: options,
                signingStore: signingStore,
                pairingStore: pairingStore,
                into: &checks
            )

        case .appleID(let accountID):
            auditAppleID(
                accountID: accountID,
                bundle: bundle,
                options: options,
                signingStore: signingStore,
                pairingStore: pairingStore,
                into: &checks
            )
        }

        // 5. Tweak / ElleKit runtime dependency check
        if !options.injectedTweakURLs.isEmpty {
            let hasExplicitElleKit = options.injectedTweakURLs.contains {
                TweakInjectionEngine.isElleKitFileName($0.lastPathComponent)
            }
            let hasManagedElleKit = options.injectElleKit && TweakInjectionEngine.locateElleKit() != nil
            let debCount = options.injectedTweakURLs.filter {
                $0.pathExtension.lowercased() == "deb"
            }.count
            let substrateDependents = options.injectedTweakURLs.filter {
                TweakInjectionEngine.tweakRequiresSubstrateOrElleKit(at: $0)
            }

            if !substrateDependents.isEmpty && !hasExplicitElleKit && !hasManagedElleKit {
                let names = substrateDependents.map(\.lastPathComponent).joined(separator: ", ")
                checks.append(
                    SigningAuditCheck(
                        id: "tweak-ellekit",
                        title: "ElleKit Runtime Missing",
                        detail: "\(names) links Substrate/ElleKit, but no ElleKit binary is imported. Import ElleKit in Settings or the Tweaks section.",
                        severity: .warning
                    )
                )
            } else if debCount > 0 && options.injectElleKit && !hasExplicitElleKit && !hasManagedElleKit {
                checks.append(
                    SigningAuditCheck(
                        id: "tweak-ellekit",
                        title: "ElleKit Runtime Not Imported",
                        detail: "\(debCount) .deb package(s) will be unpacked at install. Import ElleKit if these tweaks depend on Substrate/ElleKit.",
                        severity: .warning
                    )
                )
            } else {
                let elleKitNote = (hasExplicitElleKit || hasManagedElleKit)
                    ? " with ElleKit runtime"
                    : ""
                let debNote = debCount > 0
                    ? " (\(debCount) .deb will be unpacked at install)"
                    : ""
                checks.append(
                    SigningAuditCheck(
                        id: "tweak-ellekit",
                        title: "Tweak Injection Ready",
                        detail: "\(options.injectedTweakURLs.count) tweak(s) queued\(debNote)\(elleKitNote).",
                        severity: .pass
                    )
                )
            }
        }

        return SigningAuditReport(checks: checks)
    }

    // MARK: - Certificate Checks

    private static func auditCertificate(
        certificateID: UUID,
        options: IPACustomizationOptions,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        into checks: inout [SigningAuditCheck]
    ) {
        guard let cert = signingStore.certificates.first(where: { $0.id == certificateID }) else {
            checks.append(
                SigningAuditCheck(
                    id: "cert-missing",
                    title: "Certificate Not Found",
                    detail: "The selected signing certificate is no longer available.",
                    severity: .error
                )
            )
            return
        }

        if cert.isExpired {
            checks.append(
                SigningAuditCheck(
                    id: "cert-expiry",
                    title: "Certificate Expired",
                    detail: "\(cert.displayName) expired on \(cert.effectiveExpirationDate.formatted(date: .abbreviated, time: .omitted)).",
                    severity: .error
                )
            )
        } else if cert.daysUntilExpiration <= 7 {
            checks.append(
                SigningAuditCheck(
                    id: "cert-expiry",
                    title: "Certificate Expiring Soon",
                    detail: "\(cert.displayName) expires in \(cert.daysUntilExpiration) day(s).",
                    severity: .warning
                )
            )
        } else {
            checks.append(
                SigningAuditCheck(
                    id: "cert-expiry",
                    title: "Certificate Validity",
                    detail: "\(cert.displayName) valid for \(cert.daysUntilExpiration) more days.",
                    severity: .pass
                )
            )
        }

        switch cert.ocspStatus {
        case .revoked(let date):
            let dateNote = date.map { " on \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
            checks.append(
                SigningAuditCheck(
                    id: "cert-ocsp",
                    title: "Certificate Revoked (OCSP)",
                    detail: "Apple revoked this certificate\(dateNote). iOS will reject installation.",
                    severity: .error
                )
            )
        case .valid:
            checks.append(
                SigningAuditCheck(
                    id: "cert-ocsp",
                    title: "OCSP Revocation Check",
                    detail: "Confirmed valid by Apple OCSP responder.",
                    severity: .pass
                )
            )
        case .unknown, .checking, .error:
            checks.append(
                SigningAuditCheck(
                    id: "cert-ocsp",
                    title: "OCSP Status Unverified",
                    detail: "Revocation status is \(cert.ocspStatus.displayLabel). Re-check OCSP in Settings → Certificates if installs fail.",
                    severity: .warning
                )
            )
        }

        if !cert.certificateMatchesProfile {
            checks.append(
                SigningAuditCheck(
                    id: "cert-profile-match",
                    title: "Certificate / Profile Mismatch",
                    detail: "The .p12 signing certificate is not listed in the embedded .mobileprovision profile.",
                    severity: .error
                )
            )
        }

        guard let files = try? signingStore.certificateSigningFiles(for: certificateID),
              let provisionData = try? Data(contentsOf: files.provisionURL),
              let profile = try? CertificateParser.parseMobileProvision(data: provisionData) else {
            checks.append(
                SigningAuditCheck(
                    id: "cert-profile-read",
                    title: "Profile Unreadable",
                    detail: "Could not read the stored .mobileprovision file to verify entitlements and UDIDs.",
                    severity: .warning
                )
            )
            return
        }

        // Device UDID verification for non-enterprise profiles
        if !profile.provisionsAllDevices {
            let pairedUDID = pairingStore.record?.peerDevice?.udid
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let pairedUDID, !pairedUDID.isEmpty {
                let isProvisioned = profile.provisionedDevices.contains {
                    $0.caseInsensitiveCompare(pairedUDID) == .orderedSame
                }
                if !isProvisioned {
                    checks.append(
                        SigningAuditCheck(
                            id: "cert-udid",
                            title: "Device UDID Not Provisioned",
                            detail: "Paired device UDID is not in \(profile.name) (\(profile.provisionedDevices.count) registered device(s)).",
                            severity: .error
                        )
                    )
                } else {
                    checks.append(
                        SigningAuditCheck(
                            id: "cert-udid",
                            title: "Device UDID Provisioned",
                            detail: "This device is included in \(profile.name).",
                            severity: .pass
                        )
                    )
                }
            } else if !profile.provisionedDevices.isEmpty {
                checks.append(
                    SigningAuditCheck(
                        id: "cert-udid",
                        title: "UDID Not Verified",
                        detail: "Pair your device in Settings → RPPairing so SideCove can confirm your UDID is in \(profile.name).",
                        severity: .warning
                    )
                )
            }
        }

        // Profile entitlements & application-identifier pattern match
        let teamID = cert.teamID != "—" ? cert.teamID : (cert.applicationIdentifierPrefix.first ?? "")
        let effectiveBundleID = options.effectiveBundleIdentifier(teamID: teamID)

        if let rawEnts = IPAPackageManager.extractEntitlementsFromProvision(provisionData),
           let profileEnts = try? PropertyListSerialization.propertyList(from: rawEnts, options: [], format: nil) as? [String: Any] {
            if let pattern = profileEnts["application-identifier"] as? String, !pattern.isEmpty {
                let candidateAppID = teamID.isEmpty ? effectiveBundleID : "\(teamID).\(effectiveBundleID)"
                if !applicationIdentifier(candidateAppID, matchesProfilePattern: pattern) {
                    checks.append(
                        SigningAuditCheck(
                            id: "cert-app-id",
                            title: "Bundle ID Incompatible With Profile",
                            detail: "Profile authorizes '\(pattern)', which does not match '\(candidateAppID)'.",
                            severity: .error
                        )
                    )
                } else {
                    checks.append(
                        SigningAuditCheck(
                            id: "cert-app-id",
                            title: "App ID Authorized",
                            detail: "Profile pattern '\(pattern)' matches '\(effectiveBundleID)'.",
                            severity: .pass
                        )
                    )
                }
            }

            if options.addGetTaskAllow && !profile.getTaskAllow {
                checks.append(
                    SigningAuditCheck(
                        id: "cert-get-task-allow",
                        title: "get-task-allow Not Authorized",
                        detail: "\(profile.name) is a Distribution/Ad-Hoc profile with get-task-allow disabled. Disable get-task-allow or use a Development profile.",
                        severity: .error
                    )
                )
            }

            if options.addIncreasedMemoryLimit {
                let granted = (profileEnts["com.apple.developer.kernel.increased-memory-limit"] as? Bool) == true
                if !granted {
                    checks.append(
                        SigningAuditCheck(
                            id: "cert-increased-memory",
                            title: "Increased Memory Limit Not in Profile",
                            detail: "Profile does not explicitly grant com.apple.developer.kernel.increased-memory-limit; iOS may reject installation.",
                            severity: .warning
                        )
                    )
                }
            }

            if options.addExtendedVirtualAddressing {
                let granted = (profileEnts["com.apple.developer.kernel.extended-virtual-addressing"] as? Bool) == true
                if !granted {
                    checks.append(
                        SigningAuditCheck(
                            id: "cert-extended-va",
                            title: "Extended Virtual Addressing Not in Profile",
                            detail: "Profile does not explicitly grant com.apple.developer.kernel.extended-virtual-addressing; iOS may reject installation.",
                            severity: .warning
                        )
                    )
                }
            }
        }
    }

    // MARK: - Apple ID Checks

    private static func auditAppleID(
        accountID: UUID,
        bundle: InspectedIPABundle,
        options: IPACustomizationOptions,
        signingStore: SigningStore,
        pairingStore: RPPairingStore,
        into checks: inout [SigningAuditCheck]
    ) {
        guard let account = signingStore.appleAccounts.first(where: { $0.id == accountID }) else {
            checks.append(
                SigningAuditCheck(
                    id: "appleid-missing",
                    title: "Apple ID Not Found",
                    detail: "The selected Apple ID account is no longer signed in.",
                    severity: .error
                )
            )
            return
        }

        let pairedUDID = pairingStore.record?.peerDevice?.udid
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if pairedUDID == nil || pairedUDID?.isEmpty == true {
            checks.append(
                SigningAuditCheck(
                    id: "appleid-udid",
                    title: "Device UDID Required",
                    detail: "Apple ID signing needs your paired device UDID to register this device on team \(account.teamID ?? "—"). Complete RPPairing in Settings first.",
                    severity: .error
                )
            )
        } else {
            checks.append(
                SigningAuditCheck(
                    id: "appleid-udid",
                    title: "Device UDID Ready",
                    detail: "Will verify device registration on team \(account.teamID ?? "—").",
                    severity: .pass
                )
            )
        }

        let effectiveMainID = options.effectiveBundleIdentifier(teamID: account.teamID)

        if let maxAppIDs = account.accountTier.maxAppIDs {
            var requiredIDs = [effectiveMainID]
            if options.extensionHandling == .keepAppExtensions {
                for ext in bundle.extensions {
                    requiredIDs.append(
                        options.rewrittenExtensionBundleID(
                            for: ext,
                            originalMainBundleID: bundle.originalBundleIdentifier,
                            teamID: account.teamID
                        )
                    )
                }
            }

            let existingLower = Set(account.registeredAppIDs.map { $0.bundleIdentifier.lowercased() })
            let newIDsNeeded = requiredIDs.filter { !existingLower.contains($0.lowercased()) }.count
            let projectedTotal = account.registeredAppIDsCount + newIDsNeeded

            if projectedTotal > maxAppIDs {
                checks.append(
                    SigningAuditCheck(
                        id: "appleid-quota",
                        title: "Weekly App ID Limit Exceeded",
                        detail: "Needs \(newIDsNeeded) new App ID(s), pushing \(account.appleID) to \(projectedTotal)/\(maxAppIDs). Use 'Only Register Main Bundle' or wait for old App IDs to expire.",
                        severity: .error
                    )
                )
            } else if projectedTotal >= maxAppIDs - 1 {
                checks.append(
                    SigningAuditCheck(
                        id: "appleid-quota",
                        title: "Near Weekly App ID Limit",
                        detail: "Will use \(projectedTotal)/\(maxAppIDs) weekly App IDs (\(newIDsNeeded) new).",
                        severity: .warning
                    )
                )
            } else {
                checks.append(
                    SigningAuditCheck(
                        id: "appleid-quota",
                        title: "App ID Quota Available",
                        detail: "Projected usage: \(projectedTotal)/\(maxAppIDs) weekly App IDs.",
                        severity: .pass
                    )
                )
            }
        }

        if let maxSlots = account.accountTier.maxAppSlots {
            let activeSlots = signingStore.activeAppSlotsCount(for: account)
            let isExistingInstall = signingStore.allDisplayedApps.contains {
                $0.bundleIdentifier.caseInsensitiveCompare(effectiveMainID) == .orderedSame
            }
            if !isExistingInstall && activeSlots >= maxSlots {
                checks.append(
                    SigningAuditCheck(
                        id: "appleid-slots",
                        title: "Active App Slot Limit (\(activeSlots)/\(maxSlots))",
                        detail: "Free Apple IDs allow \(maxSlots) active sideloaded apps at once. Remove an unused app if iOS rejects installation.",
                        severity: .warning
                    )
                )
            }
        }

        if account.accountTier == .free || account.accountTier == .unknown {
            if options.addIncreasedMemoryLimit || options.addExtendedVirtualAddressing {
                checks.append(
                    SigningAuditCheck(
                        id: "appleid-paid-entitlements",
                        title: "Paid-Only Kernel Entitlements",
                        detail: "Increased Memory Limit and Extended Virtual Addressing are normally rejected on Free Apple ID personal teams.",
                        severity: .warning
                    )
                )
            }
        }
    }

    // MARK: - Wildcard Matcher

    private static func applicationIdentifier(_ candidate: String, matchesProfilePattern pattern: String) -> Bool {
        if pattern == "*" {
            return true
        }
        if pattern.hasSuffix(".*") {
            let prefix = String(pattern.dropLast(1)) // keeps trailing dot
            return candidate.lowercased().hasPrefix(prefix.lowercased())
        }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast())
            return candidate.lowercased().hasPrefix(prefix.lowercased())
        }
        return candidate.caseInsensitiveCompare(pattern) == .orderedSame
    }
}
