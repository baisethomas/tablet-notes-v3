import Foundation
import SwiftData

@MainActor
protocol SermonSyncLocalRepositoryProtocol: AnyObject {
    func sermonsNeedingSync() throws -> [Sermon]
    func syncData(for sermon: Sermon) -> SermonSyncData
    func markSermonSynced(_ sermon: Sermon, remoteId: String?, syncedAt: Date, scopes: SermonSyncScopes, snapshotEpochs: SermonScopeEpochs?) throws
    func findSermon(remoteId: String) throws -> Sermon?
    func refreshSermon(id: UUID) throws -> Sermon?
    func markAudioDownloaded(fileName: String, for sermonId: UUID) throws
    func updateLocalSermon(_ sermon: Sermon, with remoteData: RemoteSermonData)
    func createLocalSermon(from remoteData: RemoteSermonData, audioFileURL: URL) throws
    func resetCloudSyncState() throws
    func save() throws
}

@MainActor
final class SermonSyncLocalRepository: SermonSyncLocalRepositoryProtocol {
    private let modelContext: ModelContext

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func sermonsNeedingSync() throws -> [Sermon] {
        try modelContext.fetch(FetchDescriptor<Sermon>())
            .filter {
                !AudioUploadFailure.shouldSkipAutomaticCreate(
                    block: $0.audioUploadBlock,
                    remoteId: $0.remoteId
                )
            }
            .filter(\.hasPendingSyncWork)
    }

    func syncData(for sermon: Sermon) -> SermonSyncData {
        let isCreate = sermon.remoteId?.isEmpty != false
        let legacyPendingMarker = sermon.needsSync &&
            !sermon.metadataNeedsSync &&
            !sermon.notesNeedSync &&
            !sermon.transcriptNeedsSync &&
            !sermon.summaryNeedsSync

        let notesRequested = isCreate || sermon.notesNeedSync || legacyPendingMarker
        let transcriptRequested = isCreate || sermon.transcriptNeedsSync || legacyPendingMarker
        let summaryRequested = isCreate || sermon.summaryNeedsSync || legacyPendingMarker

        let notesSnapshot = notesRequested ? sermon.notes.map { note in
            NoteSyncPayload(id: note.id, text: note.text, timestamp: note.timestamp)
        } : nil
        let transcriptSnapshot = transcriptRequested ? transcriptSyncPayload(for: sermon) : nil
        let summarySnapshot = summaryRequested ? sermon.summary.map { summary in
            SummarySyncPayload(
                id: summary.id,
                title: summary.title,
                text: summary.text,
                type: summary.type,
                status: summary.status
            )
        } : nil
        let scopes = SermonSyncScopes(
            metadata: isCreate || sermon.metadataNeedsSync || legacyPendingMarker,
            notes: notesSnapshot != nil,
            transcript: transcriptSnapshot != nil,
            summary: summarySnapshot != nil
        )

        return SermonSyncData(
            id: sermon.id,
            title: sermon.title,
            audioFileURL: sermon.audioFileURL,
            date: sermon.date,
            serviceType: sermon.serviceType,
            speaker: sermon.speaker,
            transcriptionStatus: sermon.transcriptionStatus,
            summaryStatus: sermon.summaryStatus,
            isArchived: sermon.isArchived,
            userId: sermon.userId,
            updatedAt: sermon.updatedAt ?? Date(),
            notes: scopes.notes ? notesSnapshot : nil,
            transcript: scopes.transcript ? transcriptSnapshot : nil,
            summary: scopes.summary ? summarySnapshot : nil,
            scopes: scopes,
            epochs: SermonScopeEpochs(of: sermon)
        )
    }

    func markSermonSynced(
        _ sermon: Sermon,
        remoteId: String? = nil,
        syncedAt: Date = Date(),
        scopes: SermonSyncScopes,
        snapshotEpochs: SermonScopeEpochs? = nil
    ) throws {
        guard !sermon.isDeleted else {
            print("[SyncService] ⚠️ Skipping markSermonSynced for deleted sermon \(sermon.id)")
            return
        }

        if let remoteId, !remoteId.isEmpty {
            sermon.remoteId = remoteId
        }

        // A scope is acked only if nothing wrote to it after the pushed
        // snapshot was taken (TAB-98). The epoch, not updatedAt, is the
        // write signal: updatedAt is re-stamped by every scope write and
        // overwritten with remote values by the pull, so overlapping sync
        // cycles can walk it backward past any timestamp anchor — which is
        // how the TAB-97 repair's complete/complete was acked away without
        // ever reaching the server. A nil snapshot (bookkeeping-only calls)
        // keeps today's unconditional behavior.
        let clearable = SermonSyncScopes(
            metadata: scopes.metadata && (snapshotEpochs.map { sermon.metadataSyncEpoch == $0.metadata } ?? true),
            notes: scopes.notes && (snapshotEpochs.map { sermon.notesSyncEpoch == $0.notes } ?? true),
            transcript: scopes.transcript && (snapshotEpochs.map { sermon.transcriptSyncEpoch == $0.transcript } ?? true),
            summary: scopes.summary && (snapshotEpochs.map { sermon.summarySyncEpoch == $0.summary } ?? true)
        )
        if clearable != scopes {
            print("[SyncService] ⚠️ Sermon \(sermon.id) changed during push; keeping raced scope(s) dirty for the next sync")
        }

        sermon.lastSyncedAt = syncedAt
        sermon.clearPendingSync(
            metadata: clearable.metadata,
            notes: clearable.notes,
            transcript: clearable.transcript,
            summary: clearable.summary
        )
        markChildEntitiesSynced(for: sermon, syncedAt: syncedAt, scopes: clearable)
        sermon.refreshPendingSyncState()
        // Honest status: a sermon with a raced scope still has work pending.
        sermon.syncStatus = sermon.needsSync ? "pending" : "synced"
        try modelContext.save()
    }

    func findSermon(remoteId: String) throws -> Sermon? {
        let descriptor = FetchDescriptor<Sermon>(
            predicate: #Predicate<Sermon> { sermon in
                sermon.remoteId == remoteId
            }
        )
        return try modelContext.fetch(descriptor).first
    }

    func refreshSermon(id: UUID) throws -> Sermon? {
        let descriptor = FetchDescriptor<Sermon>(
            predicate: #Predicate<Sermon> { sermon in
                sermon.id == id
            }
        )
        return try modelContext.fetch(descriptor).first
    }

    func markAudioDownloaded(fileName: String, for sermonId: UUID) throws {
        guard let sermon = try refreshSermon(id: sermonId) else { return }
        sermon.audioFileName = fileName
        try modelContext.save()
    }

    func updateLocalSermon(_ sermon: Sermon, with remoteData: RemoteSermonData) {
        print("[SyncService] 🔄 Updating local sermon: \(remoteData.title)")

        if sermon.metadataNeedsSync {
            print("[SyncService] ⚠️ Preserving dirty local sermon metadata")
        } else {
            sermon.title = remoteData.title
            sermon.serviceType = remoteData.serviceType
            sermon.speaker = remoteData.speaker
            sermon.isArchived = remoteData.isArchived
            sermon.transcriptionStatus = resolvedStageStatus(
                local: sermon.transcriptionStatus,
                remote: remoteData.transcriptionStatus
            )
            sermon.summaryStatus = resolvedStageStatus(
                local: sermon.summaryStatus,
                remote: remoteData.summaryStatus
            )
        }
        sermon.updatedAt = remoteData.updatedAt
        sermon.lastSyncedAt = Date()
        sermon.syncStatus = "synced"

        mergeRemoteNotes(remoteData.notes, into: sermon, remoteUpdatedAt: remoteData.updatedAt)
        mergeRemoteTranscript(remoteData.transcript, into: sermon, remoteUpdatedAt: remoteData.updatedAt)
        mergeRemoteSummary(remoteData.summary, into: sermon, remoteUpdatedAt: remoteData.updatedAt)
    }

    func createLocalSermon(from remoteData: RemoteSermonData, audioFileURL: URL) throws {
        print("[SyncService] 📥 Creating local sermon from remote data: \(remoteData.title)")

        let sermon = Sermon(
            id: remoteData.localId,
            title: remoteData.title,
            audioFileURL: audioFileURL,
            date: remoteData.date,
            serviceType: remoteData.serviceType,
            speaker: remoteData.speaker,
            syncStatus: "synced",
            transcriptionStatus: remoteData.transcriptionStatus,
            summaryStatus: remoteData.summaryStatus,
            isArchived: remoteData.isArchived,
            userId: remoteData.userId,
            lastSyncedAt: Date(),
            remoteId: remoteData.id,
            updatedAt: remoteData.updatedAt
        )

        modelContext.insert(sermon)

        if let remoteNotes = remoteData.notes {
            print("[SyncService] Creating \(remoteNotes.count) notes")
            for noteData in remoteNotes {
                let note = Note(
                    id: noteData.localId,
                    text: noteData.text,
                    timestamp: noteData.timestamp,
                    remoteId: noteData.id
                )
                note.sermon = sermon
                modelContext.insert(note)
                sermon.notes.append(note)
            }
        }

        if let transcriptData = remoteData.transcript {
            applyTranscriptSnapshot(
                transcriptSnapshot(from: transcriptData, sermonUpdatedAt: remoteData.updatedAt),
                to: sermon
            )
        }

        if let summaryData = remoteData.summary {
            applySummarySnapshot(
                summarySnapshot(from: summaryData, sermonUpdatedAt: remoteData.updatedAt),
                to: sermon
            )

            if !summaryData.title.isEmpty {
                sermon.title = summaryData.title
            }
        }

        try modelContext.save()
        print("[SyncService] ✅ Local sermon created and saved: \(sermon.title)")
    }

    func resetCloudSyncState() throws {
        let sermons = try modelContext.fetch(FetchDescriptor<Sermon>())
        for sermon in sermons {
            sermon.remoteId = nil
            sermon.lastSyncedAt = nil
            sermon.syncStatus = "localOnly"
            sermon.needsSync = false
            sermon.metadataNeedsSync = false
            sermon.notesNeedSync = false
            sermon.transcriptNeedsSync = false
            sermon.summaryNeedsSync = false
        }
        try modelContext.save()
    }

    func save() throws {
        try modelContext.save()
    }

    private struct TranscriptSegmentSnapshot {
        let id: UUID
        let text: String
        let startTime: TimeInterval
        let endTime: TimeInterval
    }

    private struct TranscriptSnapshot {
        let id: UUID
        let text: String
        let segments: [TranscriptSegmentSnapshot]
        let remoteId: String?
        let updatedAt: Date?
    }

    private struct SummarySnapshot {
        let id: UUID
        let title: String
        let text: String
        let type: String
        let status: String
        let remoteId: String?
        let updatedAt: Date?
    }

    private func applyTranscriptSnapshot(_ snapshot: TranscriptSnapshot?, to sermon: Sermon) {
        guard let snapshot else {
            if let existingTranscript = sermon.transcript {
                sermon.transcript = nil
                modelContext.delete(existingTranscript)
            }
            TranscriptSnapshotStore.remove(for: sermon.id)
            return
        }

        if let existingTranscript = sermon.transcript {
            // Update in-place to preserve in-memory references — prevents invalidation crashes
            // when other services hold a reference to the same Transcript object.
            // Replace segments too (TAB-40): a restore onto an already-imported
            // text-only transcript must pick up timings for tap-to-seek.
            // Delete first: TranscriptSegment.id is unique, and a client-format
            // pull reuses those ids.
            // Keep local timings when the remote row has none (1.0.1 uploads
            // stored NSNull). Wiping would destroy the only copy; mark dirty
            // so the next push heals the cloud.
            let incomingHasTimings = !snapshot.segments.isEmpty
            let localHasTimings = !existingTranscript.segments.isEmpty
            if incomingHasTimings || !localHasTimings {
                let oldSegments = Array(existingTranscript.segments)
                existingTranscript.segments.removeAll()
                for segment in oldSegments {
                    modelContext.delete(segment)
                }
                existingTranscript.segments = makeTranscriptSegments(from: snapshot.segments)
                existingTranscript.needsSync = false
            } else {
                print("[SyncService] ⚠️ Preserving \(existingTranscript.segments.count) local transcript timings; remote supplied none")
                existingTranscript.needsSync = true
                sermon.markPendingSync(transcript: true)
            }

            existingTranscript.text = snapshot.text
            existingTranscript.remoteId = snapshot.remoteId ?? existingTranscript.remoteId
            existingTranscript.updatedAt = snapshot.updatedAt
            TranscriptSnapshotStore.save(
                transcriptId: existingTranscript.id,
                text: snapshot.text,
                for: sermon.id
            )
            return
        }

        let newSegments = makeTranscriptSegments(from: snapshot.segments)

        let transcript = Transcript(
            id: snapshot.id,
            text: snapshot.text,
            segments: newSegments,
            remoteId: snapshot.remoteId,
            updatedAt: snapshot.updatedAt,
            needsSync: false
        )
        modelContext.insert(transcript)
        sermon.transcript = transcript
        TranscriptSnapshotStore.save(
            transcriptId: transcript.id,
            text: snapshot.text,
            for: sermon.id
        )
    }

    private func applySummarySnapshot(_ snapshot: SummarySnapshot?, to sermon: Sermon) {
        guard let snapshot else {
            if let existingSummary = sermon.summary {
                sermon.summary = nil
                modelContext.delete(existingSummary)
            }
            sermon.summaryPreviewText = nil
            return
        }

        if let existingSummary = sermon.summary {
            // Update in-place to preserve in-memory references — prevents invalidation crashes
            // when other services hold a reference to the same Summary object
            existingSummary.title = snapshot.title
            existingSummary.text = snapshot.text
            existingSummary.type = snapshot.type
            existingSummary.status = snapshot.status
            existingSummary.remoteId = snapshot.remoteId ?? existingSummary.remoteId
            existingSummary.updatedAt = snapshot.updatedAt
            existingSummary.needsSync = false
            sermon.summaryPreviewText = Sermon.makeSummaryPreview(from: snapshot.text)
            return
        }

        let summary = Summary(
            id: snapshot.id,
            title: snapshot.title,
            text: snapshot.text,
            type: snapshot.type,
            status: snapshot.status,
            remoteId: snapshot.remoteId,
            updatedAt: snapshot.updatedAt,
            needsSync: false
        )
        modelContext.insert(summary)
        sermon.summary = summary
        sermon.summaryPreviewText = Sermon.makeSummaryPreview(from: snapshot.text)
    }

    private func makeTranscriptSegments(from snapshots: [TranscriptSegmentSnapshot]) -> [TranscriptSegment] {
        snapshots.map { segment in
            TranscriptSegment(
                id: segment.id,
                text: segment.text,
                startTime: segment.startTime,
                endTime: segment.endTime
            )
        }
    }

    private func transcriptSnapshot(from remoteData: RemoteTranscriptData, sermonUpdatedAt: Date) -> TranscriptSnapshot {
        TranscriptSnapshot(
            id: remoteData.localId,
            text: remoteData.text,
            segments: remoteData.timedSegments.map { segment in
                TranscriptSegmentSnapshot(
                    id: segment.id,
                    text: segment.text,
                    startTime: segment.startTime,
                    endTime: segment.endTime
                )
            },
            remoteId: remoteData.id,
            updatedAt: sermonUpdatedAt
        )
    }

    private func summarySnapshot(from remoteData: RemoteSummaryData, sermonUpdatedAt: Date) -> SummarySnapshot {
        SummarySnapshot(
            id: remoteData.localId,
            title: remoteData.title,
            text: remoteData.text,
            type: remoteData.type,
            status: remoteData.status,
            remoteId: remoteData.id,
            updatedAt: sermonUpdatedAt
        )
    }

    /// Client-side mirror of the server's TAB-90 rule (TAB-95): `complete`,
    /// `no_speech` and `too_short` never legitimately walk backwards on the
    /// server — only `failed_permanent` clears, via a deliberate retry
    /// (TAB-91), which is why it is NOT protected here. A remote non-terminal
    /// value over a local terminal one is therefore a stale row (its statuses
    /// frozen before the completion push landed), not a correction.
    private func resolvedStageStatus(local: String, remote: String) -> String {
        let protectedTerminals = ["complete", "no_speech", "too_short"]
        let nonTerminals = ["pending", "processing", "failed"]
        if protectedTerminals.contains(local), nonTerminals.contains(remote) {
            print("[SyncService] ⚠️ Keeping local terminal stage status \(local) over stale remote \(remote)")
            return local
        }
        return remote
    }

    private func shouldPreserveLocalChildData(for sermon: Sermon, childNeedsSync: Bool) -> Bool {
        sermon.hasPendingSyncWork && childNeedsSync
    }

    private func shouldPreserveMissingLocalNote(_ note: Note, on sermon: Sermon) -> Bool {
        note.remoteId == nil || shouldPreserveLocalChildData(for: sermon, childNeedsSync: note.needsSync)
    }

    private func transcriptSyncPayload(for sermon: Sermon) -> TranscriptSyncPayload? {
        let snapshot = TranscriptSnapshotStore.snapshot(for: sermon.id)
        let local = sermon.transcript
        guard snapshot != nil || local != nil else {
            print("[SyncService] ⚠️ Skipping transcript sync for sermon \(sermon.id); transcript snapshot unavailable")
            return nil
        }

        let text = snapshot?.text ?? local?.text ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let id = snapshot?.transcriptId ?? local?.id ?? UUID()
        let segments = (local?.segments ?? []).map { segment in
            TranscriptSegmentSyncPayload(
                id: segment.id,
                text: segment.text,
                startTime: segment.startTime,
                endTime: segment.endTime
            )
        }
        return TranscriptSyncPayload(id: id, text: text, segments: segments)
    }

    private func mergeRemoteNotes(_ remoteNotes: [RemoteNoteData]?, into sermon: Sermon, remoteUpdatedAt: Date) {
        guard let remoteNotes else {
            if !sermon.notes.isEmpty {
                print("[SyncService] ⚠️ Preserving \(sermon.notes.count) local notes (remote returned no notes)")
            }
            return
        }

        if remoteNotes.isEmpty {
            if sermon.notes.isEmpty {
                print("[SyncService] ℹ️ Both local and remote notes are empty")
            } else {
                print("[SyncService] Remote note list is empty; reconciling local note removals")
            }
        }

        print("[SyncService] Merging \(remoteNotes.count) remote notes")

        let existingNotesByID = Dictionary(uniqueKeysWithValues: sermon.notes.map { ($0.id, $0) })
        let existingNotesByRemoteID = Dictionary(
            uniqueKeysWithValues: sermon.notes.compactMap { note in
                note.remoteId.map { ($0, note) }
            }
        )
        var matchedLocalNoteIDs = Set<UUID>()

        for remoteNote in remoteNotes {
            if let localNote = existingNotesByID[remoteNote.localId] ?? existingNotesByRemoteID[remoteNote.id] {
                matchedLocalNoteIDs.insert(localNote.id)

                if shouldPreserveLocalChildData(for: sermon, childNeedsSync: localNote.needsSync) {
                    if localNote.remoteId == nil {
                        localNote.remoteId = remoteNote.id
                    }
                    print("[SyncService] ⚠️ Preserving dirty local note \(localNote.id)")
                    continue
                }

                localNote.text = remoteNote.text
                localNote.timestamp = remoteNote.timestamp
                localNote.remoteId = remoteNote.id
                localNote.updatedAt = remoteUpdatedAt
                localNote.needsSync = false
            } else {
                let note = Note(
                    id: remoteNote.localId,
                    text: remoteNote.text,
                    timestamp: remoteNote.timestamp,
                    remoteId: remoteNote.id,
                    updatedAt: remoteUpdatedAt,
                    needsSync: false
                )
                note.sermon = sermon
                modelContext.insert(note)
                sermon.notes.append(note)
                matchedLocalNoteIDs.insert(note.id)
            }
        }

        let missingLocalNotes = sermon.notes.filter { !matchedLocalNoteIDs.contains($0.id) }
        for note in missingLocalNotes {
            if shouldPreserveMissingLocalNote(note, on: sermon) {
                if sermon.remoteId != nil && !note.needsSync {
                    note.needsSync = true
                    note.updatedAt = max(note.updatedAt ?? .distantPast, remoteUpdatedAt)
                    sermon.markPendingSync(notes: true)
                }
                print("[SyncService] ⚠️ Preserving local note missing from remote snapshot \(note.id)")
                continue
            }

            sermon.notes.removeAll { $0.id == note.id }
            modelContext.delete(note)
            print("[SyncService] 🗑️ Removed local note missing from remote snapshot \(note.id)")
        }

        print("[SyncService] ✅ Note merge completed. Local sermon now has \(sermon.notes.count) notes")
    }

    private func mergeRemoteTranscript(_ remoteTranscript: RemoteTranscriptData?, into sermon: Sermon, remoteUpdatedAt: Date) {
        guard let remoteTranscript else {
            if sermon.transcript != nil {
                print("[SyncService] ⚠️ Preserving local transcript - remote returned no transcript")
            } else {
                print("[SyncService] ℹ️ No transcript on local or remote")
            }
            return
        }

        if let localTranscript = sermon.transcript,
           shouldPreserveLocalChildData(for: sermon, childNeedsSync: localTranscript.needsSync) {
            if localTranscript.remoteId == nil {
                localTranscript.remoteId = remoteTranscript.id
            }
            print("[SyncService] ⚠️ Preserving dirty local transcript")
            return
        }

        print("[SyncService] Updating transcript from remote (length: \(remoteTranscript.text.count) chars)")
        applyTranscriptSnapshot(
            transcriptSnapshot(from: remoteTranscript, sermonUpdatedAt: remoteUpdatedAt),
            to: sermon
        )
        print("[SyncService] ✅ Transcript upserted from remote")
    }

    private func mergeRemoteSummary(_ remoteSummary: RemoteSummaryData?, into sermon: Sermon, remoteUpdatedAt: Date) {
        guard let remoteSummary else {
            if sermon.summary != nil {
                print("[SyncService] ⚠️ Preserving local summary - remote returned no summary")
            } else {
                print("[SyncService] ℹ️ No summary on local or remote")
            }
            return
        }

        if let localSummary = sermon.summary,
           shouldPreserveLocalChildData(for: sermon, childNeedsSync: localSummary.needsSync) {
            if localSummary.remoteId == nil {
                localSummary.remoteId = remoteSummary.id
            }
            print("[SyncService] ⚠️ Preserving dirty local summary")
            return
        }

        print("[SyncService] Updating summary from remote (length: \(remoteSummary.text.count) chars)")
        applySummarySnapshot(
            summarySnapshot(from: remoteSummary, sermonUpdatedAt: remoteUpdatedAt),
            to: sermon
        )

        if !remoteSummary.title.isEmpty {
            print("[SyncService] 📝 Updating sermon title from '\(sermon.title)' to '\(remoteSummary.title)'")
            sermon.title = remoteSummary.title
        }

        print("[SyncService] ✅ Summary upserted from remote")
    }

    private func markChildEntitiesSynced(for sermon: Sermon, syncedAt: Date, scopes: SermonSyncScopes) {
        // Guard every child with isDeleted: writing to a model whose backing data
        // was invalidated (e.g. transcript replaced mid-sync) trips a SwiftData
        // assertion and crashes the app (TAB-21).
        if scopes.notes {
            for note in sermon.notes where !note.isDeleted {
                note.needsSync = false
                note.updatedAt = syncedAt
            }
        }

        if scopes.transcript, let transcript = sermon.transcript, !transcript.isDeleted {
            transcript.needsSync = false
            transcript.updatedAt = syncedAt
        }

        if scopes.summary, let summary = sermon.summary, !summary.isDeleted {
            summary.needsSync = false
            summary.updatedAt = syncedAt
        }
    }
}
