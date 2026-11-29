import Foundation
import Testing
@testable import TabletNotes

// TAB-145: an unpaid account saw a red "Live captions couldn't start" error
// with a Retry button on every recording. Nothing was wrong: the token
// endpoint answers 403 for accounts the server does not count as paid. These
// tests run the real startup path (TranscriptionService over a
// StreamingTranscriber with a scripted token provider) and check what the
// recording screen is told to show.
@MainActor
struct LiveCaptionsStartupTests {
    final class ScriptedTokenProvider: LiveSessionTokenProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var _error: Error?

        init(error: Error?) { _error = error }

        func setError(_ error: Error?) {
            lock.lock(); defer { lock.unlock() }
            _error = error
        }

        func fetchSessionToken() async throws -> String {
            let error: Error? = {
                lock.lock(); defer { lock.unlock() }
                return _error
            }()
            if let error { throw error }
            return "test-token"
        }
    }

    /// Holds caption streams open so a started session is not ended by its
    /// audio source finishing.
    final class ChunkSource {
        private var continuations: [AsyncStream<AudioChunk>.Continuation] = []

        func makeStream() -> AsyncStream<AudioChunk> {
            let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
            continuations.append(continuation)
            return stream
        }
    }

    private func makeService(tokenError: Error?) -> (TranscriptionService, ScriptedTokenProvider, ChunkSource) {
        let provider = ScriptedTokenProvider(error: tokenError)
        let chunks = ChunkSource()
        let transcriber = StreamingTranscriber(
            tokenProvider: provider,
            socketFactory: StreamingTranscriberTests.ScriptedSocketFactory(),
            isNetworkAvailable: { true }
        )
        let service = TranscriptionService(
            liveTranscriber: transcriber,
            makeCaptionChunks: { chunks.makeStream() }
        )
        return (service, provider, chunks)
    }

    /// What the token endpoint's 403 becomes on the client.
    private var notPaidRefusal: Error {
        NetlifyLiveSessionTokenProvider.tokenRequestError(status: 403, body: "Live transcription requires a paid plan")
    }

    @Test func notPaidRefusalShowsThePremiumPlaceholderAndNoBanner() async {
        let (service, _, _) = makeService(tokenError: notPaidRefusal)

        await service.startLiveCaptions(provider: .assemblyAILive)

        let failure = service.liveCaptionsStartupFailure
        #expect(failure == .premiumRequired)
        #expect(LiveCaptionsNotice.placeholder(for: failure) == "Live captions are part of Premium. Your recording will be transcribed when you finish.")
        #expect(LiveCaptionsNotice.banner(for: failure, isRecording: true) == nil)
    }

    @Test func serverErrorShowsTheNeutralNoticeAndTheUsualPlaceholder() async {
        let serverError = NetlifyLiveSessionTokenProvider.tokenRequestError(status: 503, body: "Live transcription service not available")
        let (service, _, _) = makeService(tokenError: serverError)

        await service.startLiveCaptions(provider: .assemblyAILive)

        let failure = service.liveCaptionsStartupFailure
        #expect(failure == .unavailable)
        #expect(LiveCaptionsNotice.banner(for: failure, isRecording: true) == "Live captions unavailable — still recording.")
        #expect(LiveCaptionsNotice.placeholder(for: failure) == LiveCaptionsNotice.listeningPlaceholder)
    }

    @Test func networkAndAuthFailuresAreNotMistakenForThePlanLimit() async {
        let failures: [Error] = [
            URLError(.notConnectedToInternet),
            NSError(domain: "AuthError", code: 401),
            NetlifyLiveSessionTokenProvider.tokenRequestError(status: 401, body: "Unauthorized"),
            NetlifyLiveSessionTokenProvider.tokenRequestError(status: 429, body: "Too many requests"),
            NSError(domain: "TokenDecodeError", code: 1)
        ]
        for error in failures {
            let (service, _, _) = makeService(tokenError: error)
            await service.startLiveCaptions(provider: .assemblyAILive)
            #expect(service.liveCaptionsStartupFailure == .unavailable, "\(error)")
        }
    }

    @Test func aSuccessfulStartClearsBothTreatments() async {
        for firstError in [notPaidRefusal, URLError(.timedOut) as Error] {
            let (service, provider, _) = makeService(tokenError: firstError)
            await service.startLiveCaptions(provider: .assemblyAILive)
            #expect(service.liveCaptionsStartupFailure != nil)

            provider.setError(nil)
            await service.startLiveCaptions(provider: .assemblyAILive)

            let failure = service.liveCaptionsStartupFailure
            #expect(failure == nil)
            #expect(LiveCaptionsNotice.banner(for: failure, isRecording: true) == nil)
            #expect(LiveCaptionsNotice.placeholder(for: failure) == LiveCaptionsNotice.listeningPlaceholder)
            service.stopTranscription()
        }
    }

    @Test func stoppingClearsTheFailureSoItCannotLeakIntoTheNextRecording() async {
        let (service, _, _) = makeService(tokenError: notPaidRefusal)
        await service.startLiveCaptions(provider: .assemblyAILive)
        #expect(service.liveCaptionsStartupFailure == .premiumRequired)

        service.stopTranscription()

        #expect(service.liveCaptionsStartupFailure == nil)
    }

    @Test func theNeutralNoticeOnlyShowsWhileRecording() {
        #expect(LiveCaptionsNotice.banner(for: .unavailable, isRecording: false) == nil)
        #expect(LiveCaptionsNotice.banner(for: .premiumRequired, isRecording: false) == nil)
    }

    @Test func onlyA403FromTheTokenEndpointIsThePlanLimit() {
        #expect(NetlifyLiveSessionTokenProvider.tokenRequestError(status: 403, body: "") as? LiveSessionTokenError == .notEntitled)
        for status in [400, 401, 402, 404, 408, 429, 500, 503] {
            #expect(NetlifyLiveSessionTokenProvider.tokenRequestError(status: status, body: "") as? LiveSessionTokenError == nil, "\(status)")
        }
    }
}
