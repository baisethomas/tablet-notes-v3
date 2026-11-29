import Foundation
import Combine
import SwiftData

/// Transcription facade. Live captions run on `StreamingTranscriber`
/// (consuming `AudioCaptureEngine`'s caption stream — this class touches no
/// audio hardware); post-recording file transcription is delegated to
/// `AssemblyAITranscriptionService`. The deprecated Apple Speech path — which
/// owned its own `AVAudioEngine` and was one of the three capture stacks
/// fighting over the audio session — was deleted in the TAB-71 rewrite.
class TranscriptionService: NSObject, ObservableObject {
    private let transcriptSubject = CurrentValueSubject<String, Never>("")
    var transcriptPublisher: AnyPublisher<String, Never> { transcriptSubject.eraseToAnyPublisher() }

    /// Why live captions did not start, or nil when they started (or were
    /// stopped). Recording is unaffected either way: the audio is still saved
    /// and transcribed afterwards, so the UI treats this as information, not
    /// as an app error (TAB-145).
    @Published private(set) var liveCaptionsStartupFailure: LiveCaptionsStartupFailure?

    // Service instances
    private let assemblyAITranscriptionService = AssemblyAITranscriptionService()
    private let liveTranscriber: StreamingTranscriber
    /// Where caption audio comes from. Injected so tests never touch the
    /// shared capture engine.
    private let makeCaptionChunks: () -> AsyncStream<AudioChunk>
    private let settingsService = SettingsService.shared
    private let authManager = AuthenticationManager.shared
    private var transcriptForwardingTask: Task<Void, Never>?

    init(
        liveTranscriber: StreamingTranscriber = StreamingTranscriber(),
        makeCaptionChunks: @escaping () -> AsyncStream<AudioChunk> = { AudioCaptureEngine.shared.makeCaptionStream() }
    ) {
        self.liveTranscriber = liveTranscriber
        self.makeCaptionChunks = makeCaptionChunks
        super.init()
    }

    deinit {
        transcriptForwardingTask?.cancel()
    }

    /// Gets the effective transcription provider from SettingsService
    @MainActor
    private func getEffectiveTranscriptionProvider() -> TranscriptionProvider {
        let effectiveProvider = settingsService.effectiveTranscriptionProvider
        print("[TranscriptionService] Auto-selected provider: \(effectiveProvider.rawValue)")
        return effectiveProvider
    }

    func startTranscription() throws {
        Task { @MainActor in
            let provider = getEffectiveTranscriptionProvider()
            print("[TranscriptionService] Using transcription provider: \(provider.rawValue)")
            await self.startLiveCaptions(provider: provider)
        }
    }

    @MainActor
    func startLiveCaptions(provider: TranscriptionProvider) async {
        switch provider {
        case .assemblyAILive:
            break
        case .appleSpeech:
            print("[TranscriptionService] Apple Speech is deprecated. Using AssemblyAI Live instead.")
        case .assemblyAI:
            print("[TranscriptionService] Regular AssemblyAI doesn't support live transcription. Using AssemblyAI Live instead.")
        }

        // Re-entry is normal: RecordingView's .onAppear restarts captions when
        // returning to an active recording. A live session makes this a no-op —
        // checked BEFORE creating a caption stream, because makeCaptionStream
        // replaces the engine's consumer and would starve the running session.
        guard !(await liveTranscriber.isActive) else {
            print("[TranscriptionService] Live captions already active")
            return
        }

        // A fresh session must not replay the previous recording's transcript:
        // this CurrentValueSubject otherwise feeds the last sermon's text into
        // the new RecordingView (and its scripture detection) until the first
        // new turn arrives — or indefinitely if caption startup fails.
        transcriptSubject.send("")

        // Wire the transcript feed before starting so no update is missed.
        let updates = await liveTranscriber.transcriptUpdates()
        transcriptForwardingTask?.cancel()
        transcriptForwardingTask = Task { @MainActor [weak self] in
            for await transcript in updates {
                self?.transcriptSubject.send(transcript)
            }
        }

        // Captions consume the capture engine's chunk stream; they never touch
        // audio hardware. If this fails, recording is unaffected.
        let chunks = makeCaptionChunks()
        do {
            try await liveTranscriber.start(chunks: chunks, sampleRate: AudioCaptureEngine.captionSampleRate)
            liveCaptionsStartupFailure = nil
        } catch {
            print("[TranscriptionService] Failed to start live captions: \(error)")
            liveCaptionsStartupFailure = LiveCaptionsStartupFailure(error)
        }
    }

    func stopTranscription() {
        print("[TranscriptionService] Stopping transcription...")
        transcriptForwardingTask?.cancel()
        transcriptForwardingTask = nil
        // A startup failure describes the recording that just ended.
        liveCaptionsStartupFailure = nil
        Task {
            await liveTranscriber.stop()
        }
    }

    // MARK: - Post-recording transcription from file

    func transcribeAudioFile(url: URL, completion: @escaping (_ text: String?, _ segments: [TranscriptSegment]) -> Void) {
        assemblyAITranscriptionService.transcribeAudioFile(url: url) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let (text, segments)):
                    completion(text, segments)
                case .failure(let error):
                    print("[TranscriptionService] Transcription error: \(error.localizedDescription)")
                    completion(nil, [])
                }
            }
        }
    }

    // Enhanced version that returns Result for better error handling
    func transcribeAudioFileWithResult(url: URL, completion: @escaping (Result<(String, [TranscriptSegment]), Error>) -> Void) {
        assemblyAITranscriptionService.transcribeAudioFile(url: url, completion: completion)
    }

    func resumeAssemblyAITranscription(
        jobId: String,
        audioURL: URL,
        completion: @escaping (Result<(String, [TranscriptSegment]), Error>) -> Void
    ) {
        assemblyAITranscriptionService.resumePollingTranscription(jobId: jobId, audioURL: audioURL, completion: completion)
    }
}
