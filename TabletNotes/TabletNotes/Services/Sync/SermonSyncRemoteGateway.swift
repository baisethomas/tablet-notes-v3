import Foundation

@MainActor
protocol SermonSyncRemoteGatewayProtocol {
    func fetchRemoteSermons(for userId: UUID) async throws -> [RemoteSermonData]
    func createRemoteSermon(data: SermonSyncData) async throws -> RemoteSermonCreateResult
    /// Returns the scopes the backend acknowledged. An older backend that
    /// omits `syncedScopes` is treated as acknowledging everything.
    func updateRemoteSermon(remoteId: String, data: SermonSyncData) async throws -> SermonSyncScopes
    func downloadAudioFile(from url: URL, remotePath: String?) async throws -> URL
    func deleteRemoteSermon(remoteId: String) async throws
    func deleteAllRemoteData(for userId: UUID) async throws
}

@MainActor
final class SermonSyncRemoteGateway: SermonSyncRemoteGatewayProtocol {
    private let supabaseService: SupabaseServiceProtocol
    private let audioUploader: any SermonAudioUploading
    private let isResumableUploadsEnabled: () -> Bool
    private let resumeStore: UploadResumeStoring
    private let authUserIdProvider: (() async throws -> UUID)?
    private let apiBaseURL = "https://comfy-daffodil-7ecc55.netlify.app"

    /// `updatedAt` orders sync merges, so it keeps its fractional seconds —
    /// the default ISO8601 formatter truncates to whole seconds, shifting the
    /// stored row up to ~1s earlier than the snapshot it represents (TAB-95
    /// review). Postgres `timestamptz` stores the precision; PostgREST already
    /// returns it on pull.
    static let updatedAtFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(
        supabaseService: SupabaseServiceProtocol,
        audioUploader: (any SermonAudioUploading)? = nil,
        resumeStore: UploadResumeStoring? = nil,
        isResumableUploadsEnabled: (() -> Bool)? = nil,
        authUserIdProvider: (() async throws -> UUID)? = nil
    ) {
        self.supabaseService = supabaseService
        self.audioUploader = audioUploader ?? UploadManager.shared
        self.resumeStore = resumeStore ?? UploadResumeStore()
        self.isResumableUploadsEnabled = isResumableUploadsEnabled ?? {
            FeatureFlags.shared.resumableUploads
        }
        self.authUserIdProvider = authUserIdProvider
    }

    func fetchRemoteSermons(for userId: UUID) async throws -> [RemoteSermonData] {
        try await supabaseService.fetchRemoteSermons(for: userId)
    }

    /// Builds the create-sermon request body. Extracted so a test can execute
    /// it (TAB-95): the payload must carry the snapshot's `updatedAt` — the
    /// server honors it (`create-sermon.js` falls back to server time only
    /// when absent), and without it the row is stamped at POST-completion,
    /// *after* the whole audio upload, so the next pull sees a "newer" row
    /// carrying the pre-completion statuses and walks local state backwards.
    static func createSermonPayload(
        data: SermonSyncData,
        audioFilePath: String,
        audioFileUrl: String,
        audioFileName: String,
        fileSize: Int
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "localId": data.id.uuidString,
            "title": data.title,
            "audioFilePath": audioFilePath,
            "audioFileUrl": audioFileUrl,
            "audioFileName": audioFileName,
            "audioFileSizeBytes": fileSize,
            "duration": 0,
            "date": ISO8601DateFormatter().string(from: data.date),
            "serviceType": data.serviceType,
            "speaker": data.speaker as Any,
            "transcriptionStatus": data.transcriptionStatus,
            "summaryStatus": data.summaryStatus,
            "isArchived": data.isArchived,
            "updatedAt": updatedAtFormatter.string(from: data.updatedAt)
        ]

        if let notes = data.notes, !notes.isEmpty {
            payload["notes"] = notes.map { note in
                [
                    "id": note.id.uuidString,
                    "text": note.text,
                    // The backend notes.timestamp column is an integer;
                    // fractional seconds fail the whole note insert (TAB-56).
                    "timestamp": Int(note.timestamp.rounded())
                ]
            }
        }

        if let transcript = data.transcript {
            payload["transcript"] = transcriptWireObject(transcript)
        }

        if let summary = data.summary {
            payload["summary"] = [
                "id": summary.id.uuidString,
                "title": summary.title,
                "text": summary.text,
                "type": summary.type,
                "status": summary.status
            ]
        }

        return payload
    }

    /// Builds the update-sermon request body. Extracted so tests can assert
    /// transcript segments serialize onto the existing JSONB field (TAB-40).
    static func updateSermonPayload(remoteId: String, data: SermonSyncData) -> [String: Any] {
        var payload: [String: Any] = [
            "remoteId": remoteId,
            "updatedAt": updatedAtFormatter.string(from: data.updatedAt)
        ]

        if data.scopes.metadata {
            payload["title"] = data.title
            payload["date"] = ISO8601DateFormatter().string(from: data.date)
            payload["serviceType"] = data.serviceType
            payload["speaker"] = data.speaker as Any
            payload["audioFileName"] = data.audioFileURL.lastPathComponent
            payload["transcriptionStatus"] = data.transcriptionStatus
            payload["summaryStatus"] = data.summaryStatus
            payload["isArchived"] = data.isArchived
        }

        if let notes = data.notes {
            payload["notes"] = notes.map { note in
                [
                    "id": note.id.uuidString,
                    "text": note.text,
                    // The backend notes.timestamp column is an integer;
                    // fractional seconds fail the whole note insert (TAB-56).
                    "timestamp": Int(note.timestamp.rounded())
                ]
            }
        }

        if let transcript = data.transcript {
            payload["transcript"] = transcriptWireObject(transcript)
        }

        if let summary = data.summary {
            payload["summary"] = [
                "id": summary.id.uuidString,
                "title": summary.title,
                "text": summary.text,
                "type": summary.type,
                "status": summary.status
            ]
        }

        return payload
    }

    static func transcriptWireObject(_ transcript: TranscriptSyncPayload) -> [String: Any] {
        [
            "id": transcript.id.uuidString,
            "text": transcript.text,
            "segments": TranscriptSegmentCodec.wireObjects(from: transcript.segments),
            "status": "complete"
        ]
    }

    /// Uploads the on-device audio and returns the storage object path.
    /// Create and Retry share this so a `failed_permanent` Retry can point the
    /// job at a newly uploaded object (`update-sermon` does not accept `audioFilePath`).
    func uploadAudioObject(localFile: URL, sermonLocalId: UUID) async throws -> String {
        let audioFileName = localFile.lastPathComponent
        let fileSize = try FileManager.default.attributesOfItem(atPath: localFile.path)[.size] as? Int ?? 0
        let pathType: AudioUploadFailure.PathType = isResumableUploadsEnabled() ? .resumable : .standard

        do {
            return try await uploadAudioObjectOnce(
                localFile: localFile,
                audioFileName: audioFileName,
                fileSize: fileSize,
                sermonLocalId: sermonLocalId,
                pathType: pathType
            )
        } catch {
            if AudioUploadFailure.isPayloadTooLarge(error) {
                AudioUploadFailure.logPayloadTooLarge(
                    statusCode: AudioUploadFailure.httpStatus(from: error) ?? 413,
                    fileSizeBytes: Int64(fileSize),
                    sermonLocalId: sermonLocalId,
                    pathType: pathType
                )
            }
            throw error
        }
    }

    private func uploadAudioObjectOnce(
        localFile: URL,
        audioFileName: String,
        fileSize: Int,
        sermonLocalId: UUID,
        pathType: AudioUploadFailure.PathType
    ) async throws -> String {
        if pathType == .resumable {
            print("[SyncService] Resumable upload path taken for sermon \(sermonLocalId)")
            let ownerUserId = try await currentAuthUserId()
            let plan = try await ResumableUploadPathResolver.plan(
                sermonLocalId: sermonLocalId,
                localFile: localFile,
                fileLength: Int64(fileSize),
                ownerUserId: ownerUserId,
                resumeStore: resumeStore,
                mint: { [supabaseService] in
                    let minted = try await supabaseService.getSignedUploadURL(
                        for: audioFileName,
                        contentType: "audio/m4a",
                        fileSize: fileSize,
                        sermonLocalId: sermonLocalId
                    )
                    return (minted.path, minted.upsert)
                },
                mayPersistNewRecord: { [audioUploader] in
                    audioUploader.acceptsResumableAdmission
                },
                abandonStaleRecord: { [audioUploader] record in
                    try await audioUploader.abandonStaleResumeRecord(record)
                }
            )
            try await audioUploader.uploadResumable(
                localFile: localFile,
                sermonLocalId: sermonLocalId,
                objectPath: plan.objectPath,
                upsert: plan.upsert
            )
            return plan.objectPath
        }

        // Part A: streaming PUT on a foreground session. Passing the
        // sermon's local id gives this upload a stable object path, so a
        // retry replaces its own partial rather than orphaning a ~100MB
        // object nothing reaps (TAB-73).
        let upload = try await supabaseService.getSignedUploadURL(
            for: audioFileName,
            contentType: "audio/m4a",
            fileSize: fileSize,
            sermonLocalId: sermonLocalId
        )
        try await supabaseService.uploadAudioFile(
            at: localFile,
            to: upload.uploadUrl,
            upsert: upload.upsert
        )
        return upload.path
    }

    func createRemoteSermon(data: SermonSyncData) async throws -> RemoteSermonCreateResult {
        print("[SyncService] Creating remote sermon: \(data.title)")

        let audioFileName = data.audioFileURL.lastPathComponent
        let fileSize = try FileManager.default.attributesOfItem(atPath: data.audioFileURL.path)[.size] as? Int ?? 0

        let objectPath = try await uploadAudioObject(
            localFile: data.audioFileURL,
            sermonLocalId: data.id
        )

        let audioFileURL = try supabaseService.client.storage
            .from("sermon-audio")
            .getPublicURL(path: objectPath)

        let payload = Self.createSermonPayload(
            data: data,
            audioFilePath: objectPath,
            audioFileUrl: audioFileURL.absoluteString,
            audioFileName: audioFileName,
            fileSize: fileSize
        )

        // Minted AFTER the upload: the transfer can take minutes, and a token
        // fetched up front could be stale by the time the POST runs.
        let token = try await getAuthToken()

        let url = URL(string: "\(apiBaseURL)/.netlify/functions/create-sermon")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        request.httpBody = jsonData

        let (responseData, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SyncError.networkError
        }

        if httpResponse.statusCode == 409 {
            print("[SyncService] ⚠️ Sermon already exists in cloud")
            throw SyncError.remoteAlreadyExists
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            if let responseString = String(data: responseData, encoding: .utf8) {
                print("[SyncService] ❌ API error response: \(responseString)")
            }
            throw SyncError.networkError
        }

        let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
        guard let data = json?["data"] as? [String: Any],
              let sermonId = data["id"] as? String else {
            throw SyncError.dataCorruption
        }

        let syncedScopes = parseSyncedScopes(data["syncedScopes"])
        if syncedScopes != .all {
            print("[SyncService] ⚠️ Sermon created with partial child inserts: \(sermonId)")
        } else {
            print("[SyncService] ✅ Sermon created with ID: \(sermonId)")
        }

        return RemoteSermonCreateResult(remoteId: sermonId, syncedScopes: syncedScopes)
    }

    /// Older backend deployments omit syncedScopes — treat as fully synced,
    /// which matches the previous clear-everything behavior.
    private func parseSyncedScopes(_ value: Any?) -> SermonSyncScopes {
        guard let dict = value as? [String: Any] else { return .all }
        return SermonSyncScopes(
            metadata: dict["metadata"] as? Bool ?? true,
            notes: dict["notes"] as? Bool ?? true,
            transcript: dict["transcript"] as? Bool ?? true,
            summary: dict["summary"] as? Bool ?? true
        )
    }

    func updateRemoteSermon(remoteId: String, data: SermonSyncData) async throws -> SermonSyncScopes {
        print("[SyncService] Updating remote sermon: \(data.title) (remoteId: \(remoteId))")

        let token = try await getAuthToken()
        let payload = Self.updateSermonPayload(remoteId: remoteId, data: data)

        let url = URL(string: "\(apiBaseURL)/.netlify/functions/update-sermon")!
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (responseData, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SyncError.networkError
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            if let responseString = String(data: responseData, encoding: .utf8) {
                print("[SyncService] ❌ Update error response: \(responseString)")
            }
            throw SyncError.networkError
        }

        // A 2xx no longer means every child scope landed (TAB-110): the
        // backend reports per-scope outcomes and the caller clears only those.
        let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any]
        let syncedScopes = parseSyncedScopes((json?["data"] as? [String: Any])?["syncedScopes"])
        if syncedScopes != .all {
            print("[SyncService] ⚠️ Sermon updated with partial child writes: \(remoteId)")
        }
        return syncedScopes
    }

    func downloadAudioFile(from url: URL, remotePath: String? = nil) async throws -> URL {
        let fileName = url.lastPathComponent
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let audioRecordingsPath = documentsPath.appendingPathComponent("AudioRecordings")
        let localURL = audioRecordingsPath.appendingPathComponent(fileName)

        return try await supabaseService.downloadAudioFile(
            filename: fileName,
            localURL: localURL,
            remotePath: remotePath
        )
    }

    func deleteRemoteSermon(remoteId: String) async throws {
        print("[SyncService] Deleting remote sermon: \(remoteId)")

        let token = try await getAuthToken()

        var components = URLComponents(string: "\(apiBaseURL)/.netlify/functions/delete-sermon")!
        components.queryItems = [URLQueryItem(name: "sermonId", value: remoteId)]

        guard let url = components.url else {
            throw SyncError.networkError
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (responseData, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SyncError.networkError
        }

        // Already gone remotely — safe to proceed with the local delete.
        if httpResponse.statusCode == 404 {
            print("[SyncService] ⚠️ Remote sermon \(remoteId) not found, treating as deleted")
            return
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            if let responseString = String(data: responseData, encoding: .utf8) {
                print("[SyncService] ❌ Delete error response: \(responseString)")
            }
            throw SyncError.networkError
        }

        print("[SyncService] ✅ Remote sermon deleted: \(remoteId)")
    }

    func deleteAllRemoteData(for userId: UUID) async throws {
        _ = userId
    }

    private func getAuthToken() async throws -> String {
        do {
            let session = try await supabaseService.client.auth.session
            return session.accessToken
        } catch {
            print("[SyncService] Session expired, attempting refresh...")
            do {
                let refreshedSession = try await supabaseService.client.auth.refreshSession()
                print("[SyncService] Token refreshed successfully")
                return refreshedSession.accessToken
            } catch {
                print("[SyncService] Token refresh failed: \(error.localizedDescription)")
                throw SyncError.authenticationFailed
            }
        }
    }

    private func currentAuthUserId() async throws -> UUID {
        if let authUserIdProvider {
            return try await authUserIdProvider()
        }
        let session = try await supabaseService.client.auth.session
        return session.user.id
    }
}
