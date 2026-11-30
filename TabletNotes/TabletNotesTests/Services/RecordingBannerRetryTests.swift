import Foundation
import Testing
@testable import TabletNotes

// TAB-144: the recording screen's banner "Retry" always ran the
// completed-recording save, and it was visible from the moment recording
// started. Tapping it mid-recording saved a Sermon pointing at the audio
// file still being written, started processing on it, and left the screen.
// Nothing may run the save while a recording is live. (TAB-145 moved the
// live-captions notice out of this banner; it has no Retry.)
struct RecordingBannerRetryTests {
    private let audioURL = URL(fileURLWithPath: "/tmp/recording-in-progress.m4a")

    @Test func nothingSavesWhileARecordingIsLive() {
        let action = RecordingBannerRetry.action(isRecording: true, audioFileURL: audioURL)
        #expect(action == nil)
        #expect(action != .saveCompletedRecording(audioURL))
    }

    @Test func aStoppedRecordingKeepsItsSaveRetry() {
        let action = RecordingBannerRetry.action(isRecording: false, audioFileURL: audioURL)
        #expect(action == .saveCompletedRecording(audioURL))
    }

    @Test func noAudioFileMeansNoRetry() {
        #expect(RecordingBannerRetry.action(isRecording: false, audioFileURL: nil) == nil)
        #expect(RecordingBannerRetry.action(isRecording: true, audioFileURL: nil) == nil)
    }
}
