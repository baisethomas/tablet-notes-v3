import Foundation
import Testing
@testable import TabletNotes

// TAB-144: the recording screen's banner "Retry" always ran the
// completed-recording save. With the live-captions notice up mid-recording,
// that saved a Sermon pointing at the audio file still being written, started
// processing on it, and left the screen. Retry on that notice must restart
// captions, and nothing may run the save while a recording is live.
struct RecordingBannerRetryTests {
    private let audioURL = URL(fileURLWithPath: "/tmp/recording-in-progress.m4a")
    private let liveCaptionsNotice = TranscriptionService.liveCaptionsUnavailableMessage
    private let saveFailure = "The sermon could not be saved."
    private let interruptedNotices = [
        "Recording was interrupted. The audio may have been saved.",
        "Recording was interrupted. Please start a new recording."
    ]

    @Test func liveCaptionsNoticeDuringRecordingRestartsCaptionsNotTheSave() {
        let action = RecordingBannerRetry.action(
            for: liveCaptionsNotice,
            isRecording: true,
            audioFileURL: audioURL
        )
        #expect(action == .restartLiveCaptions)
        #expect(action != .saveCompletedRecording(audioURL))
    }

    @Test func liveCaptionsNoticeNeverSavesEvenAfterTheRecordingStopped() {
        let action = RecordingBannerRetry.action(
            for: liveCaptionsNotice,
            isRecording: false,
            audioFileURL: audioURL
        )
        // No recording to caption and nothing failed to save: no Retry.
        #expect(action == nil)
    }

    @Test func nothingSavesWhileARecordingIsLive() {
        for message in interruptedNotices + [saveFailure] {
            let action = RecordingBannerRetry.action(
                for: message,
                isRecording: true,
                audioFileURL: audioURL
            )
            #expect(action == nil, "\(message)")
        }
    }

    @Test func postStopSaveFailureStillRetriesTheSave() {
        let action = RecordingBannerRetry.action(
            for: saveFailure,
            isRecording: false,
            audioFileURL: audioURL
        )
        #expect(action == .saveCompletedRecording(audioURL))
    }

    @Test func interruptedNoticesAfterStopKeepTheirSaveRetry() {
        for message in interruptedNotices {
            let action = RecordingBannerRetry.action(
                for: message,
                isRecording: false,
                audioFileURL: audioURL
            )
            #expect(action == .saveCompletedRecording(audioURL), "\(message)")
        }
    }

    @Test func noAudioFileMeansNoSaveRetry() {
        #expect(RecordingBannerRetry.action(for: saveFailure, isRecording: false, audioFileURL: nil) == nil)
        #expect(RecordingBannerRetry.action(for: liveCaptionsNotice, isRecording: true, audioFileURL: nil) == .restartLiveCaptions)
    }
}
