import Foundation
#if canImport(FirebaseAnalytics)
import FirebaseAnalytics
#endif

/// Sink used by `AnalyticsService` so tests can record events without Firebase.
protocol AnalyticsBackend {
    func logEvent(_ name: String, parameters: [String: Any]?)
    func setUserProperty(_ value: String?, forName name: String)
    func setAnalyticsCollectionEnabled(_ enabled: Bool)
}

struct FirebaseAnalyticsBackend: AnalyticsBackend {
    func logEvent(_ name: String, parameters: [String: Any]?) {
        #if canImport(FirebaseAnalytics)
        Analytics.logEvent(name, parameters: parameters)
        #endif
    }

    func setUserProperty(_ value: String?, forName name: String) {
        #if canImport(FirebaseAnalytics)
        Analytics.setUserProperty(value, forName: name)
        #endif
    }

    func setAnalyticsCollectionEnabled(_ enabled: Bool) {
        #if canImport(FirebaseAnalytics)
        Analytics.setAnalyticsCollectionEnabled(enabled)
        #endif
    }
}

struct NullAnalyticsBackend: AnalyticsBackend {
    func logEvent(_ name: String, parameters: [String: Any]?) {}
    func setUserProperty(_ value: String?, forName name: String) {}
    func setAnalyticsCollectionEnabled(_ enabled: Bool) {}
}

/// Applies the existing Settings `analyticsEnabled` switch to the thread-safe
/// snapshot and to Firebase collection. App root and view sites share this.
enum UsageAnalyticsConsent {
    static func apply(_ enabled: Bool, backend: any AnalyticsBackend) {
        UsageAnalyticsEnabledSource.shared.update(enabled)
        backend.setAnalyticsCollectionEnabled(enabled)
    }

    /// Persisted opt-out must run before `FirebaseApp.configure()` so automatic
    /// events (`first_open`, `session_start`, `user_engagement`) are not emitted
    /// on launch for a user who already opted out. Reapply the same value after
    /// configure so a 1.0.1 opt-out still wins on the first 1.0.2 launch
    /// (`FirebaseApp.configure()` can reset collection).
    static func applyThenConfigure(
        enabled: Bool,
        backend: any AnalyticsBackend,
        configureFirebase: () -> Void
    ) {
        apply(enabled, backend: backend)
        configureFirebase()
        apply(enabled, backend: backend)
    }
}

/// Production path write sites call after a tier change that keeps the same user id.
enum UsageEntitlementSync {
    static func apply(_ tier: String?) {
        UsageEntitlementSource.shared.update(tier)
    }
}

/// Thread-safe snapshot of the signed-in user's subscription tier so events
/// that do not pass `entitlement_tier` still get the real value, including
/// from `RecordingService` off the main actor.
final class UsageEntitlementSource: @unchecked Sendable {
    static let shared = UsageEntitlementSource()

    private let lock = NSLock()
    private var tier: String = "free"

    func current() -> String {
        lock.lock()
        defer { lock.unlock() }
        return tier
    }

    func update(_ newTier: String?) {
        let value: String
        if let newTier, !newTier.isEmpty {
            value = newTier
        } else {
            value = "free"
        }
        lock.lock()
        tier = value
        lock.unlock()
    }
}

/// Thread-safe snapshot of Settings "Usage Analytics" so `RecordingService`
/// (not MainActor) can read the opt-out without racing `@Published`.
final class UsageAnalyticsEnabledSource: @unchecked Sendable {
    static let shared = UsageAnalyticsEnabledSource()

    private let lock = NSLock()
    private var enabled: Bool = true

    func current() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func update(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }
}

/// Firebase Analytics implementation of `AnalyticsServiceProtocol` (TAB-133).
///
/// Built once at the app root and injected. Unknown event names and
/// disallowed parameter keys are dropped. Identity is never sent as a user
/// property. The Settings "Usage Analytics" switch (`analyticsEnabled`)
/// gates every call.
final class AnalyticsService: AnalyticsServiceProtocol {
    private let backend: any AnalyticsBackend
    private let isEnabled: () -> Bool
    private let entitlementTier: () -> String
    private let now: () -> Date
    private let calendar: Calendar
    private let lock = NSLock()
    private var didLogCurrentForeground = false

    init(
        backend: any AnalyticsBackend = FirebaseAnalyticsBackend(),
        isEnabled: @escaping () -> Bool = { UsageAnalyticsEnabledSource.shared.current() },
        entitlementTier: @escaping () -> String = { UsageEntitlementSource.shared.current() },
        now: @escaping () -> Date = { Date() },
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) {
        self.backend = backend
        self.isEnabled = isEnabled
        self.entitlementTier = entitlementTier
        self.now = now
        self.calendar = calendar
    }

    func logEvent(_ name: String, parameters: [String: Any]?) {
        guard isEnabled() else { return }
        guard UsageEvent.allowedNames.contains(name) else { return }

        var merged: [String: Any] = parameters ?? [:]
        if merged[UsageEventParameterKey.dayOfWeek.rawValue] == nil {
            merged[UsageEventParameterKey.dayOfWeek.rawValue] = UsageEventParameters.dayOfWeek(
                for: now(),
                calendar: calendar
            )
        }
        if merged[UsageEventParameterKey.entitlementTier.rawValue] == nil {
            merged[UsageEventParameterKey.entitlementTier.rawValue] = entitlementTier()
        }

        let filtered = Dictionary(uniqueKeysWithValues: merged.compactMap { key, value -> (String, Any)? in
            guard UsageEventParameterKey.allowlist.contains(key) else { return nil }
            return (key, value)
        })
        backend.logEvent(name, parameters: filtered.isEmpty ? nil : filtered)
    }

    /// TAB-133: never send a user id, email, or other identity as a user property.
    /// This implementation sends no user properties at all.
    func setUserProperty(_ value: String?, forName name: String) {
        guard isEnabled() else { return }
        if UsageEventIdentity.isBlocked(name) { return }
        return
    }

    /// App-opened is logged once per foreground period from the app root
    /// (not from `MainAppView.init`).
    func applicationDidBecomeActive(entitlementTier: String? = nil) {
        lock.lock()
        let alreadyLogged = didLogCurrentForeground
        if !alreadyLogged {
            didLogCurrentForeground = true
        }
        lock.unlock()
        guard !alreadyLogged else { return }
        logEvent(
            UsageEvent.appOpened.rawValue,
            parameters: UsageEventParameters.make(entitlementTier: entitlementTier)
        )
    }

    func applicationDidEnterBackground() {
        lock.lock()
        didLogCurrentForeground = false
        lock.unlock()
    }
}
