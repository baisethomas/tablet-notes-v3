import Foundation

/// Decides what the recording screen's banner "Retry" button does (TAB-144).
///
/// The screen shows every notice in one strip: the live-captions notice, the
/// "Recording was interrupted" notices, and a failed post-stop save. Only the
/// last one is about a finished recording. The button used to run the
/// completed-recording save for all of them, and it was visible as soon as
/// the audio file URL existed, which is the moment recording starts.
enum RecordingBannerRetry: Equatable {
    /// Try live caption startup again. Never touches the recording or a save.
    case restartLiveCaptions
    /// Re-run the completed-recording save for this finished audio file.
    case saveCompletedRecording(URL)

    /// - Parameters:
    ///   - message: the notice the banner is showing.
    ///   - isRecording: whether a recording is live right now (paused counts).
    ///   - audioFileURL: the recording's audio file, when one is known.
    /// - Returns: what Retry does, or `nil` when the banner offers no Retry.
    static func action(
        for message: String,
        isRecording: Bool,
        audioFileURL: URL?
    ) -> RecordingBannerRetry? {
        if message == TranscriptionService.liveCaptionsUnavailableMessage {
            // Captions only make sense for a live recording, and this notice
            // never means a save failed.
            return isRecording ? .restartLiveCaptions : nil
        }
        // The audio file is still being written. Saving it now would create
        // a Sermon over an unfinished file and start processing on it.
        guard !isRecording else { return nil }
        return audioFileURL.map(RecordingBannerRetry.saveCompletedRecording)
    }
}
