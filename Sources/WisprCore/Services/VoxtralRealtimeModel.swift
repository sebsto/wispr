//
//  VoxtralRealtimeModel.swift
//  wispr
//
//  Voxtral Mini 4B Realtime (Mistral) running on MLX.
//
//  The model has two parts: a causal audio encoder that turns a mel
//  spectrogram into one embedding per 80 ms, and a 26-layer language model.
//  At every position the language model reads the audio embedding added to
//  the embedding of the token it produced last, and writes the next token.
//  The text runs a fixed delay behind the audio (480 ms here), so the output
//  has exactly one token per audio position and stops when the audio does.
//
//  The network is written as functions over the checkpoint's tensors, keyed
//  by their names in `model.safetensors`, in the layout mlx-audio publishes
//  (for example `mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit`).
//

import Foundation
import MLX

nonisolated enum VoxtralRealtimeError: Error, LocalizedError, Equatable {
    /// A file the model needs is not in its directory.
    case missingFile(String)
    /// The checkpoint lacks a tensor the network needs.
    case missingWeight(String)
    /// The checkpoint's settings are not ones this implementation handles.
    case unsupportedConfig(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let name):
            return "The Voxtral model is incomplete: \(name) is missing."
        case .missingWeight(let name):
            return "The Voxtral checkpoint has no tensor named \(name)."
        case .unsupportedConfig(let reason):
            return "Unsupported Voxtral checkpoint: \(reason)"
        }
    }
}

/// The parts of the checkpoint's `config.json` the network depends on.
nonisolated struct VoxtralRealtimeConfig: Decodable, Sendable {

    struct Decoder: Decodable, Sendable {
        let dim: Int
        let layerCount: Int
        let headDim: Int
        let headCount: Int
        let keyValueHeadCount: Int
        let normEps: Float
        let ropeTheta: Float
        let slidingWindow: Int

        enum CodingKeys: String, CodingKey {
            case dim
            case layerCount = "n_layers"
            case headDim = "head_dim"
            case headCount = "n_heads"
            case keyValueHeadCount = "n_kv_heads"
            case normEps = "norm_eps"
            case ropeTheta = "rope_theta"
            case slidingWindow = "sliding_window"
        }
    }

    struct Encoder: Decodable, Sendable {
        let dim: Int
        let layerCount: Int
        let headDim: Int
        let headCount: Int
        let normEps: Float
        let ropeTheta: Float
        let slidingWindow: Int
        let downsampleFactor: Int

        enum CodingKeys: String, CodingKey {
            case dim
            case layerCount = "n_layers"
            case headDim = "head_dim"
            case headCount = "n_heads"
            case normEps = "norm_eps"
            case ropeTheta = "rope_theta"
            case slidingWindow = "sliding_window"
            case downsampleFactor = "downsample_factor"
        }
    }

    struct Quantization: Decodable, Sendable {
        let groupSize: Int
        let bits: Int

        enum CodingKeys: String, CodingKey {
            case groupSize = "group_size"
            case bits
        }
    }

    let decoder: Decoder
    let encoder: Encoder
    let quantization: Quantization?

    enum CodingKeys: String, CodingKey {
        case decoder
        case encoder = "encoder_args"
        case quantization
    }
}

/// A loaded Voxtral Realtime checkpoint.
///
/// Not thread-safe: inference is synchronous and mutates nothing shared, but
/// MLX arrays must stay on one isolation domain, so the owner keeps the model
/// inside an actor.
nonisolated final class VoxtralRealtimeModel {

    private let config: VoxtralRealtimeConfig
    private let weights: [String: MLXArray]
    private let tokenizer: VoxtralTekkenTokenizer

    /// Per-layer scale the delay setting adds to the language model's
    /// feed-forward input. Fixed for a given delay, so computed once.
    private let delayScales: [MLXArray]

    private let melFilters: MLXArray
    private let dftCosine: MLXArray
    private let dftSine: MLXArray

    // MARK: - Loading

    /// Reads `config.json`, `tekken.json` and every `.safetensors` file in
    /// `directory`.
    init(directory: URL) throws {
        let fm = FileManager.default
        let configURL = directory.appendingPathComponent("config.json")
        let tekkenURL = directory.appendingPathComponent("tekken.json")
        guard fm.fileExists(atPath: configURL.path) else {
            throw VoxtralRealtimeError.missingFile("config.json")
        }
        guard fm.fileExists(atPath: tekkenURL.path) else {
            throw VoxtralRealtimeError.missingFile("tekken.json")
        }

        let config = try JSONDecoder().decode(
            VoxtralRealtimeConfig.self, from: Data(contentsOf: configURL))
        guard config.decoder.headCount % config.decoder.keyValueHeadCount == 0 else {
            throw VoxtralRealtimeError.unsupportedConfig(
                "n_heads must be a multiple of n_kv_heads")
        }
        guard config.encoder.downsampleFactor > 0, config.encoder.slidingWindow > 1 else {
            throw VoxtralRealtimeError.unsupportedConfig("invalid encoder settings")
        }

        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            throw VoxtralRealtimeError.missingFile("model.safetensors")
        }
        var weights: [String: MLXArray] = [:]
        for file in files {
            weights.merge(try loadArrays(url: file)) { _, new in new }
        }

        self.config = config
        self.weights = weights
        self.tokenizer = try VoxtralTekkenTokenizer(tekkenURL: tekkenURL)

        let tables = VoxtralRealtimeFrontend.dftTables
        let window = VoxtralRealtimeFrontend.windowSize
        let bins = VoxtralRealtimeFrontend.frequencyBins
        self.dftCosine = MLXArray(tables.cosine, [window, bins])
        self.dftSine = MLXArray(tables.sine, [window, bins])
        self.melFilters = MLXArray(
            VoxtralRealtimeFrontend.melFilters, [bins, VoxtralRealtimeFrontend.melBins])

        // The delay enters the network as a sinusoidal embedding passed
        // through a small per-layer MLP.
        let delay = Self.delayEmbedding(
            delayTokens: VoxtralRealtimeFrontend.delayTokens, dim: config.decoder.dim)
        var scales: [MLXArray] = []
        for layer in 0..<config.decoder.layerCount {
            let prefix = "decoder.layers.\(layer).ada_rms_norm_t_cond"
            let hidden = Self.gelu(
                try Self.linear("\(prefix).ada_down", delay, weights: weights, config: config))
            scales.append(
                try Self.linear("\(prefix).ada_up", hidden, weights: weights, config: config))
        }
        eval(scales)
        self.delayScales = scales

        try validateWeights()
    }

    /// Fails early, with the tensor's name, when the checkpoint does not have
    /// the layout this network reads.
    private func validateWeights() throws {
        var names = [
            "decoder.tok_embeddings.weight",
            "decoder.norm.weight",
            "encoder.conv_layers_0_conv.conv.weight",
            "encoder.conv_layers_1_conv.conv.weight",
            "encoder.transformer_norm.weight",
            "encoder.audio_language_projection_0.weight",
            "encoder.audio_language_projection_2.weight",
        ]
        for layer in 0..<config.encoder.layerCount {
            let prefix = "encoder.transformer_layers.\(layer)"
            names += ["attention.wq", "attention.wk", "attention.wv", "attention.wo",
                "attention_norm", "ffn_norm", "feed_forward_w1", "feed_forward_w2", "feed_forward_w3",
            ].map { "\(prefix).\($0).weight" }
        }
        for layer in 0..<config.decoder.layerCount {
            let prefix = "decoder.layers.\(layer)"
            names += ["attention.wq", "attention.wk", "attention.wv", "attention.wo",
                "attention_norm", "ffn_norm", "feed_forward_w1", "feed_forward_w2", "feed_forward_w3",
            ].map { "\(prefix).\($0).weight" }
        }
        for name in names where weights[name] == nil {
            throw VoxtralRealtimeError.missingWeight(name)
        }
    }

    // MARK: - Transcription

    /// Transcribes 16 kHz mono `samples`. The language is detected by the
    /// model; it has no input to force one.
    ///
    /// - Throws: `CancellationError` when the surrounding task is cancelled.
    func transcribe(_ samples: [Float]) throws -> String {
        defer { Memory.clearCache() }

        let audio = try encode(samples)
        let positions = audio.dim(0)
        let promptLength = VoxtralRealtimeFrontend.promptTokenCount
        guard positions >= promptLength else { return "" }

        let embeddings = try tensor("decoder.tok_embeddings.weight")
        var caches = [KeyValueCache](
            repeating: KeyValueCache(window: config.decoder.slidingWindow),
            count: config.decoder.layerCount)

        // Prompt: start token, then one pad per silent or delayed position.
        var prompt = [Int32](
            repeating: Int32(VoxtralTekkenTokenizer.streamingPadToken), count: promptLength)
        prompt[0] = Int32(VoxtralTekkenTokenizer.startToken)
        let promptInput = audio[0..<promptLength] + take(embeddings, MLXArray(prompt), axis: 0)
        var hidden = try decode(promptInput, position: 0, caches: &caches)
        var next = nextToken(hidden[promptLength - 1], embeddings: embeddings)

        var generated: [Int] = []
        generated.reserveCapacity(positions - promptLength + 1)
        for position in promptLength..<positions {
            try Task.checkCancellation()
            let token = next.item(Int.self)
            if token == VoxtralTekkenTokenizer.endToken { return tokenizer.decode(generated) }
            generated.append(token)

            let input = audio[position] + embeddings[token]
            hidden = try decode(
                input.reshaped(1, config.decoder.dim), position: position, caches: &caches)
            next = nextToken(hidden[0], embeddings: embeddings)
        }
        let last = next.item(Int.self)
        if last != VoxtralTekkenTokenizer.endToken { generated.append(last) }
        return tokenizer.decode(generated)
    }

    /// Greedy choice of the next token. The output layer shares its weights
    /// with the token embeddings.
    private func nextToken(_ hidden: MLXArray, embeddings: MLXArray) -> MLXArray {
        // Match the embeddings' precision. Otherwise the whole vocabulary
        // matrix (131072 x 3072) is converted to float32 on every token.
        let token = argMax(matmul(hidden.asType(embeddings.dtype), embeddings.T), axis: -1)
        asyncEval(token)
        return token
    }

    // MARK: - Audio encoder

    /// Runs the encoder and adapter: `[positions, decoder.dim]`, one row per
    /// 80 ms of padded audio.
    private func encode(_ samples: [Float]) throws -> MLXArray {
        let encoder = config.encoder
        let padded = VoxtralRealtimeFrontend.paddedForStreaming(samples)
        let frames = VoxtralRealtimeFrontend.windowedFrames(padded)
        guard frames.count > 0 else { return MLXArray.zeros([0, config.decoder.dim]) }

        // Log-mel spectrogram, `[frames, melBins]`.
        let windowed = MLXArray(frames.values, [frames.count, VoxtralRealtimeFrontend.windowSize])
        let real = matmul(windowed, dftCosine)
        let imaginary = matmul(windowed, dftSine)
        let power = real * real + imaginary * imaginary
        var mel = log10(maximum(matmul(power, melFilters), MLXArray(Float(1e-10))))
        mel = maximum(mel, MLXArray(VoxtralRealtimeFrontend.globalLogMelMax - 8.0))
        mel = (mel + 4.0) / 4.0

        // Two causal convolutions; the second halves the frame rate.
        var x = mel.reshaped(1, frames.count, VoxtralRealtimeFrontend.melBins)
        x = Self.gelu(try causalConvolution("encoder.conv_layers_0_conv.conv", x, stride: 1))
        x = Self.gelu(try causalConvolution("encoder.conv_layers_1_conv.conv", x, stride: 2))
        var length = x.dim(1)
        x = x.reshaped(length, encoder.dim)

        // Drop leading frames so the count divides by the downsample factor.
        let extra = length % encoder.downsampleFactor
        if extra > 0 {
            x = x[extra...]
            length -= extra
        }
        guard length > 0 else { return MLXArray.zeros([0, config.decoder.dim]) }

        // Transformer layers, one sliding window of frames at a time so
        // attention never spans more than `slidingWindow` frames.
        var caches = [KeyValueCache](
            repeating: KeyValueCache(window: encoder.slidingWindow), count: encoder.layerCount)
        var encoded: [MLXArray] = []
        var start = 0
        while start < length {
            try Task.checkCancellation()
            let end = min(start + encoder.slidingWindow, length)
            var chunk = x[start..<end]
            let mask = Self.slidingCausalMask(
                new: end - start, past: caches[0].retainedCount, window: encoder.slidingWindow)
            for layer in 0..<encoder.layerCount {
                chunk = try encoderLayer(
                    layer, chunk, position: start, mask: mask, cache: &caches[layer])
            }
            chunk = rmsNorm(
                chunk, weight: try tensor("encoder.transformer_norm.weight"), eps: encoder.normEps)
            eval(chunk)
            encoded.append(chunk)
            start = end
        }

        // Stack `downsampleFactor` frames per position and project them into
        // the language model's embedding space.
        let stacked = concatenated(encoded, axis: 0)
            .reshaped(length / encoder.downsampleFactor, encoder.dim * encoder.downsampleFactor)
        let projected = try linear(
            "encoder.audio_language_projection_2",
            Self.gelu(try linear("encoder.audio_language_projection_0", stacked)))
        eval(projected)
        return projected
    }

    /// Convolution with kernel 3 that pads on the left only, so an output
    /// frame never depends on later input. `x` is `[1, frames, channels]`.
    private func causalConvolution(_ name: String, _ x: MLXArray, stride: Int) throws -> MLXArray {
        let weight = try tensor("\(name).weight")
        let leftPadding = weight.dim(1) - stride
        let input = leftPadding > 0
            ? concatenated([MLXArray.zeros([1, leftPadding, x.dim(2)], dtype: x.dtype), x], axis: 1)
            : x
        var output = conv1d(input, weight, stride: stride)
        if let bias = weights["\(name).bias"] { output = output + bias }
        return output
    }

    private func encoderLayer(
        _ layer: Int, _ x: MLXArray, position: Int, mask: MLXArray?, cache: inout KeyValueCache
    ) throws -> MLXArray {
        let encoder = config.encoder
        let prefix = "encoder.transformer_layers.\(layer)"

        var hidden = rmsNorm(
            x, weight: try tensor("\(prefix).attention_norm.weight"), eps: encoder.normEps)
        hidden = try attention(
            "\(prefix).attention", hidden, position: position, mask: mask, cache: &cache,
            headCount: encoder.headCount, keyValueHeadCount: encoder.headCount,
            headDim: encoder.headDim, ropeTheta: encoder.ropeTheta)
        let attended = x + hidden

        hidden = rmsNorm(
            attended, weight: try tensor("\(prefix).ffn_norm.weight"), eps: encoder.normEps)
        return attended + (try feedForward(prefix, hidden))
    }

    // MARK: - Language model

    /// Runs the language model over `x` (`[tokens, dim]`), whose first row
    /// sits at absolute `position`. Returns the normalized hidden states.
    private func decode(
        _ x: MLXArray, position: Int, caches: inout [KeyValueCache]
    ) throws -> MLXArray {
        let decoder = config.decoder
        let count = x.dim(0)
        // A single token attends to everything the cache still holds.
        let mask = count > 1
            ? Self.slidingCausalMask(
                new: count, past: caches[0].retainedCount, window: decoder.slidingWindow)
            : nil

        var x = x
        for layer in 0..<decoder.layerCount {
            let prefix = "decoder.layers.\(layer)"
            var hidden = rmsNorm(
                x, weight: try tensor("\(prefix).attention_norm.weight"), eps: decoder.normEps)
            hidden = try attention(
                "\(prefix).attention", hidden, position: position, mask: mask,
                cache: &caches[layer],
                headCount: decoder.headCount, keyValueHeadCount: decoder.keyValueHeadCount,
                headDim: decoder.headDim, ropeTheta: decoder.ropeTheta)
            x = x + hidden

            hidden = rmsNorm(
                x, weight: try tensor("\(prefix).ffn_norm.weight"), eps: decoder.normEps)
            hidden = hidden * (1.0 + delayScales[layer])
            x = x + (try feedForward(prefix, hidden))
        }
        return rmsNorm(x, weight: try tensor("decoder.norm.weight"), eps: decoder.normEps)
    }

    // MARK: - Shared blocks

    /// Self-attention with rotary positions and a sliding key/value cache.
    ///
    /// When there are fewer key/value heads than query heads, each key/value
    /// head serves a group of consecutive query heads. The group is folded
    /// into the sequence axis so the keys are never copied.
    private func attention(
        _ name: String, _ x: MLXArray, position: Int, mask: MLXArray?,
        cache: inout KeyValueCache,
        headCount: Int, keyValueHeadCount: Int, headDim: Int, ropeTheta: Float
    ) throws -> MLXArray {
        let count = x.dim(0)
        let group = headCount / keyValueHeadCount

        var queries = try linear("\(name).wq", x)
            .reshaped(1, count, headCount, headDim).transposed(0, 2, 1, 3)
        var keys = try linear("\(name).wk", x)
            .reshaped(1, count, keyValueHeadCount, headDim).transposed(0, 2, 1, 3)
        let values = try linear("\(name).wv", x)
            .reshaped(1, count, keyValueHeadCount, headDim).transposed(0, 2, 1, 3)

        queries = RoPE(
            queries, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0,
            offset: position)
        keys = RoPE(
            keys, dimensions: headDim, traditional: true, base: ropeTheta, scale: 1.0,
            offset: position)

        let (allKeys, allValues) = cache.append(keys: keys, values: values)

        var groupedMask = mask
        if group > 1 {
            queries = queries.reshaped(1, keyValueHeadCount, group * count, headDim)
            if let mask {
                groupedMask = concatenated([MLXArray](repeating: mask, count: group), axis: 0)
            }
        }

        var output = scaledDotProductAttention(
            queries: queries, keys: allKeys, values: allValues,
            scale: 1.0 / Float(headDim).squareRoot(), mask: groupedMask)
        output = output
            .reshaped(1, headCount, count, headDim)
            .transposed(0, 2, 1, 3)
            .reshaped(count, headCount * headDim)
        return try linear("\(name).wo", output)
    }

    /// SwiGLU feed-forward block.
    private func feedForward(_ prefix: String, _ x: MLXArray) throws -> MLXArray {
        let gate = Self.silu(try linear("\(prefix).feed_forward_w1", x))
        let up = try linear("\(prefix).feed_forward_w3", x)
        return try linear("\(prefix).feed_forward_w2", gate * up)
    }

    private func tensor(_ name: String) throws -> MLXArray {
        guard let array = weights[name] else { throw VoxtralRealtimeError.missingWeight(name) }
        return array
    }

    private func linear(_ name: String, _ x: MLXArray) throws -> MLXArray {
        try Self.linear(name, x, weights: weights, config: config)
    }

    /// `x` times the transposed weight, plus the bias when the layer has one.
    /// A layer is quantized when the checkpoint stores `scales` next to its
    /// weight, which lets one checkpoint mix quantized and full-precision layers.
    private static func linear(
        _ name: String, _ x: MLXArray, weights: [String: MLXArray], config: VoxtralRealtimeConfig
    ) throws -> MLXArray {
        guard let weight = weights["\(name).weight"] else {
            throw VoxtralRealtimeError.missingWeight("\(name).weight")
        }
        var output: MLXArray
        if let scales = weights["\(name).scales"] {
            guard let quantization = config.quantization else {
                throw VoxtralRealtimeError.unsupportedConfig(
                    "\(name) is quantized but config.json has no quantization settings")
            }
            output = quantizedMM(
                x, weight, scales: scales, biases: weights["\(name).biases"], transpose: true,
                groupSize: quantization.groupSize, bits: quantization.bits)
        } else {
            output = matmul(x, weight.T)
        }
        if let bias = weights["\(name).bias"] { output = output + bias }
        return output
    }

    private static func gelu(_ x: MLXArray) -> MLXArray {
        x * (1.0 + erf(x / Float(2).squareRoot())) / 2.0
    }

    private static func silu(_ x: MLXArray) -> MLXArray {
        x * sigmoid(x)
    }

    /// Sinusoidal embedding of the delay, `[dim]`: cosines then sines.
    private static func delayEmbedding(delayTokens: Int, dim: Int) -> MLXArray {
        let half = dim / 2
        var values = [Float](repeating: 0, count: half * 2)
        for i in 0..<half {
            let angle = Double(delayTokens) * exp(-log(10_000.0) * Double(i) / Double(half))
            values[i] = Float(cos(angle))
            values[half + i] = Float(sin(angle))
        }
        return MLXArray(values, [half * 2])
    }

    /// Additive attention mask of shape `[new, past + new]`. A token may
    /// attend to itself and earlier tokens, at most `window` in total.
    static func slidingCausalMask(new: Int, past: Int, window: Int) -> MLXArray {
        let columns = past + new
        var values = [Float](repeating: -Float.infinity, count: new * columns)
        for row in 0..<new {
            let position = past + row
            let first = max(0, position - window + 1)
            for column in first...position {
                values[row * columns + column] = 0
            }
        }
        return MLXArray(values, [new, columns])
    }
}

/// Keys and values of one attention layer for the tokens still in reach.
///
/// Before new tokens are added, the stored ones are cut to `window - 1`, so
/// the first new token still sees a full window.
///
/// Storage grows in blocks of `growthStep` tokens and new entries are written
/// into it. Growing by one token per step instead would allocate a buffer of
/// a new size for every layer on every token, which MLX cannot reuse and
/// which more than doubles the time per token on long audio.
nonisolated private struct KeyValueCache {
    private static let growthStep = 256

    let window: Int
    private var keys: MLXArray?
    private var values: MLXArray?
    /// Tokens stored at the front of `keys` and `values`.
    private var count = 0

    init(window: Int) {
        self.window = window
    }

    /// How many stored tokens the next `append` will keep.
    var retainedCount: Int {
        min(count, window - 1)
    }

    /// Adds `[1, heads, tokens, headDim]` keys and values and returns
    /// everything now in reach, oldest first.
    mutating func append(keys newKeys: MLXArray, values newValues: MLXArray) -> (MLXArray, MLXArray) {
        let added = newKeys.dim(2)
        let kept = retainedCount
        let total = kept + added

        if let oldKeys = keys, let oldValues = values, kept == count, total <= oldKeys.dim(2) {
            // Room left and nothing to drop: write into the existing block.
            oldKeys[0..., 0..., count..<total] = newKeys
            oldValues[0..., 0..., count..<total] = newValues
        } else {
            // First use, block full, or old tokens leaving the window:
            // lay the kept tokens and the new ones out in a fresh block.
            let capacity = (total + Self.growthStep - 1) / Self.growthStep * Self.growthStep
            keys = Self.block(
                kept: keys.map { $0[0..., 0..., (count - kept)..<count] }, new: newKeys,
                capacity: capacity)
            values = Self.block(
                kept: values.map { $0[0..., 0..., (count - kept)..<count] }, new: newValues,
                capacity: capacity)
        }
        count = total

        guard let keys, let values else { return (newKeys, newValues) }
        return (keys[0..., 0..., 0..<total], values[0..., 0..., 0..<total])
    }

    private static func block(kept: MLXArray?, new: MLXArray, capacity: Int) -> MLXArray {
        var parts: [MLXArray] = []
        var used = new.dim(2)
        if let kept, kept.dim(2) > 0 {
            parts.append(kept)
            used += kept.dim(2)
        }
        parts.append(new)
        if capacity > used {
            parts.append(
                MLXArray.zeros([new.dim(0), new.dim(1), capacity - used, new.dim(3)], dtype: new.dtype))
        }
        return concatenated(parts, axis: 2)
    }
}
