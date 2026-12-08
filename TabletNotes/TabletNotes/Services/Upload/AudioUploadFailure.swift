import Foundation
import os

/// Why an audio upload was refused, and the local-only block we persist so
/// a 413 is not retried on every sync (TAB-147).
///
/// Not a `SermonStageStatus`: those strings are a server-owned contract.
/// This stays on the device and is never pushed.
enum AudioUploadFailure: Error, Equatable, LocalizedError {
    /// HTTP 413 / payload too large from TUS create, TUS PATCH, or a standard PUT.
    case payloadTooLarge(statusCode: Int)

    /// Stored on `Sermon.audioUploadBlock`. Retry clears it.
    static let tooLargeBlock = "too_large"

    enum PathType: String {
        case resumable
        case standard
    }

    /// Device log for 413s. Same subsystem as `NotesLog`; not an analytics event.
    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Creative-Native.TabletNotes",
        category: "upload"
    )

    /// Tests replace this to capture the 413 log line. Production prints it.
    static var logSink: ((String) -> Void)?

    static func isPayloadTooLarge(statusCode: Int) -> Bool {
        statusCode == 413
    }

    static func isPayloadTooLarge(_ error: Error) -> Bool {
        if let failure = error as? AudioUploadFailure {
            if case .payloadTooLarge = failure { return true }
        }
        if let upload = error as? UploadManagerError {
            switch upload {
            case .createFailed(let status), .patchFailed(let status):
                return isPayloadTooLarge(statusCode: status)
            default:
                break
            }
        }
        return false
    }

    static func httpStatus(from error: Error) -> Int? {
        if let failure = error as? AudioUploadFailure {
            if case .payloadTooLarge(let status) = failure { return status }
        }
        if let upload = error as? UploadManagerError {
            switch upload {
            case .createFailed(let status), .patchFailed(let status):
                return status
            default:
                break
            }
        }
        return nil
    }

    static func shouldSkipAutomaticUpload(block: String?) -> Bool {
        block == tooLargeBlock
    }

    /// Automatic *create* (the audio upload) is skipped while blocked.
    /// A sermon that already has a `remoteId` still pushes metadata/notes/summary.
    static func shouldSkipAutomaticCreate(block: String?, remoteId: String?) -> Bool {
        shouldSkipAutomaticUpload(block: block) && (remoteId ?? "").isEmpty
    }

    /// One client log line. No file path (those contain the user id), no
    /// transcript/notes, no analytics event.
    static func logLine(
        statusCode: Int,
        fileSizeBytes: Int64,
        sermonLocalId: UUID,
        pathType: PathType
    ) -> String {
        "[SyncService] Audio upload refused status=\(statusCode) bytes=\(fileSizeBytes) local_id=\(sermonLocalId.uuidString) path=\(pathType.rawValue)"
    }

    static func logPayloadTooLarge(
        statusCode: Int,
        fileSizeBytes: Int64,
        sermonLocalId: UUID,
        pathType: PathType
    ) {
        let line = logLine(
            statusCode: statusCode,
            fileSizeBytes: fileSizeBytes,
            sermonLocalId: sermonLocalId,
            pathType: pathType
        )
        logSink?(line)
        print(line)
        logger.error("\(line, privacy: .public)")
    }

    var errorDescription: String? {
        switch self {
        case .payloadTooLarge:
            return "This recording is too large to upload."
        }
    }
}
