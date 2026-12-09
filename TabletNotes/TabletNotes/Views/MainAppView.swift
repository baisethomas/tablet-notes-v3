import SwiftUI
import SwiftData
import Foundation
import Combine
// Import models and services from their relative paths

// Add these imports if the models/services are in subfolders
// If not, ensure these files are in the same target
// import TabletNotes.Models
// import TabletNotes.Services

// Centralized navigation enum
enum AppScreen {
    case onboarding
    case home
    case recording(serviceType: String?)
    case sermonDetail(id: UUID)
    case sermons
    case settings
    case account
}

struct MainAppView: View {
    let modelContext: ModelContext
    @State private var currentScreen: AppScreen = .home
    @State private var showServiceTypeModal = false
    @State private var selectedServiceType: String? = nil
    @State private var showSplash = true
    @State private var onboardingReturnScreen: AppScreen = .home // Track where to return after tutorial
    /// Note-session id for the recording in progress + the guarded rule for
    /// ending one (TAB-109): a save completion may only clear the session it
    /// saved, never the session of a newer, still-live recording.
    @State private var noteSession = RecordingNoteSession()
    @State private var currentRecordingServiceType: String? = nil // Track what type of service is being recorded
    @State private var cancellables = Set<AnyCancellable>() // Store Combine subscriptions for mini player
    @State private var sermonService: SermonService
    @StateObject private var settingsService = SettingsService.shared
    @State private var recordingService = RecordingService()
    @StateObject private var transcriptionService = TranscriptionService()
    @StateObject private var trialPromptManager = TrialPromptManager.shared
    private let authManager = AuthenticationManager.shared
    @State private var showTrialPrompt = false
    /// Consume-once handoff to SettingsView: the trial modal's Subscribe
    /// button opens Settings WITH the subscription sheet (TAB-106).
    @State private var pendingSubscriptionPrompt = false
    @State private var syncService: SyncService
    @StateObject private var backgroundSyncManager: BackgroundSyncManager
    @State private var recordingSaveErrorMessage: String? = nil
    @State private var pendingRecordingSave: PendingRecordingSave? = nil
    private let processingCoordinator = SermonProcessingCoordinator.shared
    /// Built by the app root (TAB-119); nil only in previews.
    private let scriptureReminderScheduler: ScriptureReminderScheduler?
    /// Built by the app root (TAB-133).
    private let analyticsService: any AnalyticsServiceProtocol
    private let reminderTapRouter = ScriptureReminderTapRouter.shared

    private struct PendingRecordingSave {
        let audioURL: URL
        let serviceType: String
        /// The note session of THIS recording, captured when the save first
        /// ran — a retry must attach these notes, not whatever session is
        /// current by then (TAB-109).
        let sessionId: String
    }

    /// The services are built ONCE by the app root and handed in (TAB-114).
    /// This initializer re-runs on every parent re-render (a foreground auth
    /// recheck is enough); `State(initialValue:)` keeps only the first value,
    /// but constructing a SermonService here still ran its side effects —
    /// fetch, interrupted-recording scan, auth observers — on a throwaway
    /// instance, mid-recording. Nothing with side effects may be built here.
    init(
        modelContext: ModelContext,
        sermonService: SermonService,
        syncService: SyncService,
        scriptureReminderScheduler: ScriptureReminderScheduler? = nil,
        analyticsService: any AnalyticsServiceProtocol
    ) {
        self.modelContext = modelContext
        self.scriptureReminderScheduler = scriptureReminderScheduler
        self.analyticsService = analyticsService
        _sermonService = State(initialValue: sermonService)
        _syncService = State(initialValue: syncService)
        _backgroundSyncManager = StateObject(
            wrappedValue: BackgroundSyncManager(processingCoordinator: SermonProcessingCoordinator.shared)
        )

        // Check if user has seen onboarding before
        if !UserDefaults.standard.bool(forKey: "hasSeenOnboarding") {
            _currentScreen = State(initialValue: .onboarding)
        }
    }

    var body: some View {
        if showSplash {
            BrandSplashView {
                withAnimation(.easeInOut(duration: 0.5)) {
                    showSplash = false
                }
            }
        } else {
            NavigationStack {
                ZStack(alignment: .bottom) {
                destinationView(for: currentScreen)

                // Show footer and mini-player together when not in onboarding, settings, or account
                if !isOnboardingScreen(currentScreen) && !isSettingsOrAccountScreen(currentScreen) {
                    VStack(spacing: 0) {
                        Spacer()

                        // Show mini-player above footer when recording
                        if recordingService.isRecording,
                           let serviceType = currentRecordingServiceType,
                           !isRecordingScreen(currentScreen) {
                            MiniPlayer(
                                serviceType: serviceType,
                                duration: recordingService.recordingDuration,
                                isRecording: recordingService.isRecording,
                                isPaused: recordingService.isPaused,
                                onTap: {
                                    // Navigate back to recording screen
                                    currentScreen = .recording(serviceType: serviceType)
                                },
                                onPlayPause: {
                                    // Handle pause/resume
                                    do {
                                        if recordingService.isPaused {
                                            try recordingService.resumeRecording()
                                            print("[MiniPlayer] Recording resumed")
                                        } else {
                                            try recordingService.pauseRecording()
                                            print("[MiniPlayer] Recording paused")
                                        }
                                    } catch {
                                        print("[MiniPlayer] Failed to pause/resume recording: \(error)")
                                    }
                                },
                                onStop: {
                                    // Stop recording and process
                                    Task {
                                        // Stop the recording and get the audio URL
                                        let serviceType = currentRecordingServiceType
                                        let stopped = recordingService.stopRecordingForSave(fallbackSessionId: noteSession.sessionId)
                                        print("[MiniPlayer] Recording stopped")

                                        // Stop transcription service
                                        transcriptionService.stopTranscription()
                                        print("[MiniPlayer] Transcription stopped")

                                        await MainActor.run {
                                            if let stopped, let serviceType {
                                                saveCompletedRecording(audioURL: stopped.audioURL, serviceType: serviceType, sessionId: stopped.sessionId)
                                            }
                                        }
                                    }
                                }
                            )
                        }

                        FooterView(
                        selectedTab: tabForScreen(currentScreen),
                        isRecording: recordingService.isRecording,
                        isPaused: recordingService.isPaused,
                        onHome: { currentScreen = .home },
                        onRecord: { 
                            // Check if recording is in progress
                            if recordingService.isRecording {
                                // Handle pause/resume for active recording
                                do {
                                    if recordingService.isPaused {
                                        try recordingService.resumeRecording()
                                        print("[MainAppView] Recording resumed")
                                    } else {
                                        try recordingService.pauseRecording()
                                        print("[MainAppView] Recording paused")
                                    }
                                } catch {
                                    print("[MainAppView] Failed to pause/resume recording: \(error)")
                                }
                            } else {
                                // No recording in progress, show service type modal to start new recording
                                showServiceTypeModal = true 
                            }
                        },
                        onAccount: { currentScreen = .account }
                    )
                    }
                    // Keep the tab bar pinned to the bottom edge behind the keyboard
                    // (standard tab-bar behavior) instead of floating above it.
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                }

                // Show mini-player on settings/account screens when recording (no footer)
                if isSettingsOrAccountScreen(currentScreen),
                   recordingService.isRecording,
                   let serviceType = currentRecordingServiceType,
                   !isRecordingScreen(currentScreen) {
                    MiniPlayer(
                        serviceType: serviceType,
                        duration: recordingService.recordingDuration,
                        isRecording: recordingService.isRecording,
                        isPaused: recordingService.isPaused,
                        onTap: {
                            // Navigate back to recording screen
                            currentScreen = .recording(serviceType: serviceType)
                        },
                        onPlayPause: {
                            // Handle pause/resume
                            do {
                                if recordingService.isPaused {
                                    try recordingService.resumeRecording()
                                    print("[MiniPlayer] Recording resumed")
                                } else {
                                    try recordingService.pauseRecording()
                                    print("[MiniPlayer] Recording paused")
                                }
                            } catch {
                                print("[MiniPlayer] Failed to pause/resume recording: \(error)")
                            }
                        },
                        onStop: {
                            // Stop recording and process
                            Task {
                                // Stop the recording and get the audio URL
                                let serviceType = currentRecordingServiceType
                                let stopped = recordingService.stopRecordingForSave(fallbackSessionId: noteSession.sessionId)
                                print("[MiniPlayer] Recording stopped")

                                // Stop transcription service
                                transcriptionService.stopTranscription()
                                print("[MiniPlayer] Transcription stopped")

                                await MainActor.run {
                                    if let stopped, let serviceType {
                                        saveCompletedRecording(audioURL: stopped.audioURL, serviceType: serviceType, sessionId: stopped.sessionId)
                                    }
                                }
                            }
                        }
                    )
                    .padding(.bottom, 20) // Bottom padding for no-footer screens
                }
            }
            // Ignore only the container safe area (home indicator) so screens still
            // extend to the bottom edge, while keeping keyboard avoidance active for
            // every child screen (e.g. the recording notes editor).
            .ignoresSafeArea(.container, edges: .bottom)
            .background(Color.adaptiveBackground)
            .customColorScheme(settingsService.appTheme.colorScheme)
            .overlay(alignment: .top) {
                // Trial expiring soon banner
                if let user = authManager.currentUser,
                   case .trialExpiringSoon(let daysLeft) = user.trialState {
                    TrialExpiringBanner(daysLeft: daysLeft) {
                        currentScreen = .settings
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .overlay {
                // Trial expired modal
                if showTrialPrompt, let user = authManager.currentUser {
                    SubscriptionPromptModal(
                        trialState: user.trialState,
                        onDismiss: {
                            withAnimation {
                                showTrialPrompt = false
                                trialPromptManager.recordDismissal()
                            }
                        },
                        onSubscribe: {
                            withAnimation {
                                showTrialPrompt = false
                            }
                            // Land on Settings WITH the subscription sheet
                            // open — routing to the bare page left the user
                            // hunting for a paywall (TAB-106).
                            pendingSubscriptionPrompt = true
                            currentScreen = .settings
                        }
                    )
                    .transition(.opacity)
                }

            }
            .onAppear {
                // The note service refuses to retire the live recording's
                // session (TAB-113); the recovery manifest says which one that is.
                recordingService.fallbackNoteSessionProvider = { [noteSession] in
                    noteSession.sessionId
                }
                recordingService.analytics = analyticsService
                UsageAnalyticsConsent.apply(
                    settingsService.analyticsEnabled,
                    backend: FirebaseAnalyticsBackend()
                )
                UsageEntitlementSync.apply(authManager.currentUser?.subscriptionTier)
                NoteService.liveRecordingSessionProvider = { [recordingService] in
                    recordingService.liveNoteSessionId
                }
                // Inject syncService into sermonService
                sermonService.setSyncService(syncService)
                processingCoordinator.configure(
                    modelContext: modelContext,
                    sermonService: sermonService,
                    syncService: syncService
                )
                processingCoordinator.scriptureReminderScheduler = scriptureReminderScheduler
                if processingCoordinator.audioReuploader == nil {
                    processingCoordinator.audioReuploader = SermonAudioReuploader(modelContext: modelContext)
                }

                checkTrialStatus()
                openSermonFromReminderTapIfPending()

                Task { @MainActor in
                    await processingCoordinator.handleAppLaunch()
                }
            }
            .onChange(of: settingsService.analyticsEnabled) { _, enabled in
                UsageAnalyticsConsent.apply(enabled, backend: FirebaseAnalyticsBackend())
            }
            .onChange(of: reminderTapRouter.pendingSermonId) { _, _ in
                openSermonFromReminderTapIfPending()
            }
            .onChange(of: openedSermonId) { _, newId in
                logSermonOpenedIfNeeded(newId)
            }
            .onChange(of: authManager.currentUser?.subscriptionTier) { _, newTier in
                UsageEntitlementSync.apply(newTier)
            }
            .onChange(of: authManager.currentUser?.id) { _, newUserId in
                UsageEntitlementSync.apply(authManager.currentUser?.subscriptionTier)
                if newUserId != nil {
                    checkTrialStatus()
                }

                Task { @MainActor in
                    await processingCoordinator.handleAuthStateChange(userId: newUserId)
                }
            }
            .onReceive(recordingService.recordingStoppedPublisher) { stopped in
                // Auto-stop is handled here exclusively so a duration-limit
                // stop isn't lost while navigating to/from RecordingView
                // (PassthroughSubject does not replay to late subscribers).
                transcriptionService.stopTranscription()
                if let audioURL = stopped.audioURL, let serviceType = stopped.serviceType,
                   let sessionId = stopped.sessionId {
                    saveCompletedRecording(audioURL: audioURL, serviceType: serviceType, sessionId: sessionId)
                }
            }
            .alert(
                "Couldn't Save Recording",
                isPresented: Binding(
                    get: { recordingSaveErrorMessage != nil },
                    set: { if !$0 {
                        recordingSaveErrorMessage = nil
                        pendingRecordingSave = nil
                    } }
                )
            ) {
                Button("Cancel", role: .cancel) {}
                if pendingRecordingSave != nil {
                    Button("Retry") {
                        guard let pending = pendingRecordingSave else { return }
                        recordingSaveErrorMessage = nil
                        saveCompletedRecording(audioURL: pending.audioURL, serviceType: pending.serviceType, sessionId: pending.sessionId)
                    }
                }
            } message: {
                Text(recordingSaveErrorMessage ?? "")
            }
            .sheet(isPresented: $showServiceTypeModal) {
                VStack(spacing: 0) {
                    // Drag indicator
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: 36, height: 5)
                        .padding(.top, 12)
                        .padding(.bottom, 24)

                    Text("Select Service Type")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(Color.SV.onSurface)
                        .padding(.bottom, 24)

                    VStack(spacing: 0) {
                        ForEach(["Sermon", "Bible Study", "Youth Group", "Conference"], id: \.self) { type in
                            Button {
                                selectedServiceType = type
                                showServiceTypeModal = false

                                Task {
                                    let (canStart, reason) = await recordingService.canStartRecording()
                                    if !canStart {
                                        print("[MainAppView] Cannot start recording: \(reason ?? "Unknown limit")")
                                        return
                                    }

                                    do {
                                        // A fresh note session per recording: never inherit a
                                        // previous recording's notes, never be cleared as them.
                                        recordingService.prepareRecoverySession(sessionId: noteSession.begin())
                                        try await recordingService.startRecording(serviceType: type)
                                        print("[MainAppView] Recording started immediately for \(type)")

                                        let maxDuration = await recordingService.getMaxRecordingDuration()
                                        if let maxDuration = maxDuration {
                                            let maxMinutes = Int(maxDuration / 60)
                                            print("[MainAppView] Recording limit: \(maxMinutes) minutes")
                                        }

                                        await MainActor.run {
                                            currentRecordingServiceType = type
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                                currentScreen = .recording(serviceType: type)
                                            }
                                        }
                                    } catch {
                                        print("[MainAppView] Failed to start recording: \(error)")
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Circle()
                                        .fill(selectedServiceType == type ? Color.SV.onSurface : Color.clear)
                                        .frame(width: 8, height: 8)
                                    Text(type)
                                        .font(.system(size: 17))
                                        .foregroundColor(Color.SV.onSurface)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundColor(Color.secondary)
                                }
                                .padding(.horizontal, 24)
                                .padding(.vertical, 18)
                            }

                            if type != "Conference" {
                                Divider()
                                    .padding(.leading, 24)
                            }
                        }
                    }

                    Spacer()

                    Button {
                        showServiceTypeModal = false
                    } label: {
                        Text("DISMISS")
                            .font(.system(size: 13, weight: .medium))
                            .kerning(1.5)
                            .foregroundColor(Color.secondary)
                    }
                    .padding(.bottom, 32)
                }
                .frame(maxWidth: .infinity)
                .background(Color.SV.surfaceContainerLowest)
                .presentationDetents([.medium])
                .presentationDragIndicator(.hidden)
            }
        }
    }
    }

    func tabForScreen(_ screen: AppScreen) -> FooterTab {
        switch screen {
        case .onboarding: return .home // Default, though footer won't show
        case .home: return .home
        case .recording: return .record
        case .sermonDetail, .sermons: return .home
        case .settings: return .home
        case .account: return .account
        }
    }

    func isRecordingScreen(_ screen: AppScreen) -> Bool {
        if case .recording = screen {
            return true
        }
        return false
    }
    
    private func isOnboardingScreen(_ screen: AppScreen) -> Bool {
        if case .onboarding = screen {
            return true
        }
        return false
    }
    
    private func isSettingsOrAccountScreen(_ screen: AppScreen) -> Bool {
        switch screen {
        case .settings, .account:
            return true
        default:
            return false
        }
    }

    /// A scripture reminder tap opens its sermon (TAB-119). Checked on appear
    /// as well as on change: a cold-start tap can land before this view exists.
    private func openSermonFromReminderTapIfPending() {
        guard let sermonId = reminderTapRouter.consumePendingSermonId() else { return }
        currentScreen = .sermonDetail(id: sermonId)
    }

    private var openedSermonId: UUID? {
        if case .sermonDetail(let id) = currentScreen { return id }
        return nil
    }

    private func logSermonOpenedIfNeeded(_ sermonId: UUID?) {
        guard let sermonId else { return }
        UsageEventCallSites.logSermonOpened(
            analytics: analyticsService,
            sermonId: sermonId,
            sermons: sermonService.sermons
        )
    }

    private func checkTrialStatus() {
        guard let user = authManager.currentUser else { return }

        let trialState = user.trialState

        // Check if we should show the trial prompt
        if trialPromptManager.shouldShowPrompt(for: trialState) {
            withAnimation {
                showTrialPrompt = true
            }
        }
    }

    // MARK: - ViewBuilder for Navigation (Performance optimization - removes AnyView type erasure)
    @ViewBuilder
    private func destinationView(for screen: AppScreen) -> some View {
        switch screen {
        case .onboarding:
            OnboardingView(
                onComplete: {
                    // Only set hasSeenOnboarding to true if this is the first time
                    if case .home = onboardingReturnScreen {
                        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
                    }
                    currentScreen = onboardingReturnScreen
                },
                onSkip: {
                    // Only set hasSeenOnboarding to true if this is the first time
                    if case .home = onboardingReturnScreen {
                        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
                    }
                    currentScreen = onboardingReturnScreen
                }
            )
        case .home:
            SermonListView(
                sermonService: sermonService,
                onSermonSelected: { sermon in
                    currentScreen = .sermonDetail(id: sermon.id)
                },
                onSettings: {
                    currentScreen = .settings
                },
                onStartRecording: {
                    showServiceTypeModal = true
                }
            )
        case .recording(let serviceType):
            // Captured at render time: the completion below must finish the
            // session this screen recorded, not the one current when it fires.
            let recordingSessionId = noteSession.sessionId
            RecordingView(
                serviceType: serviceType ?? "Sermon",
                noteService: NoteService.shared(for: recordingSessionId),
                onNext: { sermonId in
                    sermonService.fetchSermons()
                    // Save is confirmed complete (completion handler) — end this recording's session.
                    finishRecordingSession(recordingSessionId)
                    currentScreen = .sermons
                },
                sermonService: sermonService,
                recordingService: recordingService,
                transcriptionService: transcriptionService
            )
        case .sermonDetail(let sermonID):
            SermonDetailView(
                sermonService: sermonService,
                authManager: authManager,
                sermonID: sermonID,
                onBack: { currentScreen = .sermons },
                scriptureReminders: scriptureReminderScheduler,
                analyticsService: analyticsService
            )
        case .sermons:
            SermonListView(
                sermonService: sermonService,
                onSermonSelected: { sermon in
                    currentScreen = .sermonDetail(id: sermon.id)
                },
                onSettings: {
                    currentScreen = .settings
                },
                onStartRecording: {
                    showServiceTypeModal = true
                }
            )
        case .settings:
            SettingsView(
                openSubscriptionOnAppear: $pendingSubscriptionPrompt,
                onNext: {
                    currentScreen = .home
                },
                onShowOnboarding: {
                    onboardingReturnScreen = .settings
                    currentScreen = .onboarding
                },
                onNavigateToAccount: {
                    currentScreen = .account
                },
                scriptureReminders: scriptureReminderScheduler
            )
        case .account:
            AccountView(
                onBack: {
                    currentScreen = .home
                },
                onNavigateToSettings: {
                    currentScreen = .settings
                }
            )
        }
    }

    /// Ends a recording's note session once its sermon is durably saved.
    /// Only a session whose recording has stopped is cleared; the service
    /// type is dropped only when the live session itself ended, so a stale
    /// completion can't hide the mini-player of a newer recording.
    private func finishRecordingSession(_ sessionId: String) {
        let outcome = noteSession.finish(sessionId, isRecordingLive: recordingService.isRecording)
        if outcome == .clearedAndRotated {
            currentRecordingServiceType = nil
        }
    }

    private func saveCompletedRecording(audioURL: URL, serviceType: String, sessionId: String? = nil) {
        let title = Sermon.fallbackTitle()
        let date = Date()
        let sessionId = sessionId ?? noteSession.sessionId
        let noteService = NoteService.shared(for: sessionId)
        noteService.flushPersistedNotes()
        let notes = noteService.currentNotes
        NotesLog.logger.notice("Stop from mini-player: session \(sessionId, privacy: .public) (view session \(noteSession.sessionId, privacy: .public)) saving \(notes.count) note(s)")

        processingCoordinator.handleCompletedRecording(
            audioURL: audioURL,
            title: title,
            date: date,
            serviceType: serviceType,
            notes: notes
        ) { result in
            switch result {
            case .success:
                pendingRecordingSave = nil
                finishRecordingSession(sessionId)
                sermonService.fetchSermons()
            case .failure(let error):
                print("[MainAppView] Failed to save recording from mini player: \(error)")
                pendingRecordingSave = PendingRecordingSave(audioURL: audioURL, serviceType: serviceType, sessionId: sessionId)
                recordingSaveErrorMessage = error.localizedDescription
            }
        }
    }
}

#Preview {
    let container = try! ModelContainer(for: Sermon.self, Note.self, Transcript.self, Summary.self, ProcessingJob.self, TranscriptSegment.self)
    let modelContext = ModelContext(container)
    MainAppView(
        modelContext: modelContext,
        sermonService: SermonService(modelContext: modelContext),
        syncService: SyncService(
            modelContext: modelContext,
            supabaseService: SupabaseService.shared,
            authService: AuthenticationManager.shared
        ),
        analyticsService: AnalyticsService(backend: NullAnalyticsBackend(), isEnabled: { false })
    )
} 
