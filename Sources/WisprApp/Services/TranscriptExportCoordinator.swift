//
//  TranscriptExportCoordinator.swift
//  wispr
//
//  Decides which export destinations a just-saved meeting goes to, runs the
//  export, and reports failures without ever disturbing the save itself.
//

import Foundation
import UserNotifications
import WisprCore
import os

/// Tells the user that an export failed.
@MainActor
protocol TranscriptExportNotifying: AnyObject {
    func exportFailed(destination: TranscriptExportDestination, message: String)
}

/// Posts a system notification. Failing to notify is logged and otherwise ignored.
@MainActor
final class TranscriptExportNotifier: TranscriptExportNotifying {

    func exportFailed(destination: TranscriptExportDestination, message: String) {
        // Looked up only when a failure needs reporting: the notification center
        // cannot be reached from a process without an app bundle, such as tests.
        let center = UNUserNotificationCenter.current()
        Task {
            _ = try? await center.requestAuthorization(options: [.alert])

            let content = UNMutableNotificationContent()
            content.title = "Could not export to \(destination.displayName)"
            content.body = message
            let request = UNNotificationRequest(
                identifier: "com.stormacq.mac.wispr.export-failed.\(destination.id)",
                content: content,
                trigger: nil)
            do {
                try await center.add(request)
            } catch {
                Log.stateManager.error(
                    "TranscriptExportNotifier — failed to post notification: \(error.localizedDescription)"
                )
            }
        }
    }
}

/// Copies a saved meeting to every destination that is installed, switched on, and
/// has a folder.
///
/// Export is best effort: nothing here throws, so a broken export folder can never
/// affect saving or recording. A failure is logged and reported through `notifier`.
@MainActor
final class TranscriptExportCoordinator {

    private let settings: SettingsStore
    private let detector: any AppInstallDetecting
    private let notifier: any TranscriptExportNotifying
    /// The most recently started export, or `nil` when none has run.
    private var pendingExport: Task<Void, Never>?
    private let export: @Sendable (MeetingTranscript, TranscriptExportConfig) throws -> TranscriptExporter.Result

    /// - Parameters:
    ///   - detector: Tells which destination apps are installed.
    ///   - notifier: Reports failures to the user.
    ///   - export: Performs the file work; replaced in tests.
    init(
        settings: SettingsStore,
        detector: any AppInstallDetecting = WorkspaceAppInstallDetector(),
        notifier: (any TranscriptExportNotifying)? = nil,
        export: @escaping @Sendable (MeetingTranscript, TranscriptExportConfig) throws ->
            TranscriptExporter.Result = { try TranscriptExporter.export($0, using: $1) }
    ) {
        self.settings = settings
        self.detector = detector
        self.notifier = notifier ?? TranscriptExportNotifier()
        self.export = export
    }

    /// Tracks exports running off the main actor, so app termination can wait for them.
    private let inFlight = DispatchGroup()

    /// A destination that is installed, switched on, and has a folder.
    private struct Job {
        let destination: TranscriptExportDestination
        let config: TranscriptExportConfig
    }

    private func readyJobs() -> [Job] {
        TranscriptExportDestination.detected(using: detector).compactMap { destination in
            let config = settings.exportConfig(for: destination)
            guard config.enabled, config.folderBookmark != nil else { return nil }
            return Job(destination: destination, config: config)
        }
    }

    /// Exports `transcript` to each destination that is ready, with the file work
    /// done off the main actor.
    ///
    /// Resolving the folder bookmark and writing the file can stall on iCloud Drive
    /// or a network volume. Settings and notifications are updated back on the main
    /// actor once each write finishes.
    func exportIfConfigured(_ transcript: MeetingTranscript) async {
        // Exports run one after another, and the latest is kept so the app can wait
        // for it before quitting.
        let previous = pendingExport
        let task = Task {
            await previous?.value
            await runExports(of: transcript)
        }
        pendingExport = task
        await task.value
    }

    /// Returns once every export started so far has finished.
    ///
    /// Called before the app quits, so a copy still being written is not cut off.
    func waitForPendingExports() async {
        await pendingExport?.value
    }

    private func runExports(of transcript: MeetingTranscript) async {
        for job in readyJobs() {
            let export = self.export
            let config = job.config
            // Entered before the first suspension, so a quit right after the meeting
            // stops always sees this export as pending.
            inFlight.enter()
            let group = inFlight
            let outcome = await Task.detached { () -> Result<TranscriptExporter.Result, any Error> in
                defer { group.leave() }
                return Result { try export(transcript, config) }
            }.value
            apply(outcome, to: job.destination)
        }
    }

    /// Blocks until exports started by `exportIfConfigured(_:)` have written their
    /// files, or `timeout` passes. For app termination only.
    ///
    /// Only the file writes are awaited. Their results (refreshed bookmark, failure
    /// notice) are applied on the main actor, which this call keeps busy, so they
    /// are dropped when the app quits.
    func waitForPendingExports(timeout: TimeInterval = 5) {
        if inFlight.wait(timeout: .now() + timeout) == .timedOut {
            Log.stateManager.error(
                "TranscriptExportCoordinator — quit while an export was still running; it may be incomplete"
            )
        }
    }

    /// Same as `exportIfConfigured(_:)`, but finishes before returning.
    ///
    /// For app termination only, which cannot wait on an `await`. Blocks the
    /// calling thread for as long as the folder takes to answer.
    func exportIfConfiguredBlocking(_ transcript: MeetingTranscript) {
        for job in readyJobs() {
            apply(Result { try export(transcript, job.config) }, to: job.destination)
        }
    }

    private func apply(
        _ outcome: Result<TranscriptExporter.Result, any Error>,
        to destination: TranscriptExportDestination
    ) {
        switch outcome {
        case .success(let result):
            settings.updateExportConfig(for: destination) {
                if let refreshed = result.refreshedBookmark { $0.folderBookmark = refreshed }
                $0.folderUnavailable = false
            }
            Log.stateManager.debug(
                "TranscriptExportCoordinator — exported to \(destination.id): \(result.url.lastPathComponent)"
            )
        case .failure(let error):
            if case TranscriptExporter.ExportError.folderUnavailable = error {
                settings.updateExportConfig(for: destination) { $0.folderUnavailable = true }
            }
            Log.stateManager.error(
                "TranscriptExportCoordinator — export to \(destination.id) failed: \(error.localizedDescription)"
            )
            notifier.exportFailed(destination: destination, message: error.localizedDescription)
        }
    }
}
