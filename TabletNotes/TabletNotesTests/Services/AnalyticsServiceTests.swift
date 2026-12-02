import Foundation
import Testing
@testable import TabletNotes

/// TAB-133: Firebase usage events — allowlist, opt-out, event list, and
/// once-per-action at the sink. Call-site coverage lives in
/// `AnalyticsUsageCallSiteTests`.
@Suite(.serialized)
struct AnalyticsServiceTests {
    private static let utc: TimeZone = TimeZone(secondsFromGMT: 0)!

    private static var gregorianUTC: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar
    }

    /// Sunday 2026-11-29 12:00 UTC.
    private static let sunday: Date = gregorianUTC.date(
        from: DateComponents(year: 2026, month: 11, day: 29, hour: 12)
    )!

    private func makeService(
        backend: MockAnalyticsBackend,
        enabled: @escaping () -> Bool = { true },
        tier: @escaping () -> String = { "premium" }
    ) -> AnalyticsService {
        AnalyticsService(
            backend: backend,
            isEnabled: enabled,
            entitlementTier: tier,
            now: { Self.sunday },
            calendar: Self.gregorianUTC
        )
    }

    @Test func allowedEventNamesMatchTAB133() {
        #expect(Set(UsageEvent.allCases.map(\.rawValue)) == [
            "app_opened",
            "sermon_opened",
            "audio_playback_started",
            "search_used",
            "note_written",
            "recording_started",
            "recording_completed",
            "notification_opened"
        ])
    }

    @Test func allowlistIsExactlyTheNonContentFacts() {
        #expect(UsageEventParameterKey.allowlist == [
            "service_type",
            "is_newest_sermon",
            "day_of_week",
            "entitlement_tier"
        ])
    }

    @Test func eachListedEventLogsOncePerCall() {
        let backend = MockAnalyticsBackend()
        let service = makeService(backend: backend)

        for event in UsageEvent.allCases {
            service.logEvent(event.rawValue, parameters: nil)
        }
        #expect(backend.eventNames() == UsageEvent.allCases.map(\.rawValue))

        for event in UsageEvent.allCases {
            service.logEvent(event.rawValue, parameters: nil)
        }
        #expect(backend.events.count == UsageEvent.allCases.count * 2)
    }

    @Test func everyEventParameterKeysAreASubsetOfTheAllowlist() {
        let backend = MockAnalyticsBackend()
        let service = makeService(backend: backend)

        for event in UsageEvent.allCases {
            service.logEvent(
                event.rawValue,
                parameters: UsageEventParameters.make(
                    serviceType: "Sermon",
                    isNewestSermon: true
                )
            )
        }

        #expect(backend.events.count == UsageEvent.allCases.count)
        for event in backend.events {
            let keys = Set(event.parameters.keys)
            #expect(keys.isSubset(of: UsageEventParameterKey.allowlist))
            #expect(keys.contains("day_of_week"))
            #expect(keys.contains("entitlement_tier"))
            #expect(event.parameters["day_of_week"] == "sunday")
            #expect(event.parameters["entitlement_tier"] == "premium")
        }
    }

    @Test func disallowedParameterKeysAreNotForwarded() {
        let backend = MockAnalyticsBackend()
        let service = makeService(backend: backend)

        service.logEvent(UsageEvent.sermonOpened.rawValue, parameters: [
            "service_type": "Sermon",
            "title": "Easter Sunday",
            "speaker": "Jane Doe",
            "query": "romans 8",
            "email": "user@example.com",
            "user_id": "abc-123",
            "note_text": "secret note",
            "transcript": "hello church",
            "summary": "three points"
        ])

        #expect(backend.events.count == 1)
        let keys = Set(backend.events[0].parameters.keys)
        #expect(keys.isSubset(of: UsageEventParameterKey.allowlist))
        #expect(!keys.contains("title"))
        #expect(!keys.contains("speaker"))
        #expect(!keys.contains("query"))
        #expect(!keys.contains("email"))
        #expect(!keys.contains("user_id"))
        #expect(!keys.contains("note_text"))
        #expect(!keys.contains("transcript"))
        #expect(!keys.contains("summary"))
        #expect(backend.events[0].parameters["service_type"] == "Sermon")
    }

    @Test func unknownEventNamesAreDropped() {
        let backend = MockAnalyticsBackend()
        let service = makeService(backend: backend)
        service.logEvent("daily_page_opened", parameters: nil)
        service.logEvent("screen_view", parameters: ["screen": "home"])
        #expect(backend.events.isEmpty)
    }

    @Test func optOutStopsAllEvents() {
        let backend = MockAnalyticsBackend()
        var enabled = true
        let service = makeService(backend: backend, enabled: { enabled })

        service.logEvent(UsageEvent.appOpened.rawValue, parameters: nil)
        #expect(backend.events.count == 1)

        enabled = false
        for event in UsageEvent.allCases {
            service.logEvent(event.rawValue, parameters: ["title": "should not send"])
        }
        service.setUserProperty("abc", forName: "user_id")
        service.applicationDidBecomeActive()
        #expect(backend.events.count == 1)
        #expect(backend.userProperties.isEmpty)
    }

    @Test func setUserPropertyNeverForwardsIdentityOrAnyProperty() {
        let backend = MockAnalyticsBackend()
        let service = makeService(backend: backend)

        service.setUserProperty("abc-123", forName: "user_id")
        service.setUserProperty("user@example.com", forName: "email")
        service.setUserProperty("premium", forName: "entitlement_tier")
        #expect(backend.userProperties.isEmpty)
    }

    @Test func appOpenedLogsOncePerForegroundPeriod() {
        let backend = MockAnalyticsBackend()
        let service = makeService(backend: backend)

        service.applicationDidBecomeActive()
        service.applicationDidBecomeActive()
        #expect(backend.eventNames() == ["app_opened"])

        service.applicationDidEnterBackground()
        service.applicationDidBecomeActive()
        #expect(backend.eventNames() == ["app_opened", "app_opened"])
    }

    @Test func audioPlaybackStartIsOncePerTransitionIntoPlaying() {
        #expect(AudioPlaybackUsage.shouldLogStart(wasPlaying: false))
        #expect(!AudioPlaybackUsage.shouldLogStart(wasPlaying: true))
    }

    @Test func nonRecordingListedEventUsesLiveEntitlementNotHardcodedFree() {
        let backend = MockAnalyticsBackend()
        let previous = UsageEntitlementSource.shared.current()
        UsageEntitlementSource.shared.update("premium")
        defer { UsageEntitlementSource.shared.update(previous) }

        let service = AnalyticsService(
            backend: backend,
            isEnabled: { true },
            now: { Self.sunday },
            calendar: Self.gregorianUTC
        )
        service.logEvent(UsageEvent.searchUsed.rawValue, parameters: nil)
        #expect(backend.events.count == 1)
        #expect(backend.events[0].parameters["entitlement_tier"] == "premium")
        #expect(backend.events[0].name == "search_used")
    }

    @Test func missingEntitlementUsesInjectedProvider() {
        let backend = MockAnalyticsBackend()
        var tier = "premium"
        let service = makeService(backend: backend, tier: { tier })
        service.logEvent(UsageEvent.searchUsed.rawValue, parameters: nil)
        #expect(backend.events[0].parameters["entitlement_tier"] == "premium")
        tier = "free"
        service.logEvent(UsageEvent.sermonOpened.rawValue, parameters: nil)
        #expect(backend.events[1].parameters["entitlement_tier"] == "free")
    }

    @Test func entitlementSourceStoresNonEmptyTierAndFallsBackToFree() {
        let source = UsageEntitlementSource()
        source.update("premium")
        #expect(source.current() == "premium")
        source.update(nil)
        #expect(source.current() == "free")
        source.update("")
        #expect(source.current() == "free")
    }

    @Test func optOutDisablesFirebaseCollectionAndStopsListedEvents() {
        let backend = MockAnalyticsBackend()
        let previous = UsageAnalyticsEnabledSource.shared.current()
        defer { UsageAnalyticsEnabledSource.shared.update(previous) }

        UsageAnalyticsConsent.apply(false, backend: backend)
        let service = AnalyticsService(
            backend: backend,
            now: { Self.sunday },
            calendar: Self.gregorianUTC
        )
        for event in UsageEvent.allCases {
            service.logEvent(event.rawValue, parameters: nil)
        }
        service.setUserProperty("abc", forName: "user_id")
        service.applicationDidBecomeActive()

        #expect(backend.collectionEnabledCalls == [false])
        #expect(backend.events.isEmpty)
        #expect(backend.userProperties.isEmpty)
    }

    @Test func optInReenablesFirebaseCollection() {
        let backend = MockAnalyticsBackend()
        let previous = UsageAnalyticsEnabledSource.shared.current()
        defer { UsageAnalyticsEnabledSource.shared.update(previous) }

        UsageAnalyticsConsent.apply(false, backend: backend)
        UsageAnalyticsConsent.apply(true, backend: backend)
        let service = AnalyticsService(
            backend: backend,
            now: { Self.sunday },
            calendar: Self.gregorianUTC
        )
        service.logEvent(UsageEvent.searchUsed.rawValue, parameters: nil)

        #expect(backend.collectionEnabledCalls == [false, true])
        #expect(backend.eventNames() == ["search_used"])
    }

    @Test func persistedOptOutIsAppliedBeforeFirebaseConfigure() {
        let backend = MockAnalyticsBackend()
        let previous = UsageAnalyticsEnabledSource.shared.current()
        defer { UsageAnalyticsEnabledSource.shared.update(previous) }

        var collectionAtConfigure: Bool?
        var configureCallCount = 0
        UsageAnalyticsConsent.applyThenConfigure(
            enabled: false,
            backend: backend,
            configureFirebase: {
                configureCallCount += 1
                collectionAtConfigure = backend.collectionEnabledCalls.last
            }
        )

        #expect(configureCallCount == 1)
        #expect(collectionAtConfigure == false)
        #expect(backend.collectionEnabledCalls == [false, false])
        #expect(UsageAnalyticsEnabledSource.shared.current() == false)
    }

    /// 1.0.1 opt-out must be reapplied after `FirebaseApp.configure()` so the
    /// first 1.0.2 launch does not emit automatic events. Order is
    /// apply(value) → configure → apply(value) for both ON and OFF.
    @Test(arguments: [false, true])
    func applyThenConfigureReappliesCollectionAfterConfigure(_ enabled: Bool) {
        let backend = MockAnalyticsBackend()
        let previous = UsageAnalyticsEnabledSource.shared.current()
        defer { UsageAnalyticsEnabledSource.shared.update(previous) }

        var collectionCallsAtConfigure: [Bool] = []
        var configureCallCount = 0
        UsageAnalyticsConsent.applyThenConfigure(
            enabled: enabled,
            backend: backend,
            configureFirebase: {
                configureCallCount += 1
                collectionCallsAtConfigure = backend.collectionEnabledCalls
            }
        )

        #expect(configureCallCount == 1)
        #expect(collectionCallsAtConfigure == [enabled])
        #expect(backend.collectionEnabledCalls == [enabled, enabled])
        #expect(UsageAnalyticsEnabledSource.shared.current() == enabled)
    }

    @Test func entitlementTierFollowsProductionSyncWhenUserIdUnchanged() {
        let backend = MockAnalyticsBackend()
        let previous = UsageEntitlementSource.shared.current()
        defer { UsageEntitlementSource.shared.update(previous) }

        let userId = UUID()
        let user = User(
            id: userId,
            email: "tier-sync@example.com",
            name: "Tier Sync",
            subscriptionTier: "free",
            subscriptionStatus: "free"
        )
        UsageEntitlementSource.shared.update(user.subscriptionTier)

        let service = AnalyticsService(
            backend: backend,
            now: { Self.sunday },
            calendar: Self.gregorianUTC
        )
        service.logEvent(UsageEvent.searchUsed.rawValue, parameters: nil)
        #expect(backend.events[0].parameters["entitlement_tier"] == "free")

        user.subscriptionTier = "premium"
        UsageEntitlementSync.apply(user.subscriptionTier)
        service.logEvent(UsageEvent.sermonOpened.rawValue, parameters: nil)

        #expect(user.id == userId)
        #expect(backend.events[1].parameters["entitlement_tier"] == "premium")
        #expect(backend.events[1].name == "sermon_opened")
    }

    @Test func productionDefaultsReadThreadSafeEnabledSnapshot() {
        let backend = MockAnalyticsBackend()
        let previous = UsageAnalyticsEnabledSource.shared.current()
        defer { UsageAnalyticsEnabledSource.shared.update(previous) }

        UsageAnalyticsEnabledSource.shared.update(false)
        let service = AnalyticsService(
            backend: backend,
            now: { Self.sunday },
            calendar: Self.gregorianUTC
        )
        service.logEvent(UsageEvent.recordingStarted.rawValue, parameters: nil)
        service.logEvent(UsageEvent.searchUsed.rawValue, parameters: nil)
        #expect(backend.events.isEmpty)

        UsageAnalyticsEnabledSource.shared.update(true)
        service.logEvent(UsageEvent.recordingStarted.rawValue, parameters: nil)
        #expect(backend.eventNames() == ["recording_started"])
    }
}
