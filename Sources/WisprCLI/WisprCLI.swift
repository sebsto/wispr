//
//  main.swift
//  wispr-cli
//
//  Command-line tool for transcribing audio and video files using
//  on-device models managed by the Wispr GUI app.
//

import ArgumentParser
import Foundation
import WisprCore

// MARK: - CLI Error Types

enum CLIError: Error, CustomStringConvertible, Sendable {
    /// A path that exists but could not be read. `what` names the subject,
    /// e.g. "Wispr's model directory".
    ///
    /// Kept distinct from `noDownloadedModels` because the two used to be
    /// conflated: a permission denial on the GUI's sandbox container was
    /// reported as "no models downloaded", telling users to re-download models
    /// they already had.
    case unreadable(what: String, error: FileReadError)

    case noModelsDirectory(path: String)
    case noDownloadedModels(searched: String)
    case noActiveModel
    case modelNotFound(String, available: [String])
    case unknownDownloadModel(String, available: [String])
    case downloadOptionConflict(String)
    case fileNotFound(String)

    // nonisolated because ArgumentParser accesses error descriptions
    // outside MainActor when formatting CLI error output.
    nonisolated var description: String {
        switch self {
        case .unreadable(let what, let error):
            FileAccess.explain(error, what: what)
        case .noModelsDirectory(let path):
            """
            Wispr.app has not been set up yet. No model directory exists at:

              \(path)

            Run wispr-cli --download to see the available models, or launch Wispr.app and download one.
            """
        case .noDownloadedModels(let searched):
            """
            No models downloaded. Searched:

              \(searched)

            Run wispr-cli --download to see the available models and download one, or use Wispr.app.
            """
        case .noActiveModel:
            "No active model set. Use --model <name> or select a model in Wispr.app. Run --list-models to see available models."
        case .modelNotFound(let name, let available):
            "Model '\(name)' not found. Available models: \(available.joined(separator: ", "))"
        case .unknownDownloadModel(let name, let available):
            "Unknown model '\(name)'. Run wispr-cli --download to list the models. Available: \(available.joined(separator: ", "))"
        case .downloadOptionConflict(let option):
            "\(option) cannot be used with --download."
        case .fileNotFound(let path):
            "File not found: \(path)"
        }
    }
}

// MARK: - Supporting Types

struct TranscribeConfig: Sendable {
    let filePath: String
    let modelName: String?
    let languageCode: String?
    let outputPath: String?
    let verbose: Bool
    let progress: ProgressPreference
    let quiet: Bool
}

struct DownloadedModelInfo: Sendable {
    let name: String
    let sizeOnDisk: Int64
    let path: URL
}

// MARK: - Argument Conformances

// Declared here rather than in TerminalProgressReporter.swift to keep the rendering code
// free of an ArgumentParser dependency.
extension ProgressPreference: ExpressibleByArgument {
    nonisolated public static var allValueStrings: [String] {
        allCases.map(\.rawValue)
    }
}

// MARK: - CLI Entry Point

@main
struct WisprCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wispr-cli",
        abstract: "Transcribe audio and video files using on-device models.",
        discussion: """
            Supported formats: MP3, WAV, M4A, FLAC, AAC, MP4, MOV

            Examples:
              wispr-cli recording.m4a
              wispr-cli meeting.mp4 --model large-v3 --language en
              wispr-cli lecture.m4a --model turbo
              wispr-cli podcast.mp3 --output transcript.txt --verbose
              wispr-cli --list-models
              wispr-cli --download
              wispr-cli --download large-v3
            """,
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    )

    @Argument(help: "Path to the audio or video file to transcribe. With --download: the model to download.")
    var file: String?

    @Option(name: .long, help: "Model name to use for transcription.")
    var model: String?

    @Option(name: .long, help: "Language code for transcription (e.g., en, fr, ja).")
    var language: String?

    @Option(name: .long, help: "Write transcription to a file instead of stdout.")
    var output: String?

    @Flag(name: .long, help: "Print per-phase timing information to stderr.")
    var verbose = false

    @Option(
        name: .long,
        help: """
            Progress indicator: auto (only when stderr is a terminal), always, \
            or never. Also settable via WISPR_PROGRESS.
            """
    )
    var progress: ProgressPreference?

    @Flag(name: [.long, .short], help: "Suppress all progress and status output on stderr.")
    var quiet = false

    @Flag(name: .long, help: "List all downloaded models and exit.")
    var listModels = false

    @Flag(
        name: .long,
        help: """
            List the models that can be downloaded, or download one: --download <model>. \
            Downloaded models are shared with Wispr.app.
            """
    )
    var download = false

    mutating func run() async throws {
        // MLX finds its Metal library through the app bundle; see EnclosingAppBundle.
        EnclosingAppBundle.register()

        // Printed before any discovery so a misdirected root is visible in bug
        // reports without having to read the source. Suppressed by --quiet,
        // which promises to silence all stderr output.
        if verbose && !quiet {
            printStderr("Models root: \(ModelPaths.base.path)")
        }

        if download {
            try await runDownload()
        } else if listModels {
            try doListModels()
        } else {
            guard let file else {
                throw ValidationError("Missing required argument: <file>")
            }
            try await transcribe(TranscribeConfig(
                filePath: file,
                modelName: model,
                languageCode: language,
                outputPath: output,
                verbose: verbose,
                progress: resolvedProgressPreference(),
                quiet: quiet
            ))
        }
    }

    // MARK: - Model Download

    /// `--download` lists the downloadable models; `--download <model>` fetches one.
    private func runDownload() async throws {
        if let option = ModelDownload.conflictingOption(
            model: model, language: language, output: output, listModels: listModels
        ) {
            throw CLIError.downloadOptionConflict(option)
        }

        let engine = CompositeTranscriptionEngine(
            engines: [WhisperService(), ParakeetService(), Qwen3ASRService()]
        )
        let catalog = await engine.availableModels()

        guard let name = file else {
            for entry in catalog { print(ModelDownload.listLine(for: entry)) }
            return
        }

        let target = try ModelDownload.resolve(name, among: catalog)

        // An existing model directory the CLI may not read (Wispr.app's
        // container without Full Disk Access) would make every model look
        // missing. Fail with the Full Disk Access guidance instead.
        if FileManager.default.fileExists(atPath: ModelPaths.models.path) {
            _ = try readDirectory(ModelPaths.models, describedAs: "Wispr's model directory")
        }

        if ModelDownload.isDownloaded(await engine.modelStatus(target.id)) {
            if !quiet { printStderr("\(target.id) is already downloaded.") }
            return
        }

        // Same stderr handling as transcription: SDK logs are hidden unless
        // --verbose, and --quiet silences everything.
        let suppressingSDKLogs = Self.shouldSuppressSDKLogs(verbose: verbose, quiet: quiet)
        let savedFd = suppressingSDKLogs ? suppressStderr() : Int32(-1)
        defer { if suppressingSDKLogs { restoreStderr(savedFd) } }
        let progressOutput = suppressingSDKLogs
            ? ProgressOutput(fd: savedFd)
            : ProgressOutput.standardError
        let style = Self.progressStyle(
            preference: resolvedProgressPreference(),
            quiet: quiet,
            verbose: verbose,
            output: progressOutput
        )
        if style == .interactive {
            CursorRestorer.install(output: progressOutput)
        }

        try await ModelDownloader(style: style, output: progressOutput, quiet: quiet)
            .download(target, using: engine)

        // macOS creates Wispr.app's container when the app first launches.
        // Until then the model is stored outside it, where the app does not look.
        if !quiet, !ModelPaths.base.path.contains("/Library/Containers/") {
            progressOutput.write(
                "Note: Wispr.app has not been launched yet, so it will not see this model. "
                    + "It is stored in \(ModelPaths.base.path). If you launch Wispr.app later, "
                    + "download the model again and delete that folder.\n"
            )
        }
    }

    /// Explicit `--progress` wins; otherwise `WISPR_PROGRESS`; otherwise auto.
    private func resolvedProgressPreference() -> ProgressPreference {
        if let progress { return progress }
        if let env = ProcessInfo.processInfo.environment["WISPR_PROGRESS"],
           let parsed = ProgressPreference(rawValue: env.lowercased()) {
            return parsed
        }
        return .auto
    }

    // MARK: - Transcription Orchestration

    func transcribe(_ config: TranscribeConfig) async throws {
        let fileURL = URL(fileURLWithPath: config.filePath)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw CLIError.fileNotFound(config.filePath)
        }

        // Resolve the model before any stderr redirection, so a failure here is
        // reported normally.
        let modelName = try resolveModel(config.modelName)

        // Suppress FluidAudio SDK logs. The SDK writes INFO-level messages to
        // stderr with no public log-level filter, so we redirect the fd for the
        // duration of the engine calls.
        //
        // --verbose opts into seeing those logs; --quiet overrides it, because a
        // flag that promises to suppress all stderr output has to win over one
        // that merely asks for more of it. Without this, `--quiet --verbose`
        // printed 20 lines of SDK logging.
        //
        // `suppressStderr()` returns a dup of the original descriptor. Progress
        // is written to *that*, not to FileHandle.standardError, which by then
        // points at /dev/null. TTY detection has to use it too.
        let suppressingSDKLogs = Self.shouldSuppressSDKLogs(
            verbose: config.verbose,
            quiet: config.quiet
        )
        let savedFd = suppressingSDKLogs ? suppressStderr() : Int32(-1)
        defer { if suppressingSDKLogs { restoreStderr(savedFd) } }

        let progressOutput = suppressingSDKLogs
            ? ProgressOutput(fd: savedFd)
            : ProgressOutput.standardError

        let style = Self.progressStyle(
            preference: config.progress,
            quiet: config.quiet,
            verbose: config.verbose,
            output: progressOutput
        )

        let reporter = TerminalProgressReporter(
            output: progressOutput,
            style: style,
            verbose: config.verbose,
            logsEnabled: !config.quiet
        )
        if style == .interactive {
            CursorRestorer.install(output: progressOutput)
        }
        await reporter.start()

        if !config.quiet {
            await reporter.log("Using model: \(modelName)")
        }

        // `defer` bodies can't await, so both exits run finish() explicitly.
        // It must happen before the transcript is written so the progress line
        // is erased first, and before an error is reported for the same reason.
        do {
            let text = try await runPhases(
                fileURL: fileURL,
                modelName: modelName,
                config: config,
                reporter: reporter
            )
            await reporter.finish()
            try writeOutput(text, to: config.outputPath)
        } catch {
            await reporter.finish()
            throw error
        }
    }

    /// Runs the three timed phases, reporting progress, and returns the transcript.
    private func runPhases(
        fileURL: URL,
        modelName: String,
        config: TranscribeConfig,
        reporter: TerminalProgressReporter
    ) async throws -> String {
        // 1. Load the model. Length is unknowable up front (CoreML/ANE
        //    compilation dominates), so this phase is indeterminate.
        let engine = CompositeTranscriptionEngine(
            engines: [WhisperService(), ParakeetService(), Qwen3ASRService(), VoxtralRealtimeService()]
        )
        if modelName == ModelInfo.KnownID.parakeetV3,
           let code = config.languageCode,
           !ParakeetService.canEnforceLanguage(code) {
            await reporter.log(
                "warning: Parakeet cannot force --language \(code). It may switch languages "
                    + "mid-recording. Use a Whisper model (for example large-v3) to fix the language."
            )
        }

        await reporter.begin(.loadingModel(modelName))
        try await engine.loadModel(modelName)
        await reporter.endPhase()

        // 2. Decode. Total is known from the container metadata.
        let decoder = AudioFileDecoder()
        let meta = try await decoder.metadata(for: fileURL)

        // Handlers are fetched after begin() so they carry that phase's
        // generation tag; an event from the previous phase is then discarded
        // rather than being mistaken for a position in this one.
        await reporter.begin(.decoding, total: meta.duration)
        let samples = try await decoder.decode(
            fileURL: fileURL,
            onProgress: await reporter.decodeHandler()
        )
        let audioSeconds = Double(samples.count) / 16_000.0
        await reporter.endPhase(detail: "\(formatClock(audioSeconds)) of audio")

        // 3. Transcribe the full buffer and let the engine handle its own
        //    chunking. Both WhisperKit and Parakeet have built-in chunk
        //    processors with proper overlap, context windows, and token
        //    deduplication that produce significantly better results than naive
        //    external chunking.
        let language: TranscriptionLanguage = config.languageCode
            .map { .specific(code: $0) } ?? .autoDetect

        await reporter.begin(.transcribing, total: audioSeconds)
        let result = try await engine.transcribe(
            samples,
            language: language,
            onProgress: await reporter.transcriptionHandler()
        )
        await reporter.endPhase()

        return result.text
    }

    /// Whether third-party SDK logging on stderr should be redirected away.
    ///
    /// `--verbose` opts into seeing it; `--quiet` overrides that, since a flag
    /// promising to suppress all stderr output must beat one asking for more.
    static func shouldSuppressSDKLogs(verbose: Bool, quiet: Bool) -> Bool {
        !verbose || quiet
    }

    /// Resolves the effective rendering style.
    ///
    /// `--quiet` beats everything. Otherwise a TTY gets the interactive line; a
    /// non-TTY gets plain periodic lines only when the user asked for output
    /// explicitly (`--progress always`) or is running `--verbose`, so piping
    /// stderr to a file doesn't fill it with progress by default.
    static func progressStyle(
        preference: ProgressPreference,
        quiet: Bool,
        verbose: Bool,
        output: ProgressOutput
    ) -> ProgressStyle {
        if quiet || preference == .never { return .silent }
        if output.isTTY { return .interactive }
        switch preference {
        case .always: return .plainLines
        case .auto: return verbose ? .plainLines : .silent
        case .never: return .silent
        }
    }

    // MARK: - Model Discovery

    func resolveModel(_ explicitName: String?) throws -> String {
        let downloadedModels = try discoverDownloadedModels()
        guard !downloadedModels.isEmpty else {
            throw CLIError.noDownloadedModels(searched: ModelPaths.models.path)
        }
        // The GUI's active model is only read when no explicit name is given.
        let active = explicitName == nil ? try guiDefaultsString(forKey: "activeModelName") : nil
        return try Self.resolve(explicitName, among: downloadedModels, activeModel: active)
    }

    /// Picks the model to use from `downloadedModels`. An explicit name may be
    /// an alias; otherwise the GUI's active model is used when it is downloaded.
    static func resolve(
        _ explicitName: String?,
        among downloadedModels: [DownloadedModelInfo],
        activeModel: String?
    ) throws -> String {
        if let requested = explicitName {
            let name = ModelInfo.canonicalID(for: requested)
            guard downloadedModels.contains(where: { $0.name == name }) else {
                throw CLIError.modelNotFound(
                    requested,
                    available: downloadedModels.map { displayName(for: $0.name) }
                )
            }
            return name
        }

        if let activeModel, downloadedModels.contains(where: { $0.name == activeModel }) {
            return activeModel
        }

        throw CLIError.noActiveModel
    }

    func discoverDownloadedModels() throws -> [DownloadedModelInfo] {
        let fm = FileManager.default
        let modelsDir = ModelPaths.models

        // Existence only distinguishes "never set up" from "set up but
        // unreadable". It is not a permission check: `fileExists` uses stat(),
        // which succeeds even when enumeration is refused.
        guard fm.fileExists(atPath: modelsDir.path) else {
            throw CLIError.noModelsDirectory(path: modelsDir.path)
        }

        // Single authoritative read of the models directory. Reused by the
        // Parakeet V3 scan below so the directory is not read twice, and so a
        // permission denial is detected in exactly one place.
        let entries = try readDirectory(modelsDir, describedAs: "Wispr's model directory")

        var results = [DownloadedModelInfo]()

        // Scan Whisper models: <models>/argmaxinc/whisperkit-coreml/<variant>/
        // An absent directory is legitimate on a Parakeet-only install, so
        // existence is checked first and only the read itself is strict.
        let whisperDir = ModelPaths.whisperModels
        if fm.fileExists(atPath: whisperDir.path) {
            let variants = try readDirectory(
                whisperDir,
                describedAs: "Wispr's Whisper model directory"
            )
            for variant in variants where !variant.hasPrefix(".") {
                let variantURL = whisperDir.appendingPathComponent(variant)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: variantURL.path, isDirectory: &isDir), isDir.boolValue {
                    // Extract model name from variant directory name
                    // e.g. "openai_whisper-large-v3" → "large-v3"
                    let modelName = extractWhisperModelName(from: variant)
                    let size = directorySize(at: variantURL)
                    results.append(DownloadedModelInfo(
                        name: modelName,
                        sizeOnDisk: size,
                        path: variantURL
                    ))
                }
            }
        }

        // Scan Parakeet V3 models: directories matching "parakeet-tdt-*-v3*"
        // The SDK leaf name varies by FluidAudio version (e.g. "parakeet-tdt-0.6b-v3").
        for entry in entries where entry.hasPrefix("parakeet-tdt-") && entry.contains("v3") {
            let entryURL = modelsDir.appendingPathComponent(entry)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: entryURL.path, isDirectory: &isDir), isDir.boolValue {
                let size = directorySize(at: entryURL)
                results.append(DownloadedModelInfo(
                    name: "parakeet-v3",
                    sizeOnDisk: size,
                    path: entryURL
                ))
                break // Only one V3 model
            }
        }

        // Scan Parakeet EOU model
        let eouPath = ModelPaths.parakeetEou
        if fm.fileExists(atPath: eouPath.path) {
            let size = directorySize(at: eouPath)
            results.append(DownloadedModelInfo(name: "parakeet-eou-160ms", sizeOnDisk: size, path: eouPath))
        }

        // Scan Qwen3-ASR models
        for model in Qwen3ASRService.downloadedModels() {
            results.append(DownloadedModelInfo(
                name: model.id,
                sizeOnDisk: directorySize(at: model.directory),
                path: model.directory
            ))
        }

        // Scan Voxtral models
        for model in VoxtralRealtimeService.downloadedModels() {
            results.append(DownloadedModelInfo(
                name: model.id,
                sizeOnDisk: directorySize(at: model.directory),
                path: model.directory
            ))
        }

        return results
    }

    /// Lists a directory, converting any failure into a `CLIError.unreadable`
    /// that names the subject and carries the resolved path.
    private func readDirectory(_ url: URL, describedAs what: String) throws -> [String] {
        do {
            return try FileAccess.readDirectory(at: url)
        } catch let error as FileReadError {
            throw CLIError.unreadable(what: what, error: error)
        }
    }

    private func extractWhisperModelName(from variant: String) -> String {
        // WhisperKit variant directories are like "openai_whisper-large-v3"
        // Strip the "openai_whisper-" prefix to get the model name
        if let range = variant.range(of: "openai_whisper-") {
            return String(variant[range.upperBound...])
        }
        return variant
    }

    private func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    // MARK: - List Models

    /// A model name followed by its short aliases, e.g. `x (alias: turbo)`.
    static func displayName(for name: String) -> String {
        let aliases = ModelInfo.aliases(for: name)
        return aliases.isEmpty ? name : "\(name) (alias: \(aliases.joined(separator: ", ")))"
    }

    /// One `--list-models` line. The first tab-separated column is always the
    /// bare model ID, so `cut -f1` output can be passed to `--model`. Aliases,
    /// when the model has any, are in a trailing column.
    static func listLine(for model: DownloadedModelInfo, isActive: Bool) -> String {
        let sizeMB = Double(model.sizeOnDisk) / 1_000_000
        let active = isActive ? " (active)" : ""
        var line = "\(model.name)\t\(String(format: "%.0f", sizeMB)) MB\(active)"
        let aliases = ModelInfo.aliases(for: model.name)
        if !aliases.isEmpty {
            line += "\taliases: \(aliases.joined(separator: ", "))"
        }
        return line
    }

    func doListModels() throws {
        let models = try discoverDownloadedModels()
        if models.isEmpty {
            throw CLIError.noDownloadedModels(searched: ModelPaths.models.path)
        }

        let activeModel = try guiDefaultsString(forKey: "activeModelName")

        for model in models {
            print(Self.listLine(for: model, isActive: model.name == activeModel))
        }
    }

    // MARK: - GUI Defaults

    /// Reads a string value from the GUI app's UserDefaults plist.
    /// Uses `ModelPaths.guiDefaultsPlist` which resolves to the sandboxed
    /// container plist when running outside the sandbox (CLI).
    ///
    /// An absent or malformed plist means "active model unknown" and returns
    /// `nil`. A permission denial throws, because it is the same root cause as
    /// an unreadable model directory and deserves the same guidance rather than
    /// degrading into a misleading "no active model" message.
    private func guiDefaultsString(forKey key: String) throws -> String? {
        let url = ModelPaths.guiDefaultsPlist

        // Absent is a normal state: the GUI may never have launched. This does
        // not mask a denial, since `fileExists` succeeds on protected paths.
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            guard FileAccess.isPermissionDenied(error) else { return nil }
            throw CLIError.unreadable(
                what: "Wispr's preferences file",
                error: FileReadError(path: url.path, failure: .permissionDenied)
            )
        }

        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist[key] as? String
    }

    // MARK: - Output Helpers

    func printStderr(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    /// Redirects stderr to /dev/null to suppress third-party SDK logging.
    /// Returns the saved file descriptor to pass to `restoreStderr`.
    @discardableResult
    private func suppressStderr() -> Int32 {
        let saved = dup(STDERR_FILENO)
        let devNull = open("/dev/null", O_WRONLY)
        if devNull >= 0 {
            dup2(devNull, STDERR_FILENO)
            close(devNull)
        }
        return saved
    }

    /// Restores stderr from a previously saved file descriptor.
    private func restoreStderr(_ saved: Int32) {
        guard saved >= 0 else { return }
        dup2(saved, STDERR_FILENO)
        close(saved)
    }

    private func writeOutput(_ text: String, to outputPath: String?) throws {
        if let outputPath {
            try text.write(toFile: outputPath, atomically: true, encoding: .utf8)
        } else {
            print(text)
        }
    }
}
