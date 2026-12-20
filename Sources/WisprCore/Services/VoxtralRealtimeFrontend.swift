//
//  VoxtralRealtimeFrontend.swift
//  wispr
//
//  Audio preparation and token decoding for Voxtral Mini 4B Realtime.
//  Plain Swift with no model dependency, so it can be unit tested on its own.
//  The numbers follow Mistral's reference pipeline (mistral_common / vLLM),
//  as ported to MLX by mlx-audio.
//

import Foundation

/// Turns 16 kHz mono samples into the windowed frames the model's mel
/// spectrogram is computed from, and holds the constants that tie audio
/// length to token positions.
nonisolated enum VoxtralRealtimeFrontend {

    /// Sample rate the model expects.
    static let sampleRate = 16_000
    /// STFT hop: one mel frame every 10 ms.
    static let hopLength = 160
    /// STFT window and FFT size.
    static let windowSize = 400
    /// Mel bands fed to the encoder.
    static let melBins = 128
    /// Frequency bins of a 400-point real FFT.
    static let frequencyBins = windowSize / 2 + 1
    /// Samples covered by one decoder position (80 ms).
    static let samplesPerToken = 1_280
    /// Silence positions placed before the audio.
    static let leftPadTokens = 32
    /// How many positions the text runs behind the audio. Six positions is
    /// 480 ms, the delay Mistral recommends.
    static let delayTokens = 6
    /// Silence positions placed after the audio so the delayed text can finish.
    static let rightPadTokens = delayTokens + 1 + 10
    /// Length of the fixed prompt: start token plus one pad per left-pad and
    /// delay position.
    static let promptTokenCount = 1 + leftPadTokens + delayTokens
    /// Fixed reference level for the log-mel clamp.
    static let globalLogMelMax: Float = 1.5

    // MARK: - Padding

    /// Surrounds `samples` with the silence the streaming format requires:
    /// `leftPadTokens` positions before, then enough after to reach a whole
    /// number of positions plus `rightPadTokens`.
    static func paddedForStreaming(_ samples: [Float]) -> [Float] {
        let alignment = (samplesPerToken - samples.count % samplesPerToken) % samplesPerToken
        let left = leftPadTokens * samplesPerToken
        let right = alignment + rightPadTokens * samplesPerToken
        var padded = [Float](repeating: 0, count: left + samples.count + right)
        padded.replaceSubrange(left..<(left + samples.count), with: samples)
        return padded
    }

    // MARK: - Framing

    /// Hann-windowed STFT frames of `samples`, row-major `[count, windowSize]`.
    ///
    /// Matches a centered STFT with reflect padding whose last frame is
    /// dropped. When the frame count is odd the first frame is dropped too,
    /// because the encoder halves the frame rate.
    static func windowedFrames(_ samples: [Float]) -> (values: [Float], count: Int) {
        let half = windowSize / 2
        guard samples.count > half else { return ([], 0) }

        // Reflect padding mirrors around the edge sample without repeating it.
        var padded = [Float](repeating: 0, count: samples.count + windowSize)
        for i in 0..<half {
            padded[i] = samples[half - i]
            padded[half + samples.count + i] = samples[samples.count - 2 - i]
        }
        padded.replaceSubrange(half..<(half + samples.count), with: samples)

        // 1 + (padded - window) / hop frames, minus the dropped last one.
        var count = (padded.count - windowSize) / hopLength
        var first = 0
        if count % 2 != 0 {
            first = 1
            count -= 1
        }
        guard count > 0 else { return ([], 0) }

        var values = [Float](repeating: 0, count: count * windowSize)
        for frame in 0..<count {
            let start = (frame + first) * hopLength
            let row = frame * windowSize
            for n in 0..<windowSize {
                values[row + n] = padded[start + n] * hannWindow[n]
            }
        }
        return (values, count)
    }

    /// Periodic Hann window.
    static let hannWindow: [Float] = (0..<windowSize).map { n in
        Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double(n) / Double(windowSize))))
    }

    // MARK: - Transform tables

    /// Cosine and sine tables of the 400-point real DFT, row-major
    /// `[windowSize, frequencyBins]`. Multiplying frames by each and summing
    /// the squares gives the power spectrum.
    static let dftTables: (cosine: [Float], sine: [Float]) = {
        var cosine = [Float](repeating: 0, count: windowSize * frequencyBins)
        var sine = [Float](repeating: 0, count: windowSize * frequencyBins)
        for n in 0..<windowSize {
            for k in 0..<frequencyBins {
                // Reduce n*k modulo the window first to keep the angle exact.
                let angle = 2.0 * Double.pi * Double((n * k) % windowSize) / Double(windowSize)
                cosine[n * frequencyBins + k] = Float(cos(angle))
                sine[n * frequencyBins + k] = Float(sin(angle))
            }
        }
        return (cosine, sine)
    }()

    /// Slaney-scale, Slaney-normalized mel filter bank from 0 to 8 kHz,
    /// row-major `[frequencyBins, melBins]`.
    static let melFilters: [Float] = {
        let maxFrequency = Double(sampleRate / 2)
        let frequencies = (0..<frequencyBins).map {
            maxFrequency * Double($0) / Double(frequencyBins - 1)
        }
        let lowMel = hertzToMel(0)
        let highMel = hertzToMel(maxFrequency)
        let points = (0..<(melBins + 2)).map {
            melToHertz(lowMel + (highMel - lowMel) * Double($0) / Double(melBins + 1))
        }

        var filters = [Float](repeating: 0, count: frequencyBins * melBins)
        for bin in 0..<frequencyBins {
            for mel in 0..<melBins {
                let rising = (frequencies[bin] - points[mel]) / (points[mel + 1] - points[mel])
                let falling = (points[mel + 2] - frequencies[bin]) / (points[mel + 2] - points[mel + 1])
                let area = 2.0 / (points[mel + 2] - points[mel])
                filters[bin * melBins + mel] = Float(max(0, min(rising, falling)) * area)
            }
        }
        return filters
    }()

    private static let melStep = 200.0 / 3.0
    private static let logRegionStart = 1_000.0
    private static let logStep = log(6.4) / 27.0

    private static func hertzToMel(_ hertz: Double) -> Double {
        hertz < logRegionStart
            ? hertz / melStep
            : logRegionStart / melStep + log(hertz / logRegionStart) / logStep
    }

    private static func melToHertz(_ mel: Double) -> Double {
        let logRegionMel = logRegionStart / melStep
        return mel < logRegionMel
            ? mel * melStep
            : logRegionStart * exp(logStep * (mel - logRegionMel))
    }
}

/// Decode-only reader for Mistral's Tekken vocabulary (`tekken.json`).
///
/// Token IDs below `specialTokenCount` are control tokens (start, end,
/// streaming pad, word boundary) and produce no text. Every other ID maps to
/// the raw UTF-8 bytes at `id - specialTokenCount`.
nonisolated struct VoxtralTekkenTokenizer: Sendable {

    /// Start-of-sequence token.
    static let startToken = 1
    /// End-of-sequence token.
    static let endToken = 2
    /// Placeholder the model reads and writes while no text is due.
    static let streamingPadToken = 32

    private let vocabulary: [Data]
    private let specialTokenCount: Int

    init(vocabulary: [Data], specialTokenCount: Int) {
        self.vocabulary = vocabulary
        self.specialTokenCount = specialTokenCount
    }

    /// Reads the vocabulary from a `tekken.json` file.
    init(tekkenURL: URL) throws {
        let file = try JSONDecoder().decode(TekkenFile.self, from: Data(contentsOf: tekkenURL))
        self.init(
            vocabulary: file.vocab.map { Data(base64Encoded: $0.tokenBytes) ?? Data() },
            specialTokenCount: file.config?.specialTokenCount ?? 1_000
        )
    }

    /// Joins the bytes of the text tokens in `tokens`. Control tokens and IDs
    /// outside the vocabulary are skipped. Bytes are joined before decoding
    /// because one character can span several tokens.
    func decode(_ tokens: [Int]) -> String {
        var bytes = Data()
        for token in tokens {
            let index = token - specialTokenCount
            guard index >= 0, index < vocabulary.count else { continue }
            bytes.append(vocabulary[index])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private struct TekkenFile: Decodable {
        struct Config: Decodable {
            let specialTokenCount: Int?

            enum CodingKeys: String, CodingKey {
                case specialTokenCount = "default_num_special_tokens"
            }
        }

        struct Entry: Decodable {
            let tokenBytes: String

            enum CodingKeys: String, CodingKey {
                case tokenBytes = "token_bytes"
            }
        }

        let config: Config?
        let vocab: [Entry]
    }
}
