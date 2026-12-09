//
//  ModelDownloadSession.swift
//  wispr
//
//  Owns one model download and its observable progress, independently of any
//  view. A list row can scroll offscreen and be rebuilt without cancelling
//  or restarting the download, because the session lives in the screen that
//  created it.
//

import WisprCore
import SwiftUI

/// One model download: the running task plus the state a progress view shows.
@MainActor
@Observable
final class ModelDownloadSession {
    private(set) var phase: ModelDownloadProgressView.Phase
    private(set) var progress: Double
    private(set) var downloadedBytes: Int64
    private(set) var totalBytes: Int64
    private(set) var lastProgressUpdate: Date = .now

    private var task: Task<Void, Never>?

    init(
        phase: ModelDownloadProgressView.Phase = .idle,
        progress: Double = 0,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0
    ) {
        self.phase = phase
        self.progress = progress
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
    }

    /// Cancels any running attempt, resets the progress and starts a new download.
    func start(
        engine: any TranscriptionEngine,
        model: ModelInfo,
        onComplete: ((String) -> Void)?
    ) {
        task?.cancel()
        phase = .downloading
        progress = 0
        downloadedBytes = 0
        totalBytes = 0
        lastProgressUpdate = .now
        task = Task { [weak self] in
            await self?.run(engine: engine, model: model, onComplete: onComplete)
        }
    }

    /// Cancels the running download, if any. The stream's termination stops
    /// the engine's download task.
    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Cancels the download and returns to the idle state.
    func reset() {
        cancel()
        phase = .idle
        progress = 0
        downloadedBytes = 0
        totalBytes = 0
    }

    private func run(
        engine: any TranscriptionEngine,
        model: ModelInfo,
        onComplete: ((String) -> Void)?
    ) async {
        do {
            let stream = await engine.downloadModel(model)
            for try await update in stream {
                try Task.checkCancellation()
                switch update.phase {
                case .downloading:
                    guard update.fractionCompleted != progress || update.totalBytes != totalBytes else { continue }
                    lastProgressUpdate = .now
                    progress = update.fractionCompleted
                    downloadedBytes = update.bytesDownloaded
                    totalBytes = update.totalBytes
                case .loadingModel:
                    phase = .loadingModel
                case .warmingUp:
                    phase = .warmingUp
                }
            }
            try Task.checkCancellation()
            phase = .complete
            onComplete?(model.id)
        } catch is CancellationError {
            // Cancelled by the user or by the owning screen going away.
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(error.localizedDescription)
        }
    }
}
