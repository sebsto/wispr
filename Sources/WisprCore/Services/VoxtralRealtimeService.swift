//
//  VoxtralRealtimeService.swift
//  wispr
//
//  Actor encapsulating the Voxtral Mini 4B Realtime model lifecycle and batch
//  transcription. The model runs on MLX through `VoxtralRealtimeModel`.
//  Conforms to TranscriptionEngine so it can be used interchangeably with
//  WhisperService, ParakeetService and Qwen3ASRService.
//

import AudioCommon
import Foundation
import MLX
import os

/// Owns a loaded model and runs its blocking inference.
///
/// Inference is synchronous and takes about half the audio's duration. It
/// lives on this actor, not on `VoxtralRealtimeService`, so the service keeps
/// answering status and delete requests while a transcription runs.
private actor VoxtralRealtimeRunner {
    private var model: VoxtralRealtimeModel?

    /// Caps MLX's pool of freed GPU buffers at 512 MB, the same process-wide
    /// limit the Qwen3-ASR engine sets. Applied once, on first use.
    private static let applyBufferCacheLimit: Void = {
        Memory.cacheLimit = 512 * 1024 * 1024
    }()

    /// Reads the checkpoint in `directory`. Runs on this actor, so the
    /// caller is not blocked while the weights are mapped.
    init(directory: URL) async throws {
        self.model = try VoxtralRealtimeModel(directory: directory)
        Self.applyBufferCacheLimit
    }

    func transcribe(_ samples: [Float]) throws -> String {
        // Unloading drops the weights, so inference after it is invalid.
        guard let model else { throw WisprError.modelNotDownloaded }
        return try model.transcribe(samples)
    }

    /// Frees the weights and the MLX buffer cache.
    func unload() {
        guard model != nil else { return }
        model = nil
        Memory.clearCache()
    }
}

public actor VoxtralRealtimeService {

    // MARK: - Catalog

    /// Static description of one Voxtral Realtime variant.
    nonisolated struct Variant: Sendable {
        let info: ModelInfo
        /// Hugging Face repository holding the MLX weights.
        let repoId: String
    }

    nonisolated static let variants: [Variant] = [
        Variant(
            info: ModelInfo(
                id: ModelInfo.KnownID.voxtralRealtime4B,
                displayName: "Voxtral Mini 4B Realtime",
                sizeDescription: "~3.1 GB",
                qualityDescription: "Accurate, multilingual (13 languages). Large, and slower to transcribe",
                estimatedSize: 3149 * 1000 * 1000,
                status: .notDownloaded
            ),
            repoId: "mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit"
        )
    ]

    nonisolated static func variant(for modelId: String) -> Variant? {
        variants.first { $0.info.id == modelId }
    }

    /// Files a variant needs on disk, besides the weights' index.
    nonisolated static let requiredFiles = ["config.json", "tekken.json", "model.safetensors"]

    // MARK: - Audio constants

    /// Sample rate Voxtral expects.
    nonisolated static let sampleRate = VoxtralRealtimeFrontend.sampleRate

    /// Longest window sent to the model in one call (30 s). The model can
    /// follow longer audio, but its memory grows with the window and progress
    /// is only reported between windows.
    nonisolated static let maxChunkSamples = 30 * sampleRate

    // MARK: - State

    private var runner: VoxtralRealtimeRunner?
    private var activeModelName: String?
    private var downloadTasks: [String: Task<Void, Never>] = [:]

    public init() {}

    // MARK: - Helpers

    /// True when the weights, config and vocabulary for `variant` are on disk.
    nonisolated static func filesExist(for variant: Variant) -> Bool {
        let dir = ModelPaths.voxtralRealtime(repoId: variant.repoId)
        return requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    /// Model IDs whose files are complete on disk, with their directories.
    /// Used by the CLI, which reads models the GUI app downloaded.
    public nonisolated static func downloadedModels() -> [(id: String, directory: URL)] {
        variants.filter(filesExist(for:)).map {
            (id: $0.info.id, directory: ModelPaths.voxtralRealtime(repoId: $0.repoId))
        }
    }

    /// Makes `newRunner` the active model and frees the one it replaces.
    private func activate(_ newRunner: VoxtralRealtimeRunner, name: String) async {
        let old = runner
        runner = newRunner
        activeModelName = name
        await old?.unload()
    }

    private func unload() async {
        let old = runner
        runner = nil
        // Cleared before the await so a load that starts meanwhile keeps its name.
        activeModelName = nil
        await old?.unload()
        Log.whisperService.debug("VoxtralRealtimeService: model unloaded")
    }
}

// MARK: - TranscriptionEngine Conformance

extension VoxtralRealtimeService: TranscriptionEngine {

    public func availableModels() async -> [ModelInfo] {
        Self.variants.map(\.info)
    }

    public func downloadModel(_ model: ModelInfo) async -> AsyncThrowingStream<DownloadProgress, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: DownloadProgress.self)

        guard let variant = Self.variant(for: model.id) else {
            continuation.finish(throwing: WisprError.modelDownloadFailed("Unknown model \(model.id)"))
            return stream
        }
        // A cancelled download may still be winding down; wait for it so a
        // restart does not fail as "already downloading".
        if let existing = downloadTasks[model.id], existing.isCancelled {
            await existing.value
        }
        guard downloadTasks[model.id] == nil else {
            continuation.finish(throwing: WisprError.modelDownloadFailed("Model \(model.displayName) is already being downloaded"))
            return stream
        }

        let estimatedSize = model.estimatedSize
        let directory = ModelPaths.voxtralRealtime(repoId: variant.repoId)

        let task = Task {
            defer { self.downloadTasks.removeValue(forKey: model.id) }
            do {
                let reportDownload: @Sendable (Double) -> Void = { fraction in
                    continuation.yield(DownloadProgress(
                        phase: .downloading,
                        fractionCompleted: fraction,
                        bytesDownloaded: Int64(Double(estimatedSize) * fraction),
                        totalBytes: estimatedSize
                    ))
                }
                reportDownload(0)

                // The vocabulary is not a weight file, so it is requested by name.
                try await HuggingFaceDownloader.downloadWeights(
                    modelId: variant.repoId,
                    to: directory,
                    additionalFiles: ["tekken.json"],
                    progressHandler: reportDownload
                )
                try Task.checkCancellation()
                guard Self.filesExist(for: variant) else {
                    throw WisprError.modelDownloadFailed("\(model.displayName) is incomplete after download")
                }

                // A download only activates the model when nothing else is
                // active; otherwise the files stay on disk for a later switch.
                if self.runner == nil {
                    continuation.yield(DownloadProgress(
                        phase: .loadingModel, fractionCompleted: 1.0, bytesDownloaded: estimatedSize, totalBytes: estimatedSize
                    ))
                    let loaded = try await VoxtralRealtimeRunner(directory: directory)
                    // A cancelled download must not activate its model.
                    try Task.checkCancellation()
                    if self.runner == nil {
                        self.runner = loaded
                        self.activeModelName = model.id
                    } else {
                        await loaded.unload()
                    }
                }

                continuation.yield(DownloadProgress(
                    phase: .warmingUp, fractionCompleted: 1.0, bytesDownloaded: estimatedSize, totalBytes: estimatedSize
                ))
                continuation.finish()
            } catch is CancellationError {
                continuation.finish(throwing: WisprError.modelDownloadFailed("Download of \(model.displayName) was cancelled"))
            } catch {
                continuation.finish(throwing: WisprError.modelDownloadFailed("Failed to download \(model.displayName): \(error.localizedDescription)"))
            }
        }
        downloadTasks[model.id] = task
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    public func deleteModel(_ modelName: String) async throws {
        // Wait for a cancelled download to stop writing before removing its files.
        if let task = downloadTasks.removeValue(forKey: modelName) {
            task.cancel()
            await task.value
        }

        guard let variant = Self.variant(for: modelName) else { return }
        if activeModelName == modelName { await unload() }

        let dir = ModelPaths.voxtralRealtime(repoId: variant.repoId)
        if FileManager.default.fileExists(atPath: dir.path) {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                throw WisprError.modelDeletionFailed("Failed to delete \(variant.info.displayName): \(error.localizedDescription)")
            }
        }
        Log.whisperService.debug("VoxtralRealtimeService: model \(modelName) deleted")
    }

    public func loadModel(_ modelName: String) async throws {
        guard let variant = Self.variant(for: modelName) else {
            throw WisprError.modelLoadFailed("Unknown model \(modelName)")
        }
        guard activeModelName != modelName || runner == nil else { return }
        guard Self.filesExist(for: variant) else { throw WisprError.modelNotDownloaded }

        do {
            let loaded = try await VoxtralRealtimeRunner(
                directory: ModelPaths.voxtralRealtime(repoId: variant.repoId))
            // A cancelled load must not replace the current model.
            try Task.checkCancellation()
            await activate(loaded, name: modelName)
            Log.whisperService.debug("VoxtralRealtimeService: loaded \(modelName)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WisprError.modelLoadFailed("Failed to load \(variant.info.displayName): \(error.localizedDescription)")
        }
    }

    public func switchModel(to modelName: String) async throws {
        guard activeModelName != modelName || runner == nil else { return }
        await unload()
        try await loadModel(modelName)
    }

    public func unloadCurrentModel() async {
        await unload()
    }

    public func validateModelIntegrity(_ modelName: String) async throws -> Bool {
        guard let variant = Self.variant(for: modelName) else { return false }
        return Self.filesExist(for: variant)
    }

    public func modelStatus(_ modelName: String) async -> ModelStatus {
        guard let variant = Self.variant(for: modelName) else { return .notDownloaded }
        if downloadTasks[modelName] != nil { return .downloading(progress: 0.0) }
        guard Self.filesExist(for: variant) else { return .notDownloaded }
        return (modelName == activeModelName && runner != nil) ? .active : .downloaded
    }

    public func activeModel() async -> String? {
        activeModelName
    }

    public func reloadModelWithRetry(maxAttempts: Int = 3) async throws {
        guard let current = activeModelName else {
            throw WisprError.modelLoadFailed("No active model to reload")
        }

        var lastError: Error?
        for attempt in 0..<maxAttempts {
            do {
                await unload()
                try await loadModel(current)
                return
            } catch {
                lastError = error
                if attempt == maxAttempts - 1 { break }
                try await Task.sleep(for: .seconds(pow(2.0, Double(attempt))))
            }
        }
        let description = lastError?.localizedDescription ?? "Unknown error"
        throw WisprError.modelLoadFailed("Failed to reload Voxtral after \(maxAttempts) attempts: \(description)")
    }

    public func transcribe(
        _ audioSamples: [Float],
        language: TranscriptionLanguage
    ) async throws -> TranscriptionResult {
        try await transcribe(audioSamples, language: language, onProgress: nil)
    }

    /// The model detects the language itself and has no input to force one,
    /// so `language` is not used.
    public func transcribe(
        _ audioSamples: [Float],
        language: TranscriptionLanguage,
        onProgress: TranscriptionProgressHandler?
    ) async throws -> TranscriptionResult {
        guard let runner else { throw WisprError.modelNotDownloaded }
        let audioSamples = try TranscriptionAudio.paddedForDecoding(audioSamples)

        let startTime = Date()
        let totalSeconds = Double(audioSamples.count) / Double(Self.sampleRate)
        var pieces: [String] = []

        let ranges = TranscriptionAudio.chunkRanges(
            for: audioSamples, maxChunkSamples: Self.maxChunkSamples, sampleRate: Self.sampleRate)
        for range in ranges {
            try Task.checkCancellation()
            let raw: String
            do {
                raw = try await runner.transcribe(Array(audioSamples[range]))
            } catch let error as VoxtralRealtimeError {
                throw WisprError.transcriptionFailed(error.localizedDescription)
            }
            // Cancelled mid-inference: drop the result instead of reporting it.
            try Task.checkCancellation()
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { pieces.append(text) }
            onProgress?(ProgressUpdate(
                processedSeconds: Double(range.upperBound) / Double(Self.sampleRate),
                totalSeconds: totalSeconds,
                textTail: text.isEmpty ? nil : text
            ))
        }

        let joined = pieces.joined(separator: " ")
        guard !joined.isEmpty else { throw WisprError.emptyTranscription }

        let duration = Date().timeIntervalSince(startTime)
        Log.whisperService.debug("VoxtralRealtimeService: transcribed \(audioSamples.count) samples in \(duration, format: .fixed(precision: 2))s")

        return TranscriptionResult(text: joined, detectedLanguage: nil, duration: duration)
    }

    public func supportsEndOfUtteranceDetection() async -> Bool {
        false
    }

    public func transcribeStream(
        _ audioStream: AsyncStream<[Float]>,
        language: TranscriptionLanguage
    ) async -> AsyncThrowingStream<TranscriptionResult, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: TranscriptionResult.self)

        let task = Task {
            do {
                var allSamples: [Float] = []
                for await chunk in audioStream {
                    try Task.checkCancellation()
                    allSamples.append(contentsOf: chunk)
                }
                try Task.checkCancellation()
                let result = try await self.transcribe(allSamples, language: language)
                continuation.yield(result)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
