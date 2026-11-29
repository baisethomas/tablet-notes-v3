import Foundation
import Combine
import SwiftData
import SwiftUI

@MainActor
class NoteService: NoteServiceProtocol, ObservableObject {
    @Published private var notes: [Note] = []
    var notesPublisher: AnyPublisher<[Note], Never> { $notes.eraseToAnyPublisher() }
    var currentNotes: [Note] { notes }
    let sessionId: String
    
    private let userDefaults = UserDefaults.standard
    private let notesKey = "recordingSessionNotes"
    /// One serial queue for ALL instances (TAB-96 round 4): teardown drains
    /// every pending note write in the process, not just this instance's, so
    /// the FIFO ordering guarantee holds even when tests or previews hold
    /// sibling instances of one session.
    private static let persistenceQueue = DispatchQueue(label: "com.tabletnotes.notes.persistence", qos: .utility)
    private var persistenceQueue: DispatchQueue { Self.persistenceQueue }
    /// True once this instance has performed any real mutation. Gates the
    /// empty-array persistence write (TAB-96): only an instance that
    /// deliberately emptied its notes may overwrite a non-empty store.
    private var hasMutatedNotes = false
    /// Sessions ended by `clearSession()`. Retirement is a property of the
    /// SESSION, not the instance (TAB-96 round 6): any holder of any
    /// instance for a cleared session — the recording view, a delayed save
    /// task, or a sibling constructed directly in tests/previews — accepts
    /// no mutations and writes nothing, so a cleared session can never be
    /// repopulated. A cleared id is never reused in production (a new UUID
    /// is minted per recording), so the tombstone is permanent; growth is
    /// bounded by recording sessions per process launch.
    private static var retiredSessionIds: Set<String> = []

    /// Answers "which session belongs to the recording in progress right now?"
    /// — `nil` when nothing is recording (TAB-113). MainAppView wires this to
    /// the recording service's recovery-manifest session id. `clearSession()`
    /// refuses to retire that session no matter who asks: a retired live
    /// session drops every keystroke silently while the editor keeps showing
    /// the note, and the stop then saves nothing (9/6, 9/13).
    static var liveRecordingSessionProvider: () -> String? = { nil }

    /// Injected by the app root (TAB-133). Shared default for `shared(for:)` instances.
    static var analytics: (any AnalyticsServiceProtocol)?
    /// Per-instance override so tests do not contend on the static.
    var analytics: (any AnalyticsServiceProtocol)?
    /// First persist of this session's primary note (TAB-133). Staging on
    /// keystroke creates the in-memory note before `upsertPrimaryNote` /
    /// `flushPersistedNotes`, so "is the array empty?" is the wrong signal.
    private var hasLoggedPrimaryNotePersist = false

    private var isLiveRecordingSession: Bool {
        Self.liveRecordingSessionProvider() == sessionId
    }

    private var isRetired: Bool {
        Self.retiredSessionIds.contains(sessionId)
    }

    private struct PersistedNote: Codable, Sendable {
        let id: UUID
        let text: String
        let timestamp: TimeInterval
        let remoteId: String?
        let updatedAt: Date?
        let needsSync: Bool

        enum CodingKeys: String, CodingKey {
            case id, text, timestamp, remoteId, updatedAt, needsSync
        }

        init(note: Note) {
            id = note.id
            text = note.text
            timestamp = note.timestamp
            remoteId = note.remoteId
            updatedAt = note.updatedAt
            needsSync = note.needsSync
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            text = try container.decode(String.self, forKey: .text)
            timestamp = try container.decode(TimeInterval.self, forKey: .timestamp)
            remoteId = try container.decodeIfPresent(String.self, forKey: .remoteId)
            updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
            needsSync = try container.decodeIfPresent(Bool.self, forKey: .needsSync) ?? false
        }

        func makeNote() -> Note {
            Note(
                id: id,
                text: text,
                timestamp: timestamp,
                remoteId: remoteId,
                updatedAt: updatedAt,
                needsSync: needsSync
            )
        }
    }
    
    /// Production code must obtain instances via `NoteService.shared(for:)` —
    /// two live instances on one session id race over the same UserDefaults
    /// key, which is the defect TAB-96 fixed. The initializer stays callable
    /// for tests (which construct competing instances deliberately to prove
    /// the guards) and previews.
    init(sessionId: String = UUID().uuidString) {
        self.sessionId = sessionId
        loadNotesFromPersistence()
    }

    // MARK: - One instance per session (TAB-96)

    /// Every call site used to allocate `NoteService(sessionId:)` inline —
    /// MainAppView did it on every render — so a fleet of instances shared
    /// one UserDefaults key and raced each other (a stale empty one could
    /// clobber the persisted note, and the view then created a duplicate).
    /// The registry hands back the same instance for a session; a session
    /// ends via `clearSession()`, which evicts it. MainActor-isolated with
    /// the class, so no lock is needed and a service can never be created
    /// off the main actor. Growth is bounded by recording sessions per
    /// process launch (one live at a time; an abandoned session holds one
    /// small note array until its id is cleared or the process ends).
    private static var sharedInstances: [String: NoteService] = [:]

    static func shared(for sessionId: String) -> NoteService {
        if let existing = sharedInstances[sessionId] {
            return existing
        }
        let service = NoteService(sessionId: sessionId)
        sharedInstances[sessionId] = service
        NotesLog.logger.notice("Minted service for session \(sessionId, privacy: .public) (loaded \(service.notes.count) persisted notes; retired: \(retiredSessionIds.contains(sessionId)))")
        print("[NoteService] Minted instance for session \(sessionId) (loaded \(service.notes.count) persisted notes)")
        return service
    }

    private static func evictShared(sessionId: String) {
        sharedInstances.removeValue(forKey: sessionId)
    }

    /// The recording screen's single-note save: update the primary note in
    /// place — keeping its creation timestamp — or create it when non-blank
    /// text first arrives. The decision reads this service's own state, never
    /// a view-local replica delivered asynchronously, so a repeated save can
    /// not mint a second row (TAB-96).
    ///
    /// The creation timestamp is deliberately immutable: it marks where in
    /// the recording the user STARTED the note, and later saves (including
    /// the post-stop flush) must not move that marker. A genuine timestamp 0
    /// means the user typed at second zero.
    func upsertPrimaryNote(text: String, timestamp: TimeInterval) {
        guard stagePrimaryNoteText(text, timestamp: timestamp) else { return }
        saveNotesToPersistence()
        logPrimaryNotePersistIfNeeded()
        if let note = notes.first {
            print("[NoteService] Saved primary note id=\(note.id), characters=\(note.text.count), timestamp=\(note.timestamp), total=\(notes.count)")
        }
    }

    /// The in-memory half of `upsertPrimaryNote`: applies the recording
    /// screen's current text to the primary note WITHOUT touching the store
    /// (TAB-109). The recording screen calls this on every keystroke so this
    /// service — which outlives the screen — is the source of truth at all
    /// times, not only after a debounce fires or a disappear flush runs. The
    /// debounced `upsertPrimaryNote` / `flushPersistedNotes` still persist.
    ///
    /// Returns whether anything changed. Same semantics as the upsert: a
    /// non-blank first text creates the note at `timestamp`; later text
    /// updates it in place (blank becomes a single space so the note keeps
    /// its slot); blank text with no note is ignored; a retired session
    /// accepts nothing.
    @discardableResult
    func stagePrimaryNoteText(_ text: String, timestamp: TimeInterval) -> Bool {
        guard !isRetired else {
            NotesLog.logger.error("Refused note text (\(text.count) chars) for retired session \(self.sessionId, privacy: .public)")
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = notes.indices.first {
            let newText = trimmed.isEmpty ? " " : trimmed
            guard notes[idx].text != newText else { return false }
            hasMutatedNotes = true
            notes[idx].text = newText
            notes = notes
            return true
        }
        guard !trimmed.isEmpty else { return false }
        hasMutatedNotes = true
        notes.append(Note(text: trimmed, timestamp: timestamp))
        return true
    }
    
    private func loadNotesFromPersistence() {
        let key = "\(notesKey)_\(sessionId)"
        if let data = userDefaults.data(forKey: key),
           let decodedNotes = try? JSONDecoder().decode([PersistedNote].self, from: data) {
            notes = decodedNotes.map { $0.makeNote() }
        }
    }
    
    private func saveNotesToPersistence(synchronously: Bool = false) {
        // An instance that never mutated anything has nothing to persist:
        // its array is at best identical to the store and at worst a stale
        // copy of it — writing either back can only erase newer data (an
        // empty stale write is how Sunday's duplicate note was born, TAB-96;
        // round 4 generalized the guard to stale NON-empty writes too).
        guard hasMutatedNotes, !isRetired else { return }

        let key = "\(notesKey)_\(sessionId)"
        let snapshots = notes.map(PersistedNote.init)

        // UserDefaults is documented thread-safe; resolving .standard inside
        // the @Sendable closure avoids capturing the non-Sendable property.
        let write: @Sendable () -> Void = {
            if let data = try? JSONEncoder().encode(snapshots) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }

        if synchronously {
            persistenceQueue.sync(execute: write)
        } else {
            persistenceQueue.async(execute: write)
        }
    }

    /// Blocks until every queued notes `UserDefaults` write has finished.
    /// Account-deletion wipe must see those keys: `addNote` persists
    /// asynchronously, and `clearRecordingNoteSessions` enumerates
    /// `dictionaryRepresentation()` — a write that lands after the scan
    /// would survive `deleteAllLocalUserData`.
    static func drainPendingPersistence() {
        persistenceQueue.sync {}
    }

    /// Blocks until the current in-memory notes are written to UserDefaults.
    /// Use before leaving the recording screen or stopping from the mini-player
    /// so a fresh NoteService(sessionId:) sees the latest text.
    func flushPersistedNotes() {
        saveNotesToPersistence(synchronously: true)
        if hasMutatedNotes, !isRetired, !notes.isEmpty {
            logPrimaryNotePersistIfNeeded()
        }
    }

    func addNote(text: String, timestamp: TimeInterval) {
        guard !isRetired else { return }
        hasMutatedNotes = true
        let note = Note(text: text, timestamp: timestamp)
        notes.append(note)
        saveNotesToPersistence()
        logNoteWritten()
        print("[NoteService] Added note id=\(note.id), characters=\(text.count), timestamp=\(timestamp), total=\(notes.count)")
    }

    func updateNote(id: UUID, newText: String) {
        guard !isRetired else { return }
        if let idx = notes.firstIndex(where: { $0.id == id }) {
            let previous = notes[idx].text
            hasMutatedNotes = true
            notes[idx].text = newText
            notes = notes
            saveNotesToPersistence()
            if previous != newText {
                logNoteWritten()
            }
            print("[NoteService] Updated note id=\(id), characters=\(newText.count), total=\(notes.count)")
        } else {
            print("[NoteService] WARNING: Could not find note with id: \(id) to update")
        }
    }

    func deleteNote(id: UUID) {
        guard !isRetired else { return }
        // Only an applied deletion counts as a mutation — a miss on a stale
        // instance must not license it to overwrite the store (TAB-96).
        guard notes.contains(where: { $0.id == id }) else { return }
        hasMutatedNotes = true
        notes.removeAll { $0.id == id }
        saveNotesToPersistence()
    }
    
    /// Retires the session and wipes its notes. Returns `false` — and does
    /// nothing — when the session belongs to the recording in progress
    /// (TAB-113); callers that rotate or re-key on a clear must branch on it.
    @discardableResult
    func clearSession() -> Bool {
        let key = "\(notesKey)_\(sessionId)"
        if isLiveRecordingSession {
            // Enforced here, not at the callers: every caller already has a
            // guard and one of them still lost two sermons' notes (TAB-113).
            NotesLog.logger.error("REFUSED to clear session \(self.sessionId, privacy: .public): its recording is live (holding \(self.notes.count) notes)")
            return false
        }
        NotesLog.logger.notice("Clearing session \(self.sessionId, privacy: .public); had \(self.notes.count) notes")
        print("[NoteService] Clearing session with key: \(key). Had \(notes.count) notes before clearing")
        Self.retiredSessionIds.insert(sessionId)
        notes.removeAll()
        // Synchronous on the serial persistence queue: FIFO drains any queued
        // write first (no resurrection), and the removal completes before the
        // eviction below — so a same-session `shared(for:)` reacquired right
        // after this call can never load the just-cleared notes (round 3).
        // Bounded cost: at most one pending single-note encode sits ahead.
        persistenceQueue.sync {
            UserDefaults.standard.removeObject(forKey: key)
        }
        Self.evictShared(sessionId: sessionId)
        print("[NoteService] Session cleared. Notes count now: \(notes.count)")
        return true
    }

    private func logPrimaryNotePersistIfNeeded() {
        guard !hasLoggedPrimaryNotePersist else { return }
        hasLoggedPrimaryNotePersist = true
        logNoteWritten()
    }

    private func logNoteWritten() {
        (analytics ?? Self.analytics)?.logEvent(UsageEvent.noteWritten.rawValue, parameters: nil)
    }
}
