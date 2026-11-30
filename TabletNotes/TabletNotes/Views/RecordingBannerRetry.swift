import Foundation

/// Decides what the recording screen's banner "Retry" button does (TAB-144).
///
/// The error strip shows the "Recording was interrupted" notices and a
/// failed post-stop save. The button used to run the completed-recording
/// save whenever the audio file URL existed, which is from the moment
/// recording starts. Live-caption notices are not shown in this strip and
/// have no Retry (TAB-145).
enum RecordingBannerRetry: Equatable {
    /// Re-run the completed-recording save for this finished audio file.
    case saveCompletedRecording(URL)

    /// - Parameters:
    ///   - isRecording: whether a recording is live right now (paused counts).
    ///   - audioFileURL: the recording's audio file, when one is known.
    /// - Returns: what Retry does, or `nil` when the banner offers no Retry.
    static func action(
        isRecording: Bool,
        audioFileURL: URL?
    ) -> RecordingBannerRetry? {
        // The audio file is still being written. Saving it now would create
        // a Sermon over an unfinished file and start processing on it.
        guard !isRecording else { return nil }
        return audioFileURL.map(RecordingBannerRetry.saveCompletedRecording)
    }
}
