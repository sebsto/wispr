//
//  TranscriptExportConfigTests.swift
//  wisprTests
//
//  Covers reading export settings saved by an earlier version, and waiting for an
//  export that is still being written.
//

import Foundation
import Synchronization
import Testing

@testable import WisprApp

private nonisolated final class WriteCount: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func record() { value.withLock { $0 += 1 } }
}

@MainActor
private final class IgnoringNotifier: TranscriptExportNotifying {
    func exportFailed(destination: TranscriptExportDestination, message: String) {}
}

@MainActor
@Suite("Transcript export config Tests")
struct TranscriptExportConfigTests {

    @Test("Settings missing a field keep the saved values and default the rest")
    func testDecodeWithMissingKeys() throws {
        let json = #"{"enabled":true,"subfolder":"Meetings"}"#
        let config = try JSONDecoder().decode(TranscriptExportConfig.self, from: Data(json.utf8))

        #expect(config.enabled)
        #expect(config.subfolder == "Meetings")
        #expect(config.includeFrontmatter)
        #expect(config.folderBookmark == nil)
        #expect(!config.folderUnavailable)
    }

    @Test("Settings with every field round-trip unchanged")
    func testRoundTrip() throws {
        var config = TranscriptExportConfig()
        config.enabled = true
        config.folderBookmark = Data([1, 2, 3])
        config.subfolder = "Notes"
        config.includeFrontmatter = false
        config.folderUnavailable = true

        let decoded = try JSONDecoder().decode(
            TranscriptExportConfig.self, from: JSONEncoder().encode(config))

        #expect(decoded == config)
    }

    @Test("Waiting for pending exports returns only after the running export finished")
    func testWaitForPendingExport() async {
        let settings = SettingsStore(
            defaults: UserDefaults(suiteName: "test.wispr.configwait.\(UUID().uuidString)")!)
        settings.updateExportConfig(for: .obsidian) {
            $0.enabled = true
            $0.folderBookmark = Data([1])
        }
        let writes = WriteCount()
        let coordinator = TranscriptExportCoordinator(
            settings: settings,
            detector: FakeAppInstallDetector(installed: ["md.obsidian"]),
            notifier: IgnoringNotifier(),
            export: { _, _ in
                writes.record()
                return .init(url: URL(fileURLWithPath: "/tmp/x.md"), refreshedBookmark: nil)
            })
        var transcript = MeetingTranscript(startTime: Date())
        transcript.entries = [MeetingTranscriptEntry(speaker: .you, text: "Hi")]

        let running = Task { await coordinator.exportIfConfigured(transcript) }
        await Task.yield()
        await coordinator.waitForPendingExports()

        #expect(writes.count == 1)
        await running.value
    }
}
