//
//  VoxtralRealtimeServiceTests.swift
//  wisprTests
//
//  Unit tests for the Voxtral Realtime engine's catalog, audio preparation
//  and token decoding. No model files or network are needed.
//

import Testing
import Foundation
@testable import WisprCore

@Suite("VoxtralRealtimeService")
struct VoxtralRealtimeServiceTests {

    // MARK: - Catalog

    @Test("catalog lists the realtime model under the Voxtral provider")
    func catalog() async {
        let models = await VoxtralRealtimeService().availableModels()
        #expect(models.map(\.id) == [ModelInfo.KnownID.voxtralRealtime4B])
        #expect(models.allSatisfy { $0.provider == .mistralVoxtral })
        #expect(models.allSatisfy { $0.estimatedSize > 0 })
    }

    @Test("a model that is not on disk reports notDownloaded and refuses to load")
    func missingModel() async {
        let service = VoxtralRealtimeService()
        // Skip on a machine that really has the model downloaded.
        guard VoxtralRealtimeService.downloadedModels().isEmpty else { return }
        #expect(await service.modelStatus(ModelInfo.KnownID.voxtralRealtime4B) == .notDownloaded)
        await #expect(throws: WisprError.self) {
            try await service.loadModel(ModelInfo.KnownID.voxtralRealtime4B)
        }
        #expect(await service.activeModel() == nil)
    }

    @Test("an unknown model id fails to load")
    func unknownModel() async {
        let service = VoxtralRealtimeService()
        await #expect(throws: WisprError.self) {
            try await service.loadModel("voxtral-does-not-exist")
        }
    }

    @Test("transcribing without a loaded model throws")
    func transcribeWithoutModel() async {
        let service = VoxtralRealtimeService()
        await #expect(throws: WisprError.self) {
            _ = try await service.transcribe([Float](repeating: 0, count: 16_000), language: .autoDetect)
        }
    }

    @Test("model directory mirrors the Hub layout under the Voxtral root")
    func modelPath() {
        let url = ModelPaths.voxtralRealtime(repoId: "mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit")
        #expect(url.path.hasSuffix(
            "/models/voxtral-realtime/models/mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit"))
    }

    // MARK: - Padding

    @Test("streaming padding adds left silence and ends on a whole position")
    func padding() {
        let perToken = VoxtralRealtimeFrontend.samplesPerToken
        let left = VoxtralRealtimeFrontend.leftPadTokens * perToken
        let samples = [Float](repeating: 0.5, count: 2 * perToken + 100)
        let padded = VoxtralRealtimeFrontend.paddedForStreaming(samples)

        #expect(padded.count % perToken == 0)
        // 100 extra samples round up to a third position, then the right pad.
        #expect(padded.count == left + (3 + VoxtralRealtimeFrontend.rightPadTokens) * perToken)
        #expect(padded[..<left].allSatisfy { $0 == 0 })
        #expect(Array(padded[left..<(left + samples.count)]) == samples)
        #expect(padded[(left + samples.count)...].allSatisfy { $0 == 0 })
    }

    @Test("prompt covers the start token, the left pad and the delay")
    func promptLength() {
        #expect(VoxtralRealtimeFrontend.promptTokenCount == 39)
    }

    // MARK: - Framing

    @Test("framing yields one frame per hop and an even count")
    func frameCount() {
        let samples = [Float](repeating: 0.1, count: 16_000)
        let frames = VoxtralRealtimeFrontend.windowedFrames(samples)
        #expect(frames.count == 100)
        #expect(frames.values.count == 100 * VoxtralRealtimeFrontend.windowSize)

        // 161 hops would give an odd count; the first frame is dropped.
        let odd = VoxtralRealtimeFrontend.windowedFrames(
            [Float](repeating: 0.1, count: 161 * VoxtralRealtimeFrontend.hopLength))
        #expect(odd.count == 160)
    }

    @Test("framing returns nothing for audio shorter than half a window")
    func framesTooShort() {
        #expect(VoxtralRealtimeFrontend.windowedFrames([Float](repeating: 0.1, count: 100)).count == 0)
        #expect(VoxtralRealtimeFrontend.windowedFrames([]).count == 0)
    }

    @Test("a frame is the padded signal times the Hann window")
    func frameValues() {
        let samples = [Float](repeating: 1, count: 3_200)
        let frames = VoxtralRealtimeFrontend.windowedFrames(samples)
        let window = VoxtralRealtimeFrontend.windowSize
        // A constant signal stays constant under reflect padding.
        let third = Array(frames.values[(2 * window)..<(3 * window)])
        #expect(third == VoxtralRealtimeFrontend.hannWindow)
        #expect(VoxtralRealtimeFrontend.hannWindow[0] == 0)
        #expect(abs(VoxtralRealtimeFrontend.hannWindow[window / 2] - 1) < 1e-6)
    }

    // MARK: - Transform tables

    @Test("mel filters cover 128 bands, are non-negative and reach 8 kHz")
    func melFilters() {
        let bins = VoxtralRealtimeFrontend.frequencyBins
        let mels = VoxtralRealtimeFrontend.melBins
        let filters = VoxtralRealtimeFrontend.melFilters
        #expect(filters.count == bins * mels)
        #expect(filters.allSatisfy { $0 >= 0 })
        for mel in 0..<mels {
            let band = (0..<bins).map { filters[$0 * mels + mel] }
            #expect(band.contains { $0 > 0 })
        }
        // The 0 Hz bin sits on the first band's lower edge, so it has no weight.
        #expect(filters[0..<mels].allSatisfy { $0 == 0 })
    }

    @Test("DFT tables start at cos 1, sin 0 and alternate at the Nyquist bin")
    func dftTables() {
        let bins = VoxtralRealtimeFrontend.frequencyBins
        let tables = VoxtralRealtimeFrontend.dftTables
        #expect(tables.cosine.count == VoxtralRealtimeFrontend.windowSize * bins)
        #expect(tables.cosine[0..<bins].allSatisfy { $0 == 1 })
        #expect(tables.sine[0..<bins].allSatisfy { $0 == 0 })
        // Sample 1 at the last bin: cos(pi) = -1.
        #expect(abs(tables.cosine[bins + bins - 1] + 1) < 1e-6)
    }

    // MARK: - Tokenizer

    @Test("decoding skips control tokens and joins bytes across tokens")
    func decoding() {
        // "é" is two UTF-8 bytes, split here over two tokens.
        let tokenizer = VoxtralTekkenTokenizer(
            vocabulary: [Data("Hi".utf8), Data([0xC3]), Data([0xA9]), Data(" there".utf8)],
            specialTokenCount: 1_000
        )
        let tokens = [
            VoxtralTekkenTokenizer.startToken, VoxtralTekkenTokenizer.streamingPadToken,
            1_000, 33, 1_001, 1_002, 1_003, VoxtralTekkenTokenizer.endToken,
        ]
        #expect(tokenizer.decode(tokens) == "Hié there")
        #expect(tokenizer.decode([]) == "")
        // IDs past the vocabulary are ignored.
        #expect(tokenizer.decode([1_000, 9_999]) == "Hi")
    }

    @Test("tokenizer reads the vocabulary from a tekken.json file")
    func tekkenFile() throws {
        let json = """
            {"config": {"default_num_special_tokens": 10},
             "vocab": [{"rank": 0, "token_bytes": "SGVsbG8=", "token_str": "Hello"},
                       {"rank": 1, "token_bytes": "IHdvcmxk", "token_str": " world"}]}
            """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tekken-\(UUID().uuidString).json")
        try Data(json.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let tokenizer = try VoxtralTekkenTokenizer(tekkenURL: url)
        #expect(tokenizer.decode([1, 10, 11]) == "Hello world")
    }

    // MARK: - Chunking

    @Test("long audio is split into windows no longer than the limit")
    func chunking() {
        let rate = VoxtralRealtimeService.sampleRate
        let limit = VoxtralRealtimeService.maxChunkSamples
        let samples = [Float](repeating: 0.1, count: 70 * rate)
        let ranges = TranscriptionAudio.chunkRanges(
            for: samples, maxChunkSamples: limit, sampleRate: rate)
        #expect(ranges.count == 3)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == samples.count)
        #expect(ranges.allSatisfy { $0.count <= limit })
        #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
    }
}
