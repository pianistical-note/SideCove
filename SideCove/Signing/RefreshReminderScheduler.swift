//
//  RefreshReminderScheduler.swift
//  SideCove
//
//  Created by Berton Yang on 12/28/26.
//

import Foundation
import UserNotifications

nonisolated enum RefreshReminderStatus: Equatable, Sendable {
    case disabled
    case permissionDenied
    case scheduled(Int)

    var settingsSummary: String {
        switch self {
        case .disabled:
            return "Off"
        case .permissionDenied:
            return "Notifications Denied"
        case .scheduled(let count):
            if count == 0 {
                return "Active (No Upcoming Expirations)"
            }
            return count == 1 ? "1 Reminder Scheduled" : "\(count) Reminders Scheduled"
        }
    }
}

enum RefreshReminderScheduler {
    static let identifierPrefix = "com.bertonicsoftwares.SideCove.refreshReminder."

    /// Maximum number of local notifications SideCove schedules for refresh reminders,
    /// leaving headroom below iOS's 64-notification per-app limit for pairing alerts.
    private static let maxScheduledReminders = 56

    private struct PlannedReminder {
        let identifier: String
        let fireDate: Date
        let title: String
        let body: String
    }

    static func syncReminders(
        enabled: Bool,
        apps: [InstalledApp],
        certificates: [SigningCertificate],
        requestAuthorizationIfNeeded: Bool
    ) async -> RefreshReminderStatus {
        let center = UNUserNotificationCenter.current()
        await cancelExistingRefreshReminders(center: center)

        guard enabled else {
            return .disabled
        }

        let authorized = await ensureNotificationAuthorization(
            center: center,
            requestIfNotDetermined: requestAuthorizationIfNeeded
        )
        guard authorized else {
            return .permissionDenied
        }

        let now = Date()
        let planned = buildPlannedReminders(
            apps: apps,
            certificates: certificates,
            now: now
        )

        var scheduledCount = 0
        for item in planned.prefix(maxScheduledReminders) {
            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.body
            content.sound = .default

            let components = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute, .second],
                from: item.fireDate
            )
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            let request = UNNotificationRequest(
                identifier: item.identifier,
                content: content,
                trigger: trigger
            )

            do {
                try await center.add(request)
                scheduledCount += 1
            } catch {
                // Continue scheduling remaining reminders if one fails
            }
        }

        return .scheduled(scheduledCount)
    }

    private static func cancelExistingRefreshReminders(center: UNUserNotificationCenter) async {
        let pending = await center.pendingNotificationRequests()
        let idsToRemove = pending
            .map(\.identifier)
            .filter { $0.hasPrefix(identifierPrefix) }
        if !idsToRemove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: idsToRemove)
        }
    }

    private static func ensureNotificationAuthorization(
        center: UNUserNotificationCenter,
        requestIfNotDetermined: Bool
    ) async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            guard requestIfNotDetermined else {
                return false
            }
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    private static func buildPlannedReminders(
        apps: [InstalledApp],
        certificates: [SigningCertificate],
        now: Date
    ) -> [PlannedReminder] {
        let minimumFireDate = now.addingTimeInterval(30)
        var reminders: [PlannedReminder] = []

        for app in apps {
            guard let expiration = app.expirationDate, expiration > minimumFireDate else {
                continue
            }
            let baseID = "\(identifierPrefix)app.\(app.id.uuidString)."

            let milestones: [(suffix: String, leadSeconds: TimeInterval, title: String, body: String)] = [
                (
                    "24h",
                    24 * 3600,
                    "\(app.name) Expires Tomorrow",
                    "Open SideCove to refresh \(app.name) before its signing profile expires."
                ),
                (
                    "2h",
                    2 * 3600,
                    "\(app.name) Expires in 2 Hours",
                    "Refresh \(app.name) in SideCove soon so iOS does not block it from opening."
                ),
                (
                    "expired",
                    0,
                    "\(app.name) Signature Expired",
                    "Re-sign \(app.name) in SideCove to restore access."
                )
            ]

            for milestone in milestones {
                let fireDate = expiration.addingTimeInterval(-milestone.leadSeconds)
                if fireDate > minimumFireDate {
                    reminders.append(
                        PlannedReminder(
                            identifier: baseID + milestone.suffix,
                            fireDate: fireDate,
                            title: milestone.title,
                            body: milestone.body
                        )
                    )
                }
            }
        }

        for cert in certificates where !cert.ocspStatus.isRevoked {
            let expiration = cert.effectiveExpirationDate
            guard expiration > minimumFireDate else { continue }
            let baseID = "\(identifierPrefix)cert.\(cert.id.uuidString)."

            let milestones: [(suffix: String, leadSeconds: TimeInterval, title: String, body: String)] = [
                (
                    "7d",
                    7 * 24 * 3600,
                    "Certificate Expiring in 7 Days",
                    "\(cert.displayName) expires in 7 days. Import a renewed certificate before signed apps expire."
                ),
                (
                    "24h",
                    24 * 3600,
                    "Certificate Expires Tomorrow",
                    "\(cert.displayName) expires tomorrow. Renew or switch certificates in SideCove."
                )
            ]

            for milestone in milestones {
                let fireDate = expiration.addingTimeInterval(-milestone.leadSeconds)
                if fireDate > minimumFireDate {
                    reminders.append(
                        PlannedReminder(
                            identifier: baseID + milestone.suffix,
                            fireDate: fireDate,
                            title: milestone.title,
                            body: milestone.body
                        )
                    )
                }
            }
        }

        return reminders.sorted { $0.fireDate < $1.fireDate }
    }
}
