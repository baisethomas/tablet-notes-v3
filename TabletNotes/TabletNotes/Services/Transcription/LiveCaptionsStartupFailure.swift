import Foundation

/// Why live captions did not start for this recording (TAB-145).
///
/// The two cases need different treatment on screen: one is a plan limit and
/// nothing is wrong, the other is a real failure. Neither affects recording.
enum LiveCaptionsStartupFailure: Equatable {
    /// The server refused the caption token because the account is not paid.
    case premiumRequired
    /// Anything else: network, server error, auth, decode. Captions keep
    /// retrying in the background while this is reported.
    case unavailable

    init(_ error: Error) {
        self = (error as? LiveSessionTokenError) == .notEntitled ? .premiumRequired : .unavailable
    }
}
