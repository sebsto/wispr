//
//  ModelDownloadTests.swift
//  wisprTests
//
//  Tests for the `wispr-cli --download` catalog, name lookup and progress text.
//

import Darwin
import Foundation
import Testing
@testable import WisprCLI
@testable import WisprCore

@Suite("wispr-cli --download")
struct ModelDownloadTests {

    private static func model(_ id: String, quality: String = "Fast", size: String = "~75 MB") -> ModelInfo {
        ModelInfo(
            id: id, displayName: id, sizeDescription: size,
            qualityDescription: quality, estimatedSize: 75_000_000, status: .notDownloaded
        )
    }

    @Test("A catalog line is the bare name, a tab, then a one-line description")
    func listLine() {
        let line = ModelDownload.listLine(for: Self.model("tiny", quality: "Fastest, lower accuracy"))
        #expect(line == "tiny\tFastest, lower accuracy (~75 MB)")
        #expect(line.split(separator: "\t").first == "tiny")
        #expect(!line.contains("\n"))
    }

    @Test("A name resolves ignoring case, and aliases resolve to their model")
    func resolve() throws {
        let catalog = [Self.model("tiny"), Self.model(ModelInfo.KnownID.largeV3Turbo)]
        #expect(try ModelDownload.resolve("TINY", among: catalog).id == "tiny")
        #expect(try ModelDownload.resolve("turbo", among: catalog).id == ModelInfo.KnownID.largeV3Turbo)
    }

    @Test("An unknown name fails and lists the available models")
    func unknownName() {
        let catalog = [Self.model("tiny"), Self.model("base")]
        do {
            _ = try ModelDownload.resolve("nope", among: catalog)
            Issue.record("Expected unknownDownloadModel")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("'nope'"))
            #expect(message.contains("tiny, base"))
        }
    }

    @Test("Only downloaded and active models count as downloaded")
    func isDownloaded() {
        #expect(ModelDownload.isDownloaded(.downloaded))
        #expect(ModelDownload.isDownloaded(.active))
        #expect(!ModelDownload.isDownloaded(.notDownloaded))
        #expect(!ModelDownload.isDownloaded(.downloading(progress: 0.5)))
    }

    @Test("Progress text shows percent and sizes while downloading")
    func progressText() {
        let update = DownloadProgress(
            phase: .downloading, fractionCompleted: 0.4,
            bytesDownloaded: 1_200_000_000, totalBytes: 3_000_000_000
        )
        #expect(ModelDownload.progressText(for: update, modelID: "large-v3")
            == "Downloading large-v3: 40% (1.2 GB of 3.0 GB)")
    }

    @Test("Sizes under 1 GB are shown in MB")
    func formatBytesMB() {
        #expect(ModelDownload.formatBytes(79_000_000) == "79 MB")
        #expect(ModelDownload.formatBytes(1_500_000_000) == "1.5 GB")
    }

    @Test("Options that make no sense with --download are refused")
    func conflictingOptions() {
        #expect(ModelDownload.conflictingOption(model: nil, language: nil, output: nil, listModels: false) == nil)
        #expect(ModelDownload.conflictingOption(model: "tiny", language: nil, output: nil, listModels: false) == "--model")
        #expect(ModelDownload.conflictingOption(model: nil, language: "en", output: nil, listModels: false) == "--language")
        #expect(ModelDownload.conflictingOption(model: nil, language: nil, output: "x.txt", listModels: false) == "--output")
        #expect(ModelDownload.conflictingOption(model: nil, language: nil, output: nil, listModels: true) == "--list-models")
    }

    // MARK: - Rendering

    private static func update(
        _ phase: DownloadProgress.Phase, _ fraction: Double
    ) -> DownloadProgress {
        DownloadProgress(
            phase: phase, fractionCompleted: fraction,
            bytesDownloaded: Int64(fraction * 100_000_000), totalBytes: 100_000_000
        )
    }

    private static func stream(
        _ updates: [DownloadProgress], failing error: Error? = nil
    ) -> AsyncThrowingStream<DownloadProgress, Error> {
        AsyncThrowingStream { continuation in
            for update in updates { continuation.yield(update) }
            continuation.finish(throwing: error)
        }
    }

    /// Runs `render` with its output going to a pipe and returns what it wrote.
    private static func capture(
        style: ProgressStyle,
        quiet: Bool = false,
        _ stream: AsyncThrowingStream<DownloadProgress, Error>
    ) async -> (output: String, error: Error?) {
        var fds: [Int32] = [0, 0]
        precondition(pipe(&fds) == 0)
        let downloader = ModelDownloader(style: style, output: ProgressOutput(fd: fds[1]), quiet: quiet)
        var thrown: Error?
        do {
            try await downloader.render(stream, modelID: "tiny")
        } catch {
            thrown = error
        }
        close(fds[1])
        let data = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()
        return (String(decoding: data, as: UTF8.self), thrown)
    }

    private struct Boom: Error {}

    @Test("Plain lines are printed once per 10% step and once per phase")
    func plainLinesThrottle() async {
        let updates = [0.0, 0.02, 0.05, 0.1, 0.15, 0.5, 1.0].map { Self.update(.downloading, $0) }
            + [Self.update(.loadingModel, 1.0), Self.update(.warmingUp, 1.0)]
        let (output, error) = await Self.capture(style: .plainLines, Self.stream(updates))
        #expect(error == nil)
        let lines = output.split(separator: "\n").map(String.init)
        #expect(lines == [
            "Downloading tiny: 0% (0 MB of 100 MB)",
            "Downloading tiny: 10% (10 MB of 100 MB)",
            "Downloading tiny: 50% (50 MB of 100 MB)",
            "Downloading tiny: 100% (100 MB of 100 MB)",
            "Loading tiny",
            "Preparing tiny for first use",
            "Downloaded tiny",
        ])
    }

    @Test("The interactive line is erased when the download finishes")
    func interactiveClearsOnSuccess() async {
        let (output, _) = await Self.capture(style: .interactive, quiet: true,
                                             Self.stream([Self.update(.downloading, 0.5)]))
        #expect(output.hasSuffix("\r\(Ansi.clearToEndOfLine)"))
        #expect(!output.contains("Downloaded"))
    }

    @Test("The interactive line is erased and the error rethrown when the download fails")
    func interactiveClearsOnError() async {
        let (output, error) = await Self.capture(style: .interactive,
                                                 Self.stream([Self.update(.downloading, 0.5)], failing: Boom()))
        #expect(error is Boom)
        #expect(output.hasSuffix("\r\(Ansi.clearToEndOfLine)"))
        #expect(!output.contains("Downloaded"))
    }

    @Test("Silent style writes nothing but the final line")
    func silentStyle() async {
        let (output, _) = await Self.capture(style: .silent, Self.stream([Self.update(.downloading, 0.5)]))
        #expect(output == "Downloaded tiny\n")
    }

    @Test("A cancelled download does not report success")
    func cancellation() async {
        let task = Task { () -> (output: String, error: Error?) in
            withUnsafeCurrentTask { $0?.cancel() }
            return await Self.capture(style: .plainLines, Self.stream([]))
        }
        let (output, error) = await task.value
        #expect(error is CancellationError)
        #expect(!output.contains("Downloaded"))
    }
}

