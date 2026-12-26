import AVFoundation
import XCTest

@testable import MacParakeetCore

private actor StubCloudService: CloudDictationServing {
    private let transcript: Result<String, Error>
    private let merged: Result<String, Error>
    private let transcribeDelay: Duration
    private(set) var transcribeCount = 0
    private(set) var mergeCount = 0

    init(
        transcript: Result<String, Error>, merged: Result<String, Error> = .success(""),
        transcribeDelay: Duration = .zero
    ) {
        self.transcript = transcript
        self.merged = merged
        self.transcribeDelay = transcribeDelay
    }

    func transcribe(audioURL: URL) async throws -> String {
        transcribeCount += 1
        if transcribeDelay > .zero { try await Task.sleep(for: transcribeDelay) }
        return try transcript.get()
    }

    func merge(local: String, cloud: String) async throws -> String {
        mergeCount += 1
        return try merged.get()
    }
}

private final class CloudURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: ((URLRequest) -> (Int, String))?
    nonisolated(unsafe) static var requests: [(URLRequest, String)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&chunk, maxLength: chunk.count), count > 0 {
                body.append(contentsOf: chunk[..<count])
            }
            stream.close()
        }
        Self.requests.append((request, String(decoding: body, as: UTF8.self)))
        let (status, text) = Self.respond!(request)
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class CloudDictationMergerTests: XCTestCase {
    private let configuration = CloudDictationMerger.Configuration(
        names: ["Codex", "Claude Code"], context: "Work notes.",
        nameFixes: ["codecs": "Codex", "cloud code": "Claude Code"],
        keychainService: "unused-in-tests", waitSeconds: 0.3)

    private func resolve(local: String, _ service: StubCloudService) async -> CloudDictationMerger.Outcome {
        let merger = CloudDictationMerger(configuration: configuration, service: service)
        let task = merger.beginTranscription(audioURL: URL(fileURLWithPath: "/dev/null"))
        return await merger.resolve(local: local, cloud: task)
    }

    func testDisagreementUsesTheMergedText() async {
        let service = StubCloudService(
            transcript: .success("Ask Codex to use the acid."), merged: .success("Ask Codex to use the asset."))
        let outcome = await resolve(local: "Ask codecs to use the asset.", service)
        XCTAssertEqual(outcome.text, "Ask Codex to use the asset.")
        XCTAssertEqual(outcome.source, .merged)
    }

    func testMatchingWordsSkipTheMergeCall() async {
        let service = StubCloudService(transcript: .success("Open Codex, please."))
        let outcome = await resolve(local: "open codex please", service)
        XCTAssertEqual(outcome.text, "Open Codex, please.")
        XCTAssertEqual(outcome.source, .agreed)
        let mergeCount = await service.mergeCount
        XCTAssertEqual(mergeCount, 0)
    }

    func testSlowCloudFallsBackToLocalTextWithNameFixes() async {
        let service = StubCloudService(transcript: .success("late"), transcribeDelay: .seconds(30))
        let startedAt = ContinuousClock.now
        let outcome = await resolve(local: "Ask codecs and cloud code.", service)
        XCTAssertEqual(outcome.text, "Ask Codex and Claude Code.")
        XCTAssertEqual(outcome.source, .local)
        XCTAssertEqual(outcome.fallbackReason, "timeout")
        XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(5))
    }

    func testFailuresFallBackAndReportWhy() async {
        let cases: [(StubCloudService, String)] = [
            (StubCloudService(transcript: .failure(CloudDictationError.outOfCredit)), "out_of_credit"),
            (StubCloudService(transcript: .failure(URLError(.notConnectedToInternet))), "network"),
            (StubCloudService(transcript: .success("  ")), "cloud_empty"),
            (
                StubCloudService(transcript: .success("Ask Codex."), merged: .failure(CloudDictationError.http(500))),
                "http_500"
            ),
        ]
        for (service, reason) in cases {
            let outcome = await resolve(local: "Ask codecs.", service)
            XCTAssertEqual(outcome.text, "Ask Codex.")
            XCTAssertEqual(outcome.source, .local)
            XCTAssertEqual(outcome.fallbackReason, reason)
        }
    }

    func testAnAnswerInsteadOfAMergeIsRejected() async {
        let service = StubCloudService(
            transcript: .success("Write a haiku about Codex."),
            merged: .success("Silent lines of code / drifting through the winter night"))
        let outcome = await resolve(local: "Write a haiku about codecs.", service)
        XCTAssertEqual(outcome.text, "Write a haiku about Codex.")
        XCTAssertEqual(outcome.fallbackReason, "not_a_merge")
    }

    func testMergeCheckAllowsRespacingAndRejectsDroppedText() {
        XCTAssertTrue(
            CloudDictationMerger.isMerge(
                "It's RogueBlast.", of: "Its rogue blast", and: "It’s Rogue Blast."))
        XCTAssertFalse(
            CloudDictationMerger.isMerge(
                "Keep it.", of: "Keep it but rename the stamina cell art", and: "Keep it but rename the stamina art"))
    }

    func testConfigurationLoadsOnlyWhenPresent() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(CloudDictationMerger.Configuration.load(from: url))
        try JSONEncoder().encode(configuration).write(to: url)
        XCTAssertEqual(CloudDictationMerger.Configuration.load(from: url), configuration)
    }

    // MARK: - Requests

    private func makeService(respond: @escaping (URLRequest) -> (Int, String)) -> OpenAIDictationService {
        CloudURLProtocol.requests = []
        CloudURLProtocol.respond = respond
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [CloudURLProtocol.self]
        return OpenAIDictationService(
            configuration: configuration, session: URLSession(configuration: sessionConfiguration),
            apiKey: { "test-key" })
    }

    private func makeRecording() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        buffer.frameLength = 1_600
        for index in 0..<1_600 { buffer.floatChannelData![0][index] = index % 2 == 0 ? 0.5 : -2 }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    func testTranscriptionSendsSixteenBitAudioAndNamesToOpenAIOnly() async throws {
        let service = makeService { _ in (200, #"{"text":"Ask Codex."}"#) }
        let url = try makeRecording()
        defer { try? FileManager.default.removeItem(at: url) }
        let text = try await service.transcribe(audioURL: url)
        XCTAssertEqual(text, "Ask Codex.")
        let (request, body) = try XCTUnwrap(CloudURLProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertTrue(body.contains("gpt-transcribe"))
        XCTAssertTrue(body.contains("Claude Code"))

        let wav = try OpenAIDictationService.pcm16WAV(from: url)
        XCTAssertEqual(wav.count, 44 + 1_600 * 2)
        let converted = url.appendingPathExtension("pcm.wav")
        defer { try? FileManager.default.removeItem(at: converted) }
        try wav.write(to: converted)
        let file = try AVAudioFile(forReading: converted)
        XCTAssertEqual(file.length, 1_600)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.commonFormat, .pcmFormatInt16)
    }

    func testMergeReadsOnlyCompletedOutputText() async throws {
        let service = makeService { _ in
            (
                200,
                #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"Ask Codex."}]}]}"#
            )
        }
        let text = try await service.merge(local: "Ask codecs.", cloud: "Ask Codex.")
        XCTAssertEqual(text, "Ask Codex.")
        let (request, body) = try XCTUnwrap(CloudURLProtocol.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/responses")
        XCTAssertTrue(body.contains(#""store":false"#))

        let truncated = makeService { _ in (200, #"{"status":"incomplete","output":[]}"#) }
        do {
            _ = try await truncated.merge(local: "a", cloud: "b")
            XCTFail("An incomplete merge must not be used")
        } catch { XCTAssertEqual(error as? CloudDictationError, .unexpectedResponse) }
    }

    func testExhaustedCreditIsReportedSeparatelyFromRateLimits() async throws {
        for (body, expected) in [
            (#"{"error":{"code":"insufficient_quota"}}"#, CloudDictationError.outOfCredit),
            (#"{"error":{"code":"rate_limit_exceeded"}}"#, CloudDictationError.http(429)),
        ] {
            let service = makeService { _ in (429, body) }
            do {
                _ = try await service.merge(local: "a", cloud: "b")
                XCTFail("Expected an error")
            } catch { XCTAssertEqual(error as? CloudDictationError, expected) }
        }
    }

    // MARK: - Dictation

    private func makeDictation(_ service: StubCloudService, useOpenAI: Bool = true) async throws -> (
        DictationService, DictationRepository
    ) {
        let audio = MockAudioProcessor()
        let url = try makeRecording()
        await audio.configure(captureResult: url)
        let stt = MockSTTClient()
        await stt.configure(result: STTResult(text: "Ask codecs."))
        let repository = DictationRepository(dbQueue: try DatabaseManager().dbQueue)
        let dictation = DictationService(
            audioProcessor: audio, sttTranscriber: stt, dictationRepo: repository,
            shouldPreserveDiscardedDictations: { true },
            cloudMerger: CloudDictationMerger(configuration: configuration, service: service),
            shouldUseCloudMerge: { useOpenAI })
        return (dictation, repository)
    }

    func testDictationPastesTheMergeAndKeepsTheOnDeviceTranscript() async throws {
        let service = StubCloudService(transcript: .success("Ask the Codex."), merged: .success("Ask Codex."))
        let (dictation, repository) = try await makeDictation(service)
        try await dictation.startRecording()
        let result = try await dictation.stopRecording()
        XCTAssertEqual(result.dictation.cleanTranscript, "Ask Codex.")
        XCTAssertEqual(result.dictation.rawTranscript, "Ask codecs.")
        XCTAssertEqual(try repository.fetch(id: result.dictation.id)?.cleanTranscript, "Ask Codex.")
    }

    func testDictationStaysOnDeviceWhileTheToggleIsOff() async throws {
        let service = StubCloudService(transcript: .success("Ask Codex."), merged: .success("Ask Codex."))
        let (dictation, _) = try await makeDictation(service, useOpenAI: false)
        try await dictation.startRecording()
        let result = try await dictation.stopRecording()
        XCTAssertEqual(result.dictation.rawTranscript, "Ask codecs.")
        XCTAssertNotEqual(result.dictation.cleanTranscript, "Ask Codex.")
        let count = await service.transcribeCount
        XCTAssertEqual(count, 0)
    }

    func testDiscardedDictationIsNeverSent() async throws {
        let service = StubCloudService(transcript: .success("Ask Codex."), merged: .success("Ask Codex."))
        let (dictation, _) = try await makeDictation(service)
        try await dictation.startRecording()
        await dictation.cancelRecording(reason: nil)
        await dictation.confirmCancel()
        let count = await service.transcribeCount
        XCTAssertEqual(count, 0)
    }
}
