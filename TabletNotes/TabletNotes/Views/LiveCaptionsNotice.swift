import Foundation

/// What the recording screen says when live captions did not start (TAB-145).
///
/// A plan limit is not an error, so it gets no banner: the empty transcript
/// area explains it instead. A real failure keeps a one-line notice, shown in
/// a neutral colour by the view. Neither offers Retry.
enum LiveCaptionsNotice {
    static let listeningPlaceholder = "...spoken words will appear here..."
    static let premiumPlaceholder = "Live captions are part of Premium. Your recording will be transcribed when you finish."
    static let unavailableBanner = "Live captions unavailable — still recording."

    /// Text for the transcript area while no caption text has arrived.
    static func placeholder(for failure: LiveCaptionsStartupFailure?) -> String {
        failure == .premiumRequired ? premiumPlaceholder : listeningPlaceholder
    }

    /// The notice strip's text, or nil when there is no strip.
    static func banner(for failure: LiveCaptionsStartupFailure?, isRecording: Bool) -> String? {
        guard isRecording, failure == .unavailable else { return nil }
        return unavailableBanner
    }

    /// Whether a notice the user dismissed stays dismissed after the service
    /// publishes `failure`. It stays while a failure is still being reported
    /// and resets once captions recover or the recording stops (both publish
    /// nil), so only a new failure after that can show the notice again.
    static func dismissalSurvives(_ failure: LiveCaptionsStartupFailure?) -> Bool {
        failure != nil
    }
}
