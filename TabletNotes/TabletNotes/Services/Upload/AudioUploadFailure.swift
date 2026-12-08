import Foundation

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

    static func shouldSkipAutomaticUpload(block: String?) -> Bool {
        block == tooLargeBlock
    }

    var errorDescription: String? {
        switch self {
        case .payloadTooLarge:
            return "This recording is too large to upload."
        }
    }
}
