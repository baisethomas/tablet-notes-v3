import Foundation
import SwiftData
import Testing
import UserNotifications
@testable import TabletNotes

/// TAB-133: each listed event is logged from its real action site, once per action.
@MainActor
struct AnalyticsUsageCallSiteTests {
    private let isolated = IsolatedRecoveryStore()

    private func makeModelContext() throws -> ModelContext {
        isolated.defaults.removeObject(forKey: "SermonService.localDataOwnerUserId")
        let schema = Schema([
            Sermon.self,
            Note.self,
            Transcript.self,
            Summary.self,
            ProcessingJob.self,
            TranscriptSegment.self,
            ChatMessage.self,
            User.self,
            UserNotificationSettings.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    private func makeRecordingService() -> RecordingService {
        let engine = MockAudioCaptureEngine()
        let mockAuthService = MockAuthService()
        mockAuthService.setAuthState(.authenticated(MockAuthService.createMockUser(tier: "premium")))
        let authManager = AuthenticationManager(authService: mockAuthService)
        return RecordingService(
            captureEngine: engine,
            authManager: authManager,
            recoveryStore: isolated.store
        )
    }

    private func makeSermonService(modelContext: ModelContext) -> SermonService {
        let mockAuthService = MockAuthService()
        mockAuthService.setAuthState(.authenticated(MockAuthService.createMockUser(tier: "free")))
        let authManager = AuthenticationManager(authService: mockAuthService)
        return SermonService(
            modelContext: modelContext,
            authManager: authManager,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
    }

    @Test func recordingStartAndStopEachLogOnce() async throws {
        let analytics = MockAnalyticsService()
        let service = makeRecordingService()
        service.analytics = analytics

        service.prepareRecoverySession(sessionId: "session-analytics")
        try await service.startRecording(serviceType: "Sunday Service")
        #expect(analytics.eventNames() == ["recording_started"])
        #expect(analytics.events[0].parameters["service_type"] == "Sunday Service")
        #expect(!analytics.events[0].parameters.keys.contains("title"))

        _ = service.stopRecording()
        #expect(analytics.eventNames() == ["recording_started", "recording_completed"])
        #expect(analytics.events.last?.parameters["service_type"] == "Sunday Service")

        _ = service.stopRecording()
        #expect(analytics.eventNames() == ["recording_started", "recording_completed"])
    }

    @Test func noteWrittenLogsOnceOnFirstPersistAndAgainOnLaterEdit() {
        let analytics = MockAnalyticsService()
        let sessionId = "analytics-note-\(UUID().uuidString)"
        let notes = NoteService(sessionId: sessionId)
        notes.analytics = analytics
        defer { notes.clearSession() }

        notes.stagePrimaryNoteText("draft", timestamp: 1)
        #expect(analytics.events.isEmpty)

        notes.upsertPrimaryNote(text: "first sentence", timestamp: 12)
        #expect(analytics.eventNames() == ["note_written"])

        notes.upsertPrimaryNote(text: "first sentence, continued", timestamp: 20)
        #expect(analytics.eventNames() == ["note_written"])

        notes.flushPersistedNotes()
        #expect(analytics.eventNames() == ["note_written"])

        if let id = notes.currentNotes.first?.id {
            notes.updateNote(id: id, newText: "edited afterwards")
        }
        #expect(analytics.eventNames() == ["note_written", "note_written"])

        notes.addNote(text: "a second note", timestamp: 40)
        #expect(analytics.eventNames() == ["note_written", "note_written", "note_written"])
    }

    @Test func noteWrittenLogsOnFlushWhenKeystrokesAlreadyStaged() {
        let analytics = MockAnalyticsService()
        let notes = NoteService(sessionId: "analytics-flush-\(UUID().uuidString)")
        notes.analytics = analytics
        defer { notes.clearSession() }

        notes.stagePrimaryNoteText("typed during recording", timestamp: 8)
        #expect(analytics.events.isEmpty)

        notes.upsertPrimaryNote(text: "typed during recording", timestamp: 8)
        #expect(analytics.events.isEmpty)

        notes.flushPersistedNotes()
        #expect(analytics.eventNames() == ["note_written"])

        notes.flushPersistedNotes()
        #expect(analytics.eventNames() == ["note_written"])
    }

    @Test func searchUsedLogsOnceWhenQueryBecomesNonEmpty() throws {
        let analytics = MockAnalyticsService()
        let modelContext = try makeModelContext()
        let sermonService = makeSermonService(modelContext: modelContext)
        sermonService.setAnalytics(analytics)

        sermonService.searchText = "rom"
        #expect(analytics.eventNames() == ["search_used"])
        #expect(analytics.events[0].parameters["query"] == nil)

        sermonService.searchText = "romans"
        #expect(analytics.eventNames() == ["search_used"])

        sermonService.clearSearch()
        sermonService.searchText = "john"
        #expect(analytics.eventNames() == ["search_used", "search_used"])
    }

    @Test func sermonOpenedLogsOncePerOpenWithoutTitleOrSpeaker() {
        let analytics = MockAnalyticsService()
        let older = Sermon(
            title: "Must not appear",
            audioFileName: "older.m4a",
            date: Date(timeIntervalSince1970: 1),
            serviceType: "Sunday Service",
            speaker: "Jane Doe"
        )
        let newest = Sermon(
            title: "Also must not appear",
            audioFileName: "newest.m4a",
            date: Date(timeIntervalSince1970: 2),
            serviceType: "Bible Study",
            speaker: "John Doe"
        )
        let sermons = [older, newest]

        UsageEventCallSites.logSermonOpened(analytics: analytics, sermonId: older.id, sermons: sermons)
        #expect(analytics.eventNames() == ["sermon_opened"])
        #expect(analytics.events[0].parameters["service_type"] == "Sunday Service")
        #expect(analytics.events[0].parameters["is_newest_sermon"] == "false")
        #expect(analytics.events[0].parameters["title"] == nil)
        #expect(analytics.events[0].parameters["speaker"] == nil)

        UsageEventCallSites.logSermonOpened(analytics: analytics, sermonId: newest.id, sermons: sermons)
        #expect(analytics.eventNames() == ["sermon_opened", "sermon_opened"])
        #expect(analytics.events[1].parameters["is_newest_sermon"] == "true")
        #expect(analytics.events[1].parameters["service_type"] == "Bible Study")
    }

    @Test func audioPlaybackStartedLogsOncePerTransitionIntoPlaying() {
        let analytics = MockAnalyticsService()
        let older = Sermon(
            title: "Must not appear",
            audioFileName: "older.m4a",
            date: Date(timeIntervalSince1970: 1),
            serviceType: "Sunday Service",
            speaker: "Jane Doe"
        )
        let newest = Sermon(
            title: "Also must not appear",
            audioFileName: "newest.m4a",
            date: Date(timeIntervalSince1970: 2),
            serviceType: "Bible Study",
            speaker: "John Doe"
        )

        UsageEventCallSites.logAudioPlaybackStartedIfNeeded(
            analytics: analytics,
            wasPlaying: false,
            sermon: newest,
            sermons: [older, newest]
        )
        #expect(analytics.eventNames() == ["audio_playback_started"])
        #expect(analytics.events[0].parameters["service_type"] == "Bible Study")
        #expect(analytics.events[0].parameters["is_newest_sermon"] == "true")
        #expect(analytics.events[0].parameters["title"] == nil)
        #expect(analytics.events[0].parameters["speaker"] == nil)

        UsageEventCallSites.logAudioPlaybackStartedIfNeeded(
            analytics: analytics,
            wasPlaying: true,
            sermon: newest,
            sermons: [older, newest]
        )
        #expect(analytics.eventNames() == ["audio_playback_started"])
    }

    @Test func notificationOpenLogsOncePerTap() {
        let analytics = MockAnalyticsService()
        let router = ScriptureReminderTapRouter()
        router.analytics = analytics
        let sermonId = UUID()

        router.handleOpenedNotification(sermonId: sermonId)
        #expect(analytics.eventNames() == ["notification_opened"])
        #expect(router.pendingSermonId == sermonId)

        router.handleOpenedNotification(sermonId: UUID())
        #expect(analytics.eventNames() == ["notification_opened", "notification_opened"])
    }

    @Test func notificationDelegateDefaultActionMapsToOpenedEvent() {
        let analytics = MockAnalyticsService()
        let router = ScriptureReminderTapRouter()
        router.analytics = analytics
        let sermonId = UUID()
        let content = UNMutableNotificationContent()
        content.userInfo = [ScriptureReminderScheduler.sermonIdUserInfoKey: sermonId.uuidString]

        let mapped = ScriptureReminderTapRouter.sermonIdForDefaultOpen(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            content: content
        )
        #expect(mapped == sermonId)
        if let mapped {
            router.handleOpenedNotification(sermonId: mapped)
        }
        #expect(analytics.eventNames() == ["notification_opened"])
        #expect(router.pendingSermonId == sermonId)

        #expect(
            ScriptureReminderTapRouter.sermonIdForDefaultOpen(
                actionIdentifier: UNNotificationDismissActionIdentifier,
                content: content
            ) == nil
        )
    }

    @Test func callSitePayloadsNeverIncludeContentOrIdentityKeys() async throws {
        let analytics = MockAnalyticsService()
        let service = makeRecordingService()
        service.analytics = analytics
        try await service.startRecording(serviceType: "Sermon")
        _ = service.stopRecording()

        let notes = NoteService(sessionId: "analytics-keys-\(UUID().uuidString)")
        notes.analytics = analytics
        defer { notes.clearSession() }
        notes.upsertPrimaryNote(text: "this text must not be logged", timestamp: 3)

        let forbidden: Set<String> = [
            "title", "speaker", "query", "email", "user_id",
            "note_text", "transcript", "summary", "text"
        ]
        for event in analytics.events {
            let keys = Set(event.parameters.keys)
            #expect(keys.isDisjoint(with: forbidden))
            #expect(event.parameters.values.contains(where: { $0.contains("@") }) == false)
        }
    }
}
