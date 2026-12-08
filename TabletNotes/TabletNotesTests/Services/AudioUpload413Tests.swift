import Foundation
import SwiftData
import Testing
@testable import TabletNotes

@Suite("Audio upload 413 (TAB-147)")
struct AudioUpload413Tests {

    @Test func http413IsPayloadTooLarge() {
        #expect(AudioUploadFailure.isPayloadTooLarge(statusCode: 413))
        #expect(!AudioUploadFailure.isPayloadTooLarge(statusCode: 500))
        #expect(!AudioUploadFailure.isPayloadTooLarge(statusCode: 201))
        #expect(AudioUploadFailure.isPayloadTooLarge(AudioUploadFailure.payloadTooLarge(statusCode: 413)))
        #expect(AudioUploadFailure.isPayloadTooLarge(UploadManagerError.createFailed(status: 413)))
        #expect(AudioUploadFailure.isPayloadTooLarge(UploadManagerError.patchFailed(status: 413)))
        #expect(!AudioUploadFailure.isPayloadTooLarge(UploadManagerError.createFailed(status: 500)))
    }

    @Test func fourThirteenLogLineIncludesSizeAndLocalId() {
        let localId = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let line = AudioUploadFailure.logLine(
            statusCode: 413,
            fileSizeBytes: 52_428_801,
            sermonLocalId: localId,
            pathType: .resumable
        )
        #expect(line.contains("status=413"))
        #expect(line.contains("bytes=52428801"))
        #expect(line.contains("local_id=\(localId.uuidString)"))
        #expect(line.contains("path=resumable"))
        #expect(!line.contains("/"))
        #expect(!line.lowercased().contains("transcript"))
        #expect(!line.lowercased().contains("note"))
    }

    @Test func fourThirteenHandlerRecordsSizeAndLocalId() {
        let localId = UUID()
        var captured: [String] = []
        AudioUploadFailure.logSink = { captured.append($0) }
        defer { AudioUploadFailure.logSink = nil }

        AudioUploadFailure.logPayloadTooLarge(
            statusCode: 413,
            fileSizeBytes: 40_000_000,
            sermonLocalId: localId,
            pathType: .standard
        )

        #expect(captured.count == 1)
        #expect(captured[0].contains("bytes=40000000"))
        #expect(captured[0].contains("local_id=\(localId.uuidString)"))
        #expect(captured[0].contains("path=standard"))
        #expect(captured[0].contains("status=413"))
    }

    @Test func tooLargeBlockSkipsAutomaticUpload() {
        #expect(AudioUploadFailure.shouldSkipAutomaticUpload(block: AudioUploadFailure.tooLargeBlock))
        #expect(!AudioUploadFailure.shouldSkipAutomaticUpload(block: nil))
        #expect(!AudioUploadFailure.shouldSkipAutomaticUpload(block: "other"))
        #expect(AudioUploadFailure.shouldSkipAutomaticCreate(
            block: AudioUploadFailure.tooLargeBlock,
            remoteId: nil
        ))
        #expect(!AudioUploadFailure.shouldSkipAutomaticCreate(
            block: AudioUploadFailure.tooLargeBlock,
            remoteId: "remote-already-up"
        ))
        #expect(!AudioUploadFailure.shouldSkipAutomaticCreate(block: nil, remoteId: nil))
    }

    @Test func pendingDetailCopyIsWaitingToUploadWhenNotOnTheServer() {
        let state = sermonTranscriptPlaceholder(
            transcriptionStatus: "pending",
            hasUploaded: false
        )
        #expect(state?.title == "Waiting to upload")
        #expect(state?.showsRetry == true)
        #expect(state?.subtitle.contains("Transcrib") == false)
    }

    @Test func fourThirteenDetailCopyIsTooLargeToUpload() {
        let state = sermonTranscriptPlaceholder(
            transcriptionStatus: "pending",
            hasUploaded: false,
            uploadBlock: AudioUploadFailure.tooLargeBlock
        )
        #expect(state?.title == "Too large to upload")
        #expect(state?.showsRetry == true)
        #expect(state?.subtitle.contains("saved on this device") == true)
    }

    @Test func fourThirteenDetailCopyWithoutLocalFileDoesNotClaimSavedOnDevice() {
        let state = sermonTranscriptPlaceholder(
            transcriptionStatus: "pending",
            hasUploaded: false,
            uploadBlock: AudioUploadFailure.tooLargeBlock,
            hasLocalAudio: false
        )
        #expect(state?.title == "Too large to upload")
        #expect(state?.subtitle.contains("doesn't have the recording file") == true)
        #expect(state?.subtitle.contains("saved on this device") == false)
    }

    @Test func waitingToUploadWithoutLocalFileDoesNotClaimSavedOnDevice() {
        let state = sermonTranscriptPlaceholder(
            transcriptionStatus: "pending",
            hasUploaded: false,
            hasLocalAudio: false
        )
        #expect(state?.title == "Waiting to upload")
        #expect(state?.subtitle.contains("doesn't have the recording file") == true)
        #expect(state?.subtitle.contains("saved on this device") == false)
    }

    @Test func failedPermanentWithoutLocalFileSaysSo() {
        let state = sermonTranscriptPlaceholder(
            transcriptionStatus: SermonStageStatus.failedPermanent.rawValue,
            hasUploaded: true,
            hasLocalAudio: false
        )
        #expect(state?.title == "Couldn't Transcribe This Recording")
        #expect(state?.subtitle.contains("doesn't have the recording file") == true)
        #expect(state?.showsRetry == true)
    }
}

@Suite("413 blocked sermons are not retried on sync")
@MainActor
struct AudioUploadBlockSyncTests {
    private let isolated = IsolatedRecoveryStore()

    private func makeContext() throws -> ModelContext {
        isolated.defaults.removeObject(forKey: "SermonService.localDataOwnerUserId")
        let schema = Schema([
            Sermon.self, Note.self, Transcript.self, Summary.self,
            ProcessingJob.self, TranscriptSegment.self, ChatMessage.self,
            User.self, UserNotificationSettings.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    @Test func sermonsNeedingSyncSkipsATooLargeBlock() throws {
        let context = try makeContext()
        let blocked = Sermon(
            title: "Blocked",
            audioFileName: "blocked.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            needsSync: true,
            metadataNeedsSync: true
        )
        blocked.audioUploadBlock = AudioUploadFailure.tooLargeBlock
        context.insert(blocked)

        let open = Sermon(
            title: "Open",
            audioFileName: "open.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            needsSync: true,
            metadataNeedsSync: true
        )
        context.insert(open)
        try context.save()

        let repo = SermonSyncLocalRepository(modelContext: context)
        let needing = try repo.sermonsNeedingSync()
        #expect(needing.map(\.title) == ["Open"])
    }

    @Test func sermonsNeedingSyncIncludesBlockedSermonThatAlreadyHasARemoteId() throws {
        let context = try makeContext()
        let blockedUploaded = Sermon(
            title: "Blocked uploaded",
            audioFileName: "blocked-up.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            remoteId: "remote-blocked",
            needsSync: true,
            metadataNeedsSync: true,
            notesNeedSync: true,
            summaryNeedsSync: true
        )
        blockedUploaded.audioUploadBlock = AudioUploadFailure.tooLargeBlock
        context.insert(blockedUploaded)

        let blockedLocal = Sermon(
            title: "Blocked local",
            audioFileName: "blocked-local.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            needsSync: true,
            metadataNeedsSync: true
        )
        blockedLocal.audioUploadBlock = AudioUploadFailure.tooLargeBlock
        context.insert(blockedLocal)
        try context.save()

        let repo = SermonSyncLocalRepository(modelContext: context)
        let needing = try repo.sermonsNeedingSync()
        #expect(needing.map(\.title) == ["Blocked uploaded"])
    }

    @Test func syncEnginePushesMetadataForBlockedUploadedSermonWithoutAudioCreate() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Edited after 413",
            audioFileName: "edited.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            remoteId: "remote-edited",
            needsSync: true,
            metadataNeedsSync: true
        )
        sermon.audioUploadBlock = AudioUploadFailure.tooLargeBlock
        context.insert(sermon)
        try context.save()

        let recorder = SyncServiceMergeTests.CallRecorder()
        let gateway = SyncServiceMergeTests.SyncRemoteGatewaySpy(
            recorder: recorder,
            fetchedRemoteSermonPages: [[]]
        )
        let repo = SermonSyncLocalRepository(modelContext: context)
        let engine = SermonSyncEngine(localRepository: repo, remoteGateway: gateway)

        _ = try await engine.sync(userId: UUID())

        #expect(gateway.createCallCount == 0)
        #expect(recorder.events.contains("remote.update"))
        #expect(!recorder.events.contains("remote.create"))
        let after = try context.fetch(FetchDescriptor<Sermon>())
        #expect(after.first?.metadataNeedsSync == false)
        #expect(after.first?.audioUploadBlock == AudioUploadFailure.tooLargeBlock)
        #expect(after.first?.remoteId == "remote-edited")
    }

    /// Drives the real `SermonSyncEngine` catch: a 413 from the existing
    /// remote-gateway double must persist `audioUploadBlock`, and the next
    /// push must not retry that sermon.
    @Test func syncEnginePushSetsTooLargeBlockOn413AndSkipsTheNextPass() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Too big",
            audioFileName: "too-big.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            needsSync: true,
            metadataNeedsSync: true
        )
        context.insert(sermon)
        try context.save()

        let recorder = SyncServiceMergeTests.CallRecorder()
        let gateway = SyncServiceMergeTests.SyncRemoteGatewaySpy(
            recorder: recorder,
            createResult: .failure(AudioUploadFailure.payloadTooLarge(statusCode: 413)),
            fetchedRemoteSermonPages: [[], []]
        )
        let repo = SermonSyncLocalRepository(modelContext: context)
        let engine = SermonSyncEngine(localRepository: repo, remoteGateway: gateway)
        let userId = UUID()

        #expect(try repo.sermonsNeedingSync().map(\.id) == [sermon.id])

        _ = try await engine.sync(userId: userId)

        let afterFirst = try context.fetch(FetchDescriptor<Sermon>())
        #expect(afterFirst.count == 1)
        #expect(afterFirst.first?.id == sermon.id)
        #expect(afterFirst.first?.audioUploadBlock == AudioUploadFailure.tooLargeBlock)
        #expect(gateway.createCallCount == 1)
        #expect(try repo.sermonsNeedingSync().isEmpty)

        _ = try await engine.sync(userId: userId)

        #expect(gateway.createCallCount == 1)
        let afterSecond = try context.fetch(FetchDescriptor<Sermon>())
        #expect(afterSecond.first?.audioUploadBlock == AudioUploadFailure.tooLargeBlock)
    }
}

@Suite("Retry re-uploads local audio before dispatching")
@MainActor
struct FailedPermanentRetryReuploadTests {
    private let isolated = IsolatedRecoveryStore()

    final class SpyDispatcher: ProcessingJobDispatching {
        var dispatched: [(UUID, Bool, String?)] = []
        func dispatch(sermonLocalId: UUID, retry: Bool, filePath: String?) async -> Bool {
            dispatched.append((sermonLocalId, retry, filePath))
            return true
        }
    }

    final class SpyReuploader: SermonAudioReuploading {
        var uploaded: [UUID] = []
        var pathToReturn: String? = "user/retried.m4a"
        var errorToThrow: Error?
        func reuploadLocalAudio(for sermonId: UUID) async throws -> String? {
            uploaded.append(sermonId)
            if let errorToThrow { throw errorToThrow }
            return pathToReturn
        }
    }

    private func makeContext() throws -> ModelContext {
        isolated.defaults.removeObject(forKey: "SermonService.localDataOwnerUserId")
        let schema = Schema([
            Sermon.self, Note.self, Transcript.self, Summary.self,
            ProcessingJob.self, TranscriptSegment.self, ChatMessage.self,
            User.self, UserNotificationSettings.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    @Test func retryOnFailedPermanentReuploadsThenDispatchesWithPath() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Stopped",
            audioFileName: "stopped.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: SermonStageStatus.failedPermanent.rawValue,
            remoteId: "remote-stopped"
        )
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        let dispatcher = SpyDispatcher()
        let reuploader = SpyReuploader()
        coordinator.processingDispatcher = dispatcher
        coordinator.audioReuploader = reuploader
        coordinator.isDurableProcessingEnabled = { true }
        coordinator.syncRunner = {}
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let ok = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(ok)
        #expect(reuploader.uploaded == [sermon.id])
        #expect(dispatcher.dispatched.map(\.1) == [true])
        #expect(dispatcher.dispatched.map(\.2) == ["user/retried.m4a"])
    }

    @Test func retryWithoutLocalFileDispatchesWithoutReuploadPath() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Cloud only",
            audioFileName: "missing.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: SermonStageStatus.failedPermanent.rawValue,
            remoteId: "remote-cloud"
        )
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        let dispatcher = SpyDispatcher()
        let reuploader = SpyReuploader()
        reuploader.pathToReturn = nil
        coordinator.processingDispatcher = dispatcher
        coordinator.audioReuploader = reuploader
        coordinator.isDurableProcessingEnabled = { true }
        coordinator.syncRunner = {}
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let ok = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(ok)
        #expect(reuploader.uploaded == [sermon.id])
        #expect(dispatcher.dispatched.map(\.1) == [true])
        #expect(dispatcher.dispatched.map(\.2) == [nil])
    }

    @Test func retryOnPendingUploadedSermonDoesNotReupload() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Already up",
            audioFileName: "already.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            remoteId: "remote-pending"
        )
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        let dispatcher = SpyDispatcher()
        let reuploader = SpyReuploader()
        coordinator.processingDispatcher = dispatcher
        coordinator.audioReuploader = reuploader
        coordinator.isDurableProcessingEnabled = { true }
        coordinator.syncRunner = {}
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let ok = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(ok)
        #expect(reuploader.uploaded.isEmpty)
        #expect(dispatcher.dispatched.map(\.1) == [true])
        #expect(dispatcher.dispatched.map(\.2) == [nil])
    }

    @Test func retryWithoutRemoteIdSkipsReuploadAndDispatchesNewJob() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Local only",
            audioFileName: "local-only.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending"
        )
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        let dispatcher = SpyDispatcher()
        let reuploader = SpyReuploader()
        coordinator.processingDispatcher = dispatcher
        coordinator.audioReuploader = reuploader
        coordinator.isDurableProcessingEnabled = { true }
        // Retry with no remote row must sync first; the !hasRemote branch
        // then dispatches retry:false (there is no dead job to revive).
        coordinator.syncRunner = {
            if (sermon.remoteId ?? "").isEmpty {
                sermon.remoteId = "remote-after-sync"
                try? context.save()
            }
        }
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let ok = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(ok)
        #expect(reuploader.uploaded.isEmpty)
        #expect(dispatcher.dispatched.map(\.1) == [false])
        #expect(dispatcher.dispatched.map(\.2) == [nil])
        #expect(sermon.transcriptionStatus == "processing")
    }

    @Test func retryReupload413SetsTooLargeBlockAndDoesNotDispatch() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Still too big",
            audioFileName: "still-too-big.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: SermonStageStatus.failedPermanent.rawValue,
            remoteId: "remote-too-big"
        )
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        let dispatcher = SpyDispatcher()
        let reuploader = SpyReuploader()
        reuploader.errorToThrow = AudioUploadFailure.payloadTooLarge(statusCode: 413)
        coordinator.processingDispatcher = dispatcher
        coordinator.audioReuploader = reuploader
        coordinator.isDurableProcessingEnabled = { true }
        coordinator.syncRunner = {}
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let ok = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(!ok)
        #expect(reuploader.uploaded == [sermon.id])
        #expect(dispatcher.dispatched.isEmpty)
        #expect(sermon.audioUploadBlock == AudioUploadFailure.tooLargeBlock)
    }

    @Test func retryReuploadNon413ErrorPreservesFailedPermanentAndRetriesReupload() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Network blip",
            audioFileName: "network-blip.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: SermonStageStatus.failedPermanent.rawValue,
            remoteId: "remote-blip"
        )
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        struct TransientUploadError: Error {}
        let dispatcher = SpyDispatcher()
        let reuploader = SpyReuploader()
        reuploader.errorToThrow = TransientUploadError()
        coordinator.processingDispatcher = dispatcher
        coordinator.audioReuploader = reuploader
        coordinator.isDurableProcessingEnabled = { true }
        coordinator.syncRunner = {}
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let first = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(!first)
        #expect(reuploader.uploaded == [sermon.id])
        #expect(dispatcher.dispatched.isEmpty)
        #expect(sermon.transcriptionStatus == SermonStageStatus.failedPermanent.rawValue)
        let (label, _) = sermonStatusText(
            transcriptionStatus: sermon.transcriptionStatus,
            summaryStatus: sermon.summaryStatus,
            hasUploaded: true
        )
        #expect(label == "Couldn't process")
        #expect(label != "Transcribing...")

        reuploader.errorToThrow = nil
        let second = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(second)
        #expect(reuploader.uploaded == [sermon.id, sermon.id])
        #expect(dispatcher.dispatched.map(\.1) == [true])
        #expect(dispatcher.dispatched.map(\.2) == ["user/retried.m4a"])
        #expect(sermon.transcriptionStatus == "processing")
    }

    @Test func retryOnBlockedLocalSermonReattemptsCreateAndReblocksOn413() async throws {
        let context = try makeContext()
        let sermon = Sermon(
            title: "Still blocked",
            audioFileName: "still-blocked.m4a",
            date: Date(),
            serviceType: "Sunday",
            transcriptionStatus: "pending",
            summaryStatus: "pending",
            needsSync: true,
            metadataNeedsSync: true
        )
        sermon.audioUploadBlock = AudioUploadFailure.tooLargeBlock
        context.insert(sermon)
        try context.save()

        let coordinator = SermonProcessingCoordinator.shared
        coordinator.resetForTesting()
        defer { coordinator.resetForTesting() }

        let dispatcher = SpyDispatcher()
        let recorder = SyncServiceMergeTests.CallRecorder()
        let gateway = SyncServiceMergeTests.SyncRemoteGatewaySpy(
            recorder: recorder,
            createResult: .failure(AudioUploadFailure.payloadTooLarge(statusCode: 413)),
            fetchedRemoteSermonPages: [[], []]
        )
        let repo = SermonSyncLocalRepository(modelContext: context)
        let engine = SermonSyncEngine(localRepository: repo, remoteGateway: gateway)
        let userId = UUID()
        coordinator.processingDispatcher = dispatcher
        coordinator.isDurableProcessingEnabled = { true }
        coordinator.syncRunner = {
            _ = try? await engine.sync(userId: userId)
        }
        let sermonService = SermonService(
            modelContext: context,
            recoveryStore: isolated.store,
            userDefaults: isolated.defaults
        )
        coordinator.configure(modelContext: context, sermonService: sermonService)

        let first = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(!first)
        #expect(dispatcher.dispatched.isEmpty)
        #expect(sermon.audioUploadBlock == AudioUploadFailure.tooLargeBlock)
        #expect(sermon.remoteId == nil)
        #expect(sermon.metadataNeedsSync)
        #expect(sermon.hasPendingSyncWork)
        #expect(gateway.createCallCount == 1)

        gateway.createResult = .success("remote-after-limit")
        let second = await coordinator.retryTranscriptionAwaitingServer(for: sermon.id)

        #expect(second)
        #expect(gateway.createCallCount == 2)
        #expect(dispatcher.dispatched.map(\.1) == [false])
        #expect(dispatcher.dispatched.map(\.2) == [nil])
        #expect(sermon.remoteId == "remote-after-limit")
        #expect(sermon.audioUploadBlock == nil)
        #expect(sermon.transcriptionStatus == "processing")
    }
}
