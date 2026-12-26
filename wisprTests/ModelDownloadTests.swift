//
//  ModelDownloadTests.swift
//  wisprTests
//
//  Tests for the `wispr-cli --download` catalog, name lookup and progress text.
//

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
}
