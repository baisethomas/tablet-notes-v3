import Foundation
import Testing
@testable import TabletNotes

// TAB-145: an unpaid account saw a red "Live captions couldn't start" error
// with a Retry button on every recording. Nothing was wrong: the token
// endpoint answers 403 for accounts the server does not count as paid. These
// tests run the real startup path (TranscriptionService over a
// StreamingTranscriber with a scripted token provider and socket) and check
// what the recording screen is told to show.
@MainActor
struct LiveCaptionsStartupTests {
    final class ScriptedTokenProvider: LiveSessionTokenProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var _error: Error?
        private var _fetchCount = 0

        init(error: Error?) { _error = error }

        var fetchCount: Int {
            lock.lock(); defer { lock.unlock() }
            return _fetchCount
        }

        func setError(_ error: Error?) {
            lock.lock(); defer { lock.unlock() }
            _error = error
        }

        func fetchSessionToken() async throws -> String {
            let error: Error? = {
                lock.lock(); defer { lock.unlock() }
                _fetchCount += 1
                return _error
            }()
            if let error { throw error }
            return "test-token"
        }
    }

    /// A token request that stays pending until the test settles it.
    final class GatedTokenProvider: LiveSessionTokenProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var pending: CheckedContinuation<String, Error>?

        var isWaiting: Bool {
            lock.lock(); defer { lock.unlock() }
            return pending != nil
        }

        func fetchSessionToken() async throws -> String {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                pending = continuation
                lock.unlock()
            }
        }

        func fail(with error: Error) {
            lock.lock()
            let continuation = pending
            pending = nil
            lock.unlock()
            continuation?.resume(throwing: error)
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

    struct Harness {
        let service: TranscriptionService
        let transcriber: StreamingTranscriber
        let sockets: StreamingTranscriberTests.ScriptedSocketFactory
        let chunks: ChunkSource
    }

    private func makeHarness(tokenProvider: any LiveSessionTokenProviding) -> Harness {
        let chunks = ChunkSource()
        let sockets = StreamingTranscriberTests.ScriptedSocketFactory()
        let transcriber = StreamingTranscriber(
            tokenProvider: tokenProvider,
            socketFactory: sockets,
            reconnectBaseDelay: 0.01,
            maxReconnectDelay: 0.05,
            isNetworkAvailable: { true }
        )
        let service = TranscriptionService(
            liveTranscriber: transcriber,
            makeCaptionChunks: { chunks.makeStream() }
        )
        return Harness(service: service, transcriber: transcriber, sockets: sockets, chunks: chunks)
    }

    @discardableResult
    private func eventually(
        timeout: TimeInterval = 2.0,
        _ condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    /// What the token endpoint's 403 becomes on the client.
    private var notPaidRefusal: Error {
        NetlifyLiveSessionTokenProvider.tokenRequestError(status: 403, body: "Live transcription requires a paid plan")
    }

    private let beginMessage = #"{"type": "Begin", "id": "session-1"}"#

    // MARK: - Plan limit

    @Test func notPaidRefusalShowsThePremiumPlaceholderAndNoBanner() async {
        let provider = ScriptedTokenProvider(error: notPaidRefusal)
        let harness = makeHarness(tokenProvider: provider)

        await harness.service.startLiveCaptions(provider: .assemblyAILive)

        let failure = harness.service.liveCaptionsStartupFailure
        #expect(failure == .premiumRequired)
        #expect(LiveCaptionsNotice.placeholder(for: failure) == "Live captions are part of Premium. Your recording will be transcribed when you finish.")
        #expect(LiveCaptionsNotice.banner(for: failure, isRecording: true) == nil)
    }

    @Test func notPaidRefusalAsksTheTokenEndpointExactlyOnce() async throws {
        let provider = ScriptedTokenProvider(error: notPaidRefusal)
        let harness = makeHarness(tokenProvider: provider)

        await harness.service.startLiveCaptions(provider: .assemblyAILive)
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(provider.fetchCount == 1)
        #expect(await harness.transcriber.isActive == false)
        #expect(harness.service.liveCaptionsStartupFailure == .premiumRequired)
    }

    @Test func aLaterSuccessfulStartClearsThePremiumPlaceholder() async {
        let provider = ScriptedTokenProvider(error: notPaidRefusal)
        let harness = makeHarness(tokenProvider: provider)
        await harness.service.startLiveCaptions(provider: .assemblyAILive)
        #expect(harness.service.liveCaptionsStartupFailure == .premiumRequired)

        provider.setError(nil)
        await harness.service.startLiveCaptions(provider: .assemblyAILive)

        let failure = harness.service.liveCaptionsStartupFailure
        #expect(failure == nil)
        #expect(LiveCaptionsNotice.placeholder(for: failure) == LiveCaptionsNotice.listeningPlaceholder)
        harness.service.stopTranscription()
    }

    // MARK: - Real failures retry in the background

    @Test func serverErrorShowsTheNeutralNoticeAndTheUsualPlaceholder() async {
        let serverError = NetlifyLiveSessionTokenProvider.tokenRequestError(status: 503, body: "Live transcription service not available")
        let harness = makeHarness(tokenProvider: ScriptedTokenProvider(error: serverError))

        await harness.service.startLiveCaptions(provider: .assemblyAILive)

        let failure = harness.service.liveCaptionsStartupFailure
        #expect(failure == .unavailable)
        #expect(LiveCaptionsNotice.banner(for: failure, isRecording: true) == "Live captions unavailable — still recording.")
        #expect(LiveCaptionsNotice.placeholder(for: failure) == LiveCaptionsNotice.listeningPlaceholder)
        harness.service.stopTranscription()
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
            let harness = makeHarness(tokenProvider: ScriptedTokenProvider(error: error))
            await harness.service.startLiveCaptions(provider: .assemblyAILive)
            #expect(harness.service.liveCaptionsStartupFailure == .unavailable, "\(error)")
            harness.service.stopTranscription()
        }
    }

    /// The owner's decision on the review round: no button, captions keep
    /// trying, and the notice goes away by itself when they connect.
    @Test func theNoticeClearsByItselfWhenTheBackgroundRetryStartsStreaming() async {
        let provider = ScriptedTokenProvider(error: URLError(.notConnectedToInternet))
        let harness = makeHarness(tokenProvider: provider)

        await harness.service.startLiveCaptions(provider: .assemblyAILive)
        #expect(harness.service.liveCaptionsStartupFailure == .unavailable)
        #expect(await harness.transcriber.isActive)

        // Still failing: the notice stays through further attempts.
        #expect(await eventually { provider.fetchCount >= 3 })
        #expect(harness.service.liveCaptionsStartupFailure == .unavailable)

        // The network comes back. Nobody taps anything.
        provider.setError(nil)
        #expect(await eventually { harness.sockets.sockets.count == 1 })
        #expect(harness.service.liveCaptionsStartupFailure == .unavailable)
        harness.sockets.sockets.first?.deliver(beginMessage)

        #expect(await eventually { harness.service.liveCaptionsStartupFailure == nil })
        #expect(await harness.transcriber.connectionState == .streaming)
        #expect(LiveCaptionsNotice.banner(for: harness.service.liveCaptionsStartupFailure, isRecording: true) == nil)
        harness.service.stopTranscription()
    }

    @Test func reopeningTheScreenWhileRetryingDoesNotRepublishOrRestart() async {
        let provider = ScriptedTokenProvider(error: URLError(.timedOut))
        let harness = makeHarness(tokenProvider: provider)
        await harness.service.startLiveCaptions(provider: .assemblyAILive)

        var publishes = 0
        let subscription = harness.service.$liveCaptionsStartupFailure.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        // RecordingView's .onAppear calls start again on an active recording.
        await harness.service.startLiveCaptions(provider: .assemblyAILive)

        #expect(publishes == 0)
        #expect(harness.service.liveCaptionsStartupFailure == .unavailable)
        harness.service.stopTranscription()
    }

    // MARK: - Stop

    @Test func stoppingClearsTheFailureSoItCannotLeakIntoTheNextRecording() async {
        let harness = makeHarness(tokenProvider: ScriptedTokenProvider(error: notPaidRefusal))
        await harness.service.startLiveCaptions(provider: .assemblyAILive)
        #expect(harness.service.liveCaptionsStartupFailure == .premiumRequired)

        harness.service.stopTranscription()

        #expect(harness.service.liveCaptionsStartupFailure == nil)
    }

    @Test func stoppingEndsTheBackgroundRetry() async throws {
        let provider = ScriptedTokenProvider(error: URLError(.timedOut))
        let harness = makeHarness(tokenProvider: provider)
        await harness.service.startLiveCaptions(provider: .assemblyAILive)
        #expect(await eventually { provider.fetchCount >= 2 })

        harness.service.stopTranscription()

        #expect(await eventually { await harness.transcriber.isActive == false })
        try await Task.sleep(nanoseconds: 100_000_000)
        let countAfterStop = provider.fetchCount
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(provider.fetchCount == countAfterStop)
        #expect(harness.service.liveCaptionsStartupFailure == nil)
    }

    /// Review round 1: a start still waiting for its token when the recording
    /// stops must not publish its failure after the stop cleared it.
    ///
    /// Both orders are covered. Stop first: the transcriber sees the stop and
    /// reports the start as superseded. Failure first: the transcriber has
    /// already produced its outcome, and the stop lands before this test
    /// yields the main actor, so only the service's own epoch can drop it.
    @Test(arguments: [true, false])
    func aStartThatFailsAfterStopDoesNotBringTheFailureBack(stopBeforeFailure: Bool) async throws {
        for lateError in [URLError(.timedOut) as Error, notPaidRefusal] {
            let provider = GatedTokenProvider()
            let harness = makeHarness(tokenProvider: provider)

            let start = Task { await harness.service.startLiveCaptions(provider: .assemblyAILive) }
            #expect(await eventually { provider.isWaiting })

            if stopBeforeFailure {
                harness.service.stopTranscription()
                provider.fail(with: lateError)
            } else {
                provider.fail(with: lateError)
                // Let the transcriber finish handling the failure off the
                // main actor; the service cannot publish until we yield.
                Thread.sleep(forTimeInterval: 0.05)
                harness.service.stopTranscription()
            }
            await start.value

            #expect(harness.service.liveCaptionsStartupFailure == nil, "\(lateError)")
            #expect(await eventually { await harness.transcriber.isActive == false })
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(harness.service.liveCaptionsStartupFailure == nil, "\(lateError)")
            #expect(await harness.transcriber.isActive == false)
        }
    }

    // MARK: - Screen decisions

    @Test func theNeutralNoticeOnlyShowsWhileRecording() {
        #expect(LiveCaptionsNotice.banner(for: .unavailable, isRecording: false) == nil)
        #expect(LiveCaptionsNotice.banner(for: .premiumRequired, isRecording: false) == nil)
    }

    /// Review round 1: a dismissed notice stays dismissed while the same
    /// failure is reported, and comes back only after a recovery or a stop.
    @Test func aDismissedNoticeStaysDismissedUntilCaptionsRecoverOrStop() {
        #expect(LiveCaptionsNotice.dismissalSurvives(.unavailable))
        #expect(LiveCaptionsNotice.dismissalSurvives(.premiumRequired))
        #expect(LiveCaptionsNotice.dismissalSurvives(nil) == false)
    }

    @Test func onlyA403FromTheTokenEndpointIsThePlanLimit() {
        #expect(NetlifyLiveSessionTokenProvider.tokenRequestError(status: 403, body: "") as? LiveSessionTokenError == .notEntitled)
        for status in [400, 401, 402, 404, 408, 429, 500, 503] {
            #expect(NetlifyLiveSessionTokenProvider.tokenRequestError(status: status, body: "") as? LiveSessionTokenError == nil, "\(status)")
        }
    }
}
