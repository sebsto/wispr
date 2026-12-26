//
//  ModelInfo.swift
//  wispr
//
//  Created by Kiro
//

import Foundation

/// The ASR engine that provides a model.
public nonisolated enum ModelProvider: String, Sendable, Equatable, Hashable, CaseIterable {
    case whisper = "OpenAI Whisper"
    case nvidiaParakeet = "NVIDIA Parakeet"
    case alibabaQwen = "Alibaba Qwen"
    case mistralVoxtral = "Mistral Voxtral"
}

/// Information about a transcription model
public nonisolated struct ModelInfo: Identifiable, Sendable, Equatable {
    public let id: String              // e.g. "tiny"
    public let displayName: String     // e.g. "Tiny"
    public let sizeDescription: String // e.g. "~75 MB"
    public let qualityDescription: String // e.g. "Fastest, lower accuracy"
    public let estimatedSize: Int64    // bytes, used for download progress
    public var status: ModelStatus

    /// The provider that owns this model, derived from the model ID.
    public var provider: ModelProvider {
        if id.hasPrefix("parakeet") { return .nvidiaParakeet }
        if id.hasPrefix("qwen3-asr") { return .alibabaQwen }
        if id.hasPrefix("voxtral") { return .mistralVoxtral }
        return .whisper
    }

    public init(id: String, displayName: String, sizeDescription: String, qualityDescription: String, estimatedSize: Int64, status: ModelStatus) {
        self.id = id
        self.displayName = displayName
        self.sizeDescription = sizeDescription
        self.qualityDescription = qualityDescription
        self.estimatedSize = estimatedSize
        self.status = status
    }

    // MARK: - Known Model IDs

    public enum KnownID {
        // Whisper
        public static let tiny = "tiny"
        public static let base = "base"
        public static let small = "small"
        public static let medium = "medium"
        public static let largeV3 = "large-v3"
        public static let largeV3Turbo = "large-v3-v20240930_turbo"
        // Parakeet
        public static let parakeetV3 = "parakeet-v3"
        public static let parakeetEou = "parakeet-eou-160ms"
        // Qwen3-ASR
        public static let qwen3ASR06B = "qwen3-asr-0.6b"
        public static let qwen3ASR17B = "qwen3-asr-1.7b"
        // Voxtral
        public static let voxtralRealtime4B = "voxtral-mini-4b-realtime"
    }

    // MARK: - Aliases

    /// Short names accepted wherever a model name is typed (e.g. `wispr-cli --model`).
    /// Each maps to the model ID used on disk and in settings.
    public static let aliases: [String: String] = [
        "turbo": KnownID.largeV3Turbo,
        "large-v3-turbo": KnownID.largeV3Turbo,
        "turbo-v3": KnownID.largeV3Turbo,
    ]

    /// Returns the model ID for `name`, ignoring case. A name that is not an
    /// alias is returned unchanged.
    public static func canonicalID(for name: String) -> String {
        aliases[name.lowercased()] ?? name
    }

    /// The aliases that point to `id`, sorted for stable output.
    public static func aliases(for id: String) -> [String] {
        aliases.filter { $0.value == id }.keys.sorted()
    }
}
