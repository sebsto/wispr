//
//  ModelDownloadSessionTests.swift
//  wisprTests
//
//  Tests for ModelDownloadSession: progress reporting, cancellation reaching
//  the engine's download stream, and restarting after a cancel.
//

import Foundation
import Synchronization
import Testing
@testable import WisprApp
import WisprCore

/// A thread-safe counter the stream's termination handler can bump.
private nonisolated final class Counter: Sendable {
    private let value = Mutex(0)
    var current: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
}

/// An engine whose download streams are driven by the test.
private actor DownloadEngine: TranscriptionEngine {
    typealias Continuation = AsyncThrowingStream<DownloadProgress, Error>.Continuation

    /// Number of streams the consumer stopped reading (finished or cancelled).
    private let terminations = Counter()
    private var continuations: [Continuation] = []

    nonisolated var terminationCount: Int { terminations.current }
    var startedCount: Int { continuations.count }

    func emit(_ progress: DownloadProgress, attempt: Int) {
        continuations[attempt].yield(progress)
    }

    func finish(attempt: Int) {
        continuations[attempt].finish()
    }

    func downloadModel(_ model: ModelInfo) async -> AsyncThrowingStream<DownloadProgress, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: DownloadProgress.self)
        continuation.onTermination = { [terminations] _ in terminations.increment() }
        continuations.append(continuation)
        return stream
    }

    func availableModels() async -> [ModelInfo] { [] }
    func deleteModel(_ modelName: String) async throws {}
    func switchModel(to modelName: String) async throws {}
    func activeModel() async -> String? { nil }
    func modelStatus(_ modelName: String) async -> ModelStatus { .notDownloaded }
    func loadModel(_ modelName: String) async throws {}
    func validateModelIntegrity(_ modelName: String) async throws -> Bool { true }
    func unloadCurrentModel() async {}
    func reloadModelWithRetry(maxAttempts: Int) async throws {}
    func transcribe(_ audioSamples: [Float], language: TranscriptionLanguage) async throws -> TranscriptionResult {
        TranscriptionResult(text: "", detectedLanguage: nil, duration: 0)
    }
    func transcribeStream(_ audioStream: AsyncStream<[Float]>, language: TranscriptionLanguage) async -> AsyncThrowingStream<TranscriptionResult, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func supportsEndOfUtteranceDetection() async -> Bool { false }
}

@MainActor
@Suite("ModelDownloadSession")
struct ModelDownloadSessionTests {

    private let model = ModelInfo(
        id: "m", displayName: "Model", sizeDescription: "~1 MB", qualityDescription: "test",
        estimatedSize: 1_000, status: .notDownloaded)

    private func progress(_ fraction: Double, phase: DownloadProgress.Phase = .downloading) -> DownloadProgress {
        DownloadProgress(
            phase: phase, fractionCompleted: fraction,
            bytesDownloaded: Int64(fraction * 1_000), totalBytes: 1_000)
    }

    /// Yields to the scheduler until `condition` holds, up to a fixed number of turns.
    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    @Test("The first zero-progress event still reports the total size")
    func firstEventSetsTotalBytes() async {
        let engine = DownloadEngine()
        let session = ModelDownloadSession()
        session.start(engine: engine, model: model, onComplete: nil)
        #expect(await waitUntil { await engine.startedCount == 1 })

        await engine.emit(progress(0), attempt: 0)

        #expect(await waitUntil { session.totalBytes == 1_000 })
    }

    @Test("Cancelling stops the engine's stream and never reports completion")
    func cancelStopsProducerAndSuppressesCompletion() async {
        let engine = DownloadEngine()
        let session = ModelDownloadSession()
        let completed = Mutex<[String]>([])
        session.start(engine: engine, model: model) { id in completed.withLock { $0.append(id) } }
        #expect(await waitUntil { await engine.startedCount == 1 })
        await engine.emit(progress(0.5), attempt: 0)
        #expect(await waitUntil { session.progress == 0.5 })

        session.reset()
        await engine.finish(attempt: 0)

        #expect(await waitUntil { engine.terminationCount == 1 })
        #expect(session.phase == .idle)
        #expect(completed.withLock { $0.isEmpty })
    }

    @Test("A download can be restarted after a cancel and then completes")
    func restartAfterCancel() async {
        let engine = DownloadEngine()
        let session = ModelDownloadSession()
        let completed = Mutex<[String]>([])
        session.start(engine: engine, model: model) { id in completed.withLock { $0.append(id) } }
        #expect(await waitUntil { await engine.startedCount == 1 })
        session.reset()
        #expect(await waitUntil { engine.terminationCount == 1 })

        session.start(engine: engine, model: model) { id in completed.withLock { $0.append(id) } }
        #expect(await waitUntil { await engine.startedCount == 2 })
        await engine.emit(progress(1.0, phase: .warmingUp), attempt: 1)
        await engine.finish(attempt: 1)

        #expect(await waitUntil { session.phase == .complete })
        #expect(completed.withLock { $0 } == ["m"])
    }
}
