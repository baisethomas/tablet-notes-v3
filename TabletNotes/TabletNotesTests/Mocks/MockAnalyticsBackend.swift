import Foundation
@testable import TabletNotes

/// Records analytics calls for TAB-133 tests. Thread-safe so RecordingService
/// (not main-actor) can log without racing the assertion.
final class MockAnalyticsBackend: AnalyticsBackend, @unchecked Sendable {
    struct LoggedEvent {
        let name: String
        let parameters: [String: String]
    }

    private let lock = NSLock()
    private var _events: [LoggedEvent] = []
    private var _userProperties: [(name: String, value: String?)] = []
    private var _collectionEnabledCalls: [Bool] = []

    var events: [LoggedEvent] {
        lock.lock(); defer { lock.unlock() }
        return _events
    }

    var userProperties: [(name: String, value: String?)] {
        lock.lock(); defer { lock.unlock() }
        return _userProperties
    }

    var collectionEnabledCalls: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return _collectionEnabledCalls
    }

    func logEvent(_ name: String, parameters: [String: Any]?) {
        let stringParams = (parameters ?? [:]).reduce(into: [String: String]()) { acc, pair in
            acc[pair.key] = String(describing: pair.value)
        }
        lock.lock()
        _events.append(LoggedEvent(name: name, parameters: stringParams))
        lock.unlock()
    }

    func setUserProperty(_ value: String?, forName name: String) {
        lock.lock()
        _userProperties.append((name, value))
        lock.unlock()
    }

    func setAnalyticsCollectionEnabled(_ enabled: Bool) {
        lock.lock()
        _collectionEnabledCalls.append(enabled)
        lock.unlock()
    }

    func eventNames() -> [String] {
        events.map(\.name)
    }

    func parameterKeys(at index: Int) -> Set<String> {
        Set(events[index].parameters.keys)
    }
}

/// Protocol-level mock for call-site tests that inject `AnalyticsServiceProtocol`
/// without going through `AnalyticsService`'s allowlist (the allowlist is
/// covered separately). Call sites should still only send allowlisted keys.
final class MockAnalyticsService: AnalyticsServiceProtocol, @unchecked Sendable {
    struct LoggedEvent {
        let name: String
        let parameters: [String: String]
    }

    private let lock = NSLock()
    private var _events: [LoggedEvent] = []
    private var _userProperties: [(name: String, value: String?)] = []

    var events: [LoggedEvent] {
        lock.lock(); defer { lock.unlock() }
        return _events
    }

    var userProperties: [(name: String, value: String?)] {
        lock.lock(); defer { lock.unlock() }
        return _userProperties
    }

    func logEvent(_ name: String, parameters: [String: Any]?) {
        let stringParams = (parameters ?? [:]).reduce(into: [String: String]()) { acc, pair in
            acc[pair.key] = String(describing: pair.value)
        }
        lock.lock()
        _events.append(LoggedEvent(name: name, parameters: stringParams))
        lock.unlock()
    }

    func setUserProperty(_ value: String?, forName name: String) {
        lock.lock()
        _userProperties.append((name, value))
        lock.unlock()
    }

    func eventNames() -> [String] {
        events.map(\.name)
    }
}
