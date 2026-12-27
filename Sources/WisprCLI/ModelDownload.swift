//
//  ModelDownload.swift
//  wispr-cli
//
//  `wispr-cli --download [name]`: lists the models that can be downloaded,
//  or downloads one into the GUI app's model directory.
//
//  The list and the name lookup are pure functions over `ModelInfo` values so
//  they can be tested without an engine. `ModelDownloader` runs a real download
//  and renders its progress on stderr.
//

import Foundation
import WisprCore

// MARK: - Listing and lookup

nonisolated enum ModelDownload {

    /// One line of the `--download` catalog: the bare model name, a tab, then a
    /// one-line description. The first column can be passed to `--download`
    /// (`wispr-cli --download | cut -f1`).
    static func listLine(for model: ModelInfo) -> String {
        "\(model.id)\t\(model.qualityDescription) (\(model.sizeDescription))"
    }

    /// Finds the model the user named, accepting aliases and any letter case.
    static func resolve(_ name: String, among models: [ModelInfo]) throws -> ModelInfo {
        let id = ModelInfo.canonicalID(for: name)
        if let match = models.first(where: { $0.id.lowercased() == id.lowercased() }) {
            return match
        }
        throw CLIError.unknownDownloadModel(name, available: models.map(\.id))
    }

    /// The first option that cannot be combined with `--download`, if any.
    static func conflictingOption(
        model: String?, language: String?, output: String?, listModels: Bool
    ) -> String? {
        if model != nil { return "--model" }
        if language != nil { return "--language" }
        if output != nil { return "--output" }
        if listModels { return "--list-models" }
        return nil
    }

    /// Whether the model's files are already on disk.
    static func isDownloaded(_ status: ModelStatus) -> Bool {
        switch status {
        case .downloaded, .active: true
        default: false
        }
    }

    /// A plain-text progress line, such as `Downloading large-v3: 40% (1.2 GB of 3.0 GB)`.
    static func progressText(for update: DownloadProgress, modelID: String) -> String {
        switch update.phase {
        case .downloading:
            let percent = Int((update.fractionCompleted * 100).rounded(.down))
            let done = formatBytes(update.bytesDownloaded)
            let total = formatBytes(update.totalBytes)
            return "Downloading \(modelID): \(percent)% (\(done) of \(total))"
        case .loadingModel:
            return "Loading \(modelID)"
        case .warmingUp:
            return "Preparing \(modelID) for first use"
        }
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let gb = 1_000_000_000.0
        let mb = 1_000_000.0
        let value = Double(bytes)
        return value >= gb
            ? String(format: "%.1f GB", value / gb)
            : String(format: "%.0f MB", value / mb)
    }
}

// MARK: - Download

/// Runs one download and writes its progress to `output`.
nonisolated struct ModelDownloader: Sendable {
    let style: ProgressStyle
    let output: ProgressOutput
    let quiet: Bool

    /// Downloads `model` through `engine`, throwing the engine's error on failure.
    /// Cancelling the calling task stops the download.
    func download(_ model: ModelInfo, using engine: any TranscriptionEngine) async throws {
        try await render(await engine.downloadModel(model), modelID: model.id)
    }

    /// Writes the progress of one download stream to `output`.
    ///
    /// `.plainLines` prints a line per 10% step and per phase change, so a
    /// log stays short. `.interactive` redraws one line and erases it when the
    /// stream ends, whether it finished or failed.
    func render(
        _ stream: AsyncThrowingStream<DownloadProgress, Error>,
        modelID: String
    ) async throws {
        var lastPlainStep = -1
        var lastPhase: DownloadProgress.Phase?
        var lineIsDirty = false

        do {
            for try await update in stream {
                let text = ModelDownload.progressText(for: update, modelID: modelID)
                switch style {
                case .silent:
                    break
                case .interactive:
                    output.write("\r\(Ansi.clearToEndOfLine)\(text)")
                    lineIsDirty = true
                case .plainLines:
                    let step = Int(update.fractionCompleted * 10)
                    if lastPhase != update.phase || step != lastPlainStep {
                        output.write(text + "\n")
                        lastPlainStep = step
                    }
                }
                lastPhase = update.phase
            }
        } catch {
            if lineIsDirty { output.write("\r\(Ansi.clearToEndOfLine)") }
            throw error
        }
        if lineIsDirty { output.write("\r\(Ansi.clearToEndOfLine)") }
        // A cancelled consumer ends the stream without an error.
        try Task.checkCancellation()
        if !quiet { output.write("Downloaded \(modelID)\n") }
    }
}
