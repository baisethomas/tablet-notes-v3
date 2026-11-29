import Foundation

protocol AnalyticsBackend {
    func logEvent(_ name: String, parameters: [String: Any]?)
    func setUserProperty(_ value: String?, forName name: String)
}

struct FirebaseAnalyticsBackend: AnalyticsBackend {
    func logEvent(_ name: String, parameters: [String: Any]?) {}
    func setUserProperty(_ value: String?, forName name: String) {}
}

struct NullAnalyticsBackend: AnalyticsBackend {
    func logEvent(_ name: String, parameters: [String: Any]?) {}
    func setUserProperty(_ value: String?, forName name: String) {}
}

/// Stub for TAB-133 red-before-green. Forwards every call with no opt-out,
/// allowlist, or identity guard so the new tests fail without the fix.
final class AnalyticsService: AnalyticsServiceProtocol {
    private let backend: any AnalyticsBackend
    private let isEnabled: () -> Bool
    private let entitlementTier: () -> String
    private let now: () -> Date
    private let calendar: Calendar

    init(
        backend: any AnalyticsBackend = FirebaseAnalyticsBackend(),
        isEnabled: @escaping () -> Bool = { true },
        entitlementTier: @escaping () -> String = { "free" },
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
        backend.logEvent(name, parameters: parameters)
    }

    func setUserProperty(_ value: String?, forName name: String) {
        backend.setUserProperty(value, forName: name)
    }

    func applicationDidBecomeActive(entitlementTier: String? = nil) {
        logEvent(UsageEvent.appOpened.rawValue, parameters: nil)
    }

    func applicationDidEnterBackground() {}
}
