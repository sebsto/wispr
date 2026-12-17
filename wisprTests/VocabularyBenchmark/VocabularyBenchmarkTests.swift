//
//  VocabularyBenchmarkTests.swift
//  wisprTests
//
//  Measures how well each downloaded model spells technical terms and brand
//  names, with and without the custom-vocabulary corrector, on recordings of
//  the sentences in Benchmarks/Vocabulary/prompts.json.
//
//  It runs only when WISPR_VOCAB_DATASET points at a folder of recordings:
//
//      <dataset>/<speaker>/<prompt-id>.m4a   (or .mp3, .wav, .aiff, .caf)
//
//  The speaker folder name labels the voice and accent in the report, for
//  example "sebastien-fr-accent". Results are written to <dataset>/results/.
//
//      WISPR_VOCAB_DATASET=~/wispr-vocab swift test --filter "Vocabulary benchmark"
//
//  WISPR_VOCAB_MODELS (comma separated model IDs) picks the models and downloads
//  any that are missing; by default every downloaded model runs. Nothing is
//  asserted: the test reports numbers.
//

import Foundation
import Testing
@testable import WisprApp
import WisprCore

/// Reads the benchmark's inputs from the environment and the repository.
nonisolated enum VocabularyBenchmarkConfig {
    static var datasetURL: URL? {
        guard let path = ProcessInfo.processInfo.environment["WISPR_VOCAB_DATASET"], !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    static var modelFilter: [String]? {
        ProcessInfo.processInfo.environment["WISPR_VOCAB_MODELS"]?
            .split(separator: ",")
            .map { ModelInfo.canonicalID(for: $0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The sentences file, found relative to this source file.
    static var promptsURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // VocabularyBenchmark
            .deletingLastPathComponent()  // wisprTests
            .deletingLastPathComponent()  // repository root
            .appending(path: "Benchmarks/Vocabulary/prompts.json")
    }

    static let audioExtensions = ["m4a", "mp3", "wav", "aiff", "caf"]
}

/// One sentence to read aloud.
nonisolated struct VocabularyPrompt: Codable, Sendable {
    let id: String
    let language: String
    let text: String
    let terms: [String]
}

/// How the vocabulary is applied to a transcription.
nonisolated enum VocabularyStrategy: String, Codable, CaseIterable, Sendable {
    /// The engine's text as it comes out.
    case raw
    /// The engine's text passed through `VocabularyCorrector`.
    case corrector
}

/// The result of one recording, one model and one strategy.
nonisolated struct VocabularyBenchmarkResult: Codable, Sendable {
    let model: String
    let strategy: VocabularyStrategy
    let speaker: String
    let promptID: String
    let language: String
    let reference: String
    let hypothesis: String
    let audioSeconds: Double
    let transcribeSeconds: Double
    let score: VocabularyScoring.Score
}

@Suite(
    "Vocabulary benchmark", .serialized,
    .enabled(if: VocabularyBenchmarkConfig.datasetURL != nil, "Set WISPR_VOCAB_DATASET to run"))
struct VocabularyBenchmarkTests {

    private struct Recording {
        let speaker: String
        let prompt: VocabularyPrompt
        let url: URL
    }

    @Test("Measure term accuracy for every model and strategy")
    func measure() async throws {
        let dataset = try #require(VocabularyBenchmarkConfig.datasetURL)
        let prompts = try JSONDecoder().decode(
            [String: [VocabularyPrompt]].self,
            from: Data(contentsOf: VocabularyBenchmarkConfig.promptsURL))["prompts"] ?? []
        let vocabulary = Array(Set(prompts.flatMap(\.terms))).sorted()

        let recordings = try findRecordings(in: dataset, prompts: prompts)
        try #require(!recordings.isEmpty, "No recordings found in \(dataset.path)")

        let engine = CompositeTranscriptionEngine(
            engines: [WhisperService(), ParakeetService(), Qwen3ASRService()])
        let models = try await modelsToRun(engine)
        try #require(!models.isEmpty, "No downloaded model to benchmark")

        print("Vocabulary benchmark: \(recordings.count) recordings, models \(models.joined(separator: ", "))")

        let decoder = AudioFileDecoder()
        var samplesByURL: [URL: [Float]] = [:]
        for recording in recordings {
            samplesByURL[recording.url] = try await decoder.decode(fileURL: recording.url)
        }

        var results: [VocabularyBenchmarkResult] = []
        for model in models {
            try await ensureDownloaded(model, engine: engine)
            try await engine.loadModel(model)
            for (index, recording) in recordings.enumerated() {
                let samples = samplesByURL[recording.url] ?? []
                let clock = ContinuousClock()
                let start = clock.now
                let text = try await engine.transcribe(
                    samples, language: .specific(code: recording.prompt.language)
                ).text
                let elapsed = start.duration(to: clock.now)

                for strategy in VocabularyStrategy.allCases {
                    let hypothesis = apply(
                        strategy, to: text, vocabulary: vocabulary, language: recording.prompt.language)
                    results.append(VocabularyBenchmarkResult(
                        model: model,
                        strategy: strategy,
                        speaker: recording.speaker,
                        promptID: recording.prompt.id,
                        language: recording.prompt.language,
                        reference: recording.prompt.text,
                        hypothesis: hypothesis,
                        audioSeconds: Double(samples.count) / 16_000,
                        transcribeSeconds: Double(elapsed.components.seconds)
                            + Double(elapsed.components.attoseconds) / 1e18,
                        score: VocabularyScoring.score(
                            reference: recording.prompt.text, hypothesis: hypothesis,
                            terms: recording.prompt.terms, vocabulary: vocabulary)))
                }
                print("  \(model) \(index + 1)/\(recordings.count) \(recording.speaker)/\(recording.prompt.id)")
            }
        }

        let report = VocabularyBenchmarkReport(results: results, dataset: dataset)
        let written = try report.write()
        print(report.summaryTable)
        print("Report: \(written.path)")
    }

    private func apply(
        _ strategy: VocabularyStrategy, to text: String, vocabulary: [String], language: String
    ) -> String {
        switch strategy {
        case .raw: text
        case .corrector: VocabularyCorrector.correct(text, vocabulary: vocabulary, languageCode: language)
        }
    }

    private func findRecordings(in dataset: URL, prompts: [VocabularyPrompt]) throws -> [Recording] {
        let fm = FileManager.default
        let speakers = try fm.contentsOfDirectory(
            at: dataset, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ).filter {
            $0.lastPathComponent != "results"
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        var recordings: [Recording] = []
        for speaker in speakers {
            for prompt in prompts {
                let match = VocabularyBenchmarkConfig.audioExtensions
                    .map { speaker.appending(path: "\(prompt.id).\($0)") }
                    .first { fm.fileExists(atPath: $0.path) }
                if let match {
                    recordings.append(Recording(speaker: speaker.lastPathComponent, prompt: prompt, url: match))
                }
            }
        }
        return recordings
    }

    /// Downloads a model named in WISPR_VOCAB_MODELS that is not on disk yet.
    private func ensureDownloaded(_ model: String, engine: CompositeTranscriptionEngine) async throws {
        switch await engine.modelStatus(model) {
        case .downloaded, .active: return
        default: break
        }
        guard let info = await engine.availableModels().first(where: { $0.id == model }) else {
            Issue.record("Unknown model \(model)")
            return
        }
        print("  downloading \(model)")
        for try await _ in await engine.downloadModel(info) {}
    }

    private func modelsToRun(_ engine: CompositeTranscriptionEngine) async throws -> [String] {
        if let filter = VocabularyBenchmarkConfig.modelFilter { return filter }
        var downloaded: [String] = []
        for model in await engine.availableModels() {
            switch await engine.modelStatus(model.id) {
            case .downloaded, .active: downloaded.append(model.id)
            default: break
            }
        }
        return downloaded
    }
}

/// Turns benchmark results into a Markdown report and a JSON file.
nonisolated struct VocabularyBenchmarkReport {
    let results: [VocabularyBenchmarkResult]
    let dataset: URL

    /// Writes `<dataset>/results/<timestamp>.md` and `.json`, and returns the Markdown file.
    func write() throws -> URL {
        let folder = dataset.appending(path: "results", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let stem = formatter.string(from: Date())

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(results).write(to: folder.appending(path: "\(stem).json"))

        let markdownURL = folder.appending(path: "\(stem).md")
        try markdown(title: stem).write(to: markdownURL, atomically: true, encoding: .utf8)
        return markdownURL
    }

    var summaryTable: String {
        var lines = [
            "| Model | Strategy | Terms exact | Terms any case | False insertions | WER | Avg transcribe |",
            "|---|---|---|---|---|---|---|",
        ]
        for (key, group) in grouped(by: { "\($0.model)|\($0.strategy.rawValue)" }) {
            let parts = key.split(separator: "|")
            let total = group.map(\.score).reduce(VocabularyScoring.Score(), +)
            let latency = group.map(\.transcribeSeconds).reduce(0, +) / Double(group.count)
            lines.append(
                "| \(parts[0]) | \(parts[1]) | \(percent(total.exactTermRate)) | \(percent(total.anyCaseTermRate)) "
                    + "| \(total.falseInsertions) | \(percent(total.wordErrorRate)) | \(String(format: "%.2f s", latency)) |")
        }
        return lines.joined(separator: "\n")
    }

    private func markdown(title: String) -> String {
        var out = ["# Vocabulary benchmark \(title)", ""]
        let speakers = Set(results.map(\.speaker)).sorted()
        let recordings = Set(results.map { "\($0.speaker)/\($0.promptID)" }).count
        out.append("\(recordings) recordings from \(speakers.joined(separator: ", ")).")
        out.append("")
        out.append("## Summary")
        out.append("")
        out.append(summaryTable)
        out.append("")
        out.append("## By speaker and language")
        out.append("")
        out.append("| Model | Strategy | Speaker | Language | Terms exact | False insertions | WER |")
        out.append("|---|---|---|---|---|---|---|")
        for (key, group) in grouped(by: { "\($0.model)|\($0.strategy.rawValue)|\($0.speaker)|\($0.language)" }) {
            let parts = key.split(separator: "|")
            let total = group.map(\.score).reduce(VocabularyScoring.Score(), +)
            out.append(
                "| \(parts[0]) | \(parts[1]) | \(parts[2]) | \(parts[3]) | \(percent(total.exactTermRate)) "
                    + "| \(total.falseInsertions) | \(percent(total.wordErrorRate)) |")
        }
        out.append("")
        out.append("## Misses and false insertions")
        out.append("")
        out.append("| Model | Strategy | Recording | Said | Heard |")
        out.append("|---|---|---|---|---|")
        for result in results
        where result.score.exactTerms < result.score.expectedTerms || result.score.falseInsertions > 0 {
            out.append(
                "| \(result.model) | \(result.strategy.rawValue) | \(result.speaker)/\(result.promptID) "
                    + "| \(cell(result.reference)) | \(cell(result.hypothesis)) |")
        }
        out.append("")
        return out.joined(separator: "\n")
    }

    /// Groups results by `key`, keeping the order in which keys first appear.
    private func grouped(by key: (VocabularyBenchmarkResult) -> String) -> [(String, [VocabularyBenchmarkResult])] {
        var order: [String] = []
        var groups: [String: [VocabularyBenchmarkResult]] = [:]
        for result in results {
            let k = key(result)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(result)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    private func percent(_ value: Double?) -> String {
        value.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
    }

    private func cell(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }
}
