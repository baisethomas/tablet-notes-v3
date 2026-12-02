import Foundation

/// Usage events for TAB-133. Names are the Firebase Analytics event names.
/// Do not add events beyond this list.
enum UsageEvent: String, CaseIterable, Sendable {
    case appOpened = "app_opened"
    case sermonOpened = "sermon_opened"
    case audioPlaybackStarted = "audio_playback_started"
    case searchUsed = "search_used"
    case noteWritten = "note_written"
    case recordingStarted = "recording_started"
    case recordingCompleted = "recording_completed"
    case notificationOpened = "notification_opened"

    static let allowedNames: Set<String> = Set(allCases.map(\.rawValue))
}

/// Non-content facts allowed as event parameters (TAB-133).
enum UsageEventParameterKey: String, CaseIterable, Sendable {
    case serviceType = "service_type"
    case isNewestSermon = "is_newest_sermon"
    case dayOfWeek = "day_of_week"
    case entitlementTier = "entitlement_tier"

    static let allowlist: Set<String> = Set(allCases.map(\.rawValue))
}

enum UsageEventIdentity {
    /// Names that must never be sent as a Firebase user property.
    static let blockedNames: Set<String> = [
        "user_id", "userid", "userId", "email", "user_email", "$user_id"
    ]

    static func isBlocked(_ name: String) -> Bool {
        if blockedNames.contains(name) { return true }
        let lowered = name.lowercased()
        return lowered == "email" || lowered.contains("user_id") || lowered.contains("userid")
    }
}

enum UsageEventParameters {
    private static let weekdayNames = [
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"
    ]

    static func dayOfWeek(for date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> String {
        let weekday = calendar.component(.weekday, from: date)
        guard weekday >= 1, weekday <= 7 else { return "unknown" }
        return weekdayNames[weekday - 1]
    }

    static func boolFlag(_ value: Bool) -> String {
        value ? "true" : "false"
    }

    /// Builds a parameter dictionary of allowlisted keys only. Nil/empty values are omitted.
    static func make(
        serviceType: String? = nil,
        isNewestSermon: Bool? = nil,
        dayOfWeek: String? = nil,
        entitlementTier: String? = nil
    ) -> [String: Any] {
        var params: [String: Any] = [:]
        if let serviceType, !serviceType.isEmpty {
            params[UsageEventParameterKey.serviceType.rawValue] = serviceType
        }
        if let isNewestSermon {
            params[UsageEventParameterKey.isNewestSermon.rawValue] = boolFlag(isNewestSermon)
        }
        if let dayOfWeek, !dayOfWeek.isEmpty {
            params[UsageEventParameterKey.dayOfWeek.rawValue] = dayOfWeek
        }
        if let entitlementTier, !entitlementTier.isEmpty {
            params[UsageEventParameterKey.entitlementTier.rawValue] = entitlementTier
        }
        return params
    }
}

enum AudioPlaybackUsage {
    /// Playback "started" is the transition into playing, not a seek while already playing.
    static func shouldLogStart(wasPlaying: Bool) -> Bool {
        !wasPlaying
    }
}

/// Shared action-site logging so tests can drive the same functions the views call.
enum UsageEventCallSites {
    static func logSermonOpened(
        analytics: any AnalyticsServiceProtocol,
        sermonId: UUID,
        sermons: [Sermon]
    ) {
        let newestId = sermons.max(by: { $0.date < $1.date })?.id
        let serviceType = sermons.first(where: { $0.id == sermonId })?.serviceType
        analytics.logEvent(
            UsageEvent.sermonOpened.rawValue,
            parameters: UsageEventParameters.make(
                serviceType: serviceType,
                isNewestSermon: newestId == sermonId
            )
        )
    }

    static func logAudioPlaybackStartedIfNeeded(
        analytics: (any AnalyticsServiceProtocol)?,
        wasPlaying: Bool,
        sermon: Sermon,
        sermons: [Sermon]
    ) {
        guard AudioPlaybackUsage.shouldLogStart(wasPlaying: wasPlaying) else { return }
        let newestId = sermons.max(by: { $0.date < $1.date })?.id
        analytics?.logEvent(
            UsageEvent.audioPlaybackStarted.rawValue,
            parameters: UsageEventParameters.make(
                serviceType: sermon.serviceType,
                isNewestSermon: newestId == sermon.id
            )
        )
    }
}
