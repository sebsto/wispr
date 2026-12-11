//
//  StateManager.swift
//  wispr
//
//  Central coordinator managing application state transitions.
//  Orchestrates all services and drives UI state.
//  Requirements: 1.1, 1.2, 2.1, 2.2, 3.1, 3.3, 3.4, 4.1, 4.3, 4.4, 9.3, 12.1, 12.5
//

import WisprCore
import Foundation
import Observation
import Accessibility
import os

/// The central coordinator for the Wispr application.
///
/// `StateManager` owns the application state machine and orchestrates all services.
/// It is `@MainActor` isolated because it drives UI updates, and uses `@Observable`
/// (Observation framework) so SwiftUI views react to state changes automatically.
///
/// **Validates Requirements**: 1.1 (hotkey → recording), 1.2 (hotkey release → end),
/// 3.6 (processing state), 9.3 (overlay state), 12.1 (error handling),
/// 12.5 (concurrent recording prevention)
@MainActor
@Observable
final class StateManager {
    // MARK: - Published State

    /// Current application state driving UI updates.
    var appState: AppStateType = .loading

    /// Current error message displayed to the user, if any.
    var errorMessage: String?

    /// Active transcription language mode.
    var currentLanguage: TranscriptionLanguage = .autoDetect

    /// Audio level stream for the RecordingOverlay to consume.
    /// Set when recording begins, nil when idle.
    var audioLevelStream: AsyncStream<Float>?

    /// Optional custom text shown in the processing overlay.
    /// When nil, the overlay shows the default "Processing..." label.
    var processingStatusText: String?

    // MARK: - Dependencies

    private let audioEngine: any AudioCapturing
    private let whisperService: any TranscriptionEngine
    private let textInsertionService: any TextInserting
    private let textCorrectionService: any TextCorrecting
    private let hotkeyMonitor: HotkeyMonitor
    private let permissionManager: PermissionManager
    private let settingsStore: SettingsStore
    private let soundFeedback: SoundFeedbackService

    /// Task for auto-dismissing error state after timeout.
    private var errorDismissTask: Task<Void, Never>?

    /// Task for observing settings changes to sync language mode.
    private var languageSyncTask: Task<Void, Never>?

    /// Task for monitoring end-of-utterance detection in hands-free mode.
    private var eouMonitoringTask: Task<Void, Never>?

    /// Key-up can arrive while the microphone is still starting.
    private var recordingStartTask: Task<AsyncStream<Float>, Error>?

    // MARK: - Initialization

    /// Creates a new StateManager with all required service dependencies.
    ///
    /// - Parameters:
    ///   - audioEngine: The audio capture engine.
    ///   - whisperService: The on-device transcription engine.
    ///   - textInsertionService: The text insertion service.
    ///   - textCorrectionService: The AI text correction service.
    ///   - hotkeyMonitor: The global hotkey monitor.
    ///   - permissionManager: The permission manager.
    ///   - settingsStore: The persistent settings store.
    init(
        audioEngine: any AudioCapturing,
        whisperService: any TranscriptionEngine,
        textInsertionService: any TextInserting,
        textCorrectionService: any TextCorrecting,
        hotkeyMonitor: HotkeyMonitor,
        permissionManager: PermissionManager,
        settingsStore: SettingsStore
    ) {
        self.audioEngine = audioEngine
        self.whisperService = whisperService
        self.textInsertionService = textInsertionService
        self.textCorrectionService = textCorrectionService
        self.hotkeyMonitor = hotkeyMonitor
        self.permissionManager = permissionManager
        self.settingsStore = settingsStore
        self.soundFeedback = SoundFeedbackService(settingsStore: settingsStore)

        // Sync language from persisted settings
        self.currentLanguage = settingsStore.languageMode

        // Wire hotkey callbacks to state machine methods
        setupHotkeyCallbacks()

        // Observe settings changes to keep language in sync
        // Requirement 16.9: Language changes during idle apply to next recording
        startLanguageSync()
    }

    // MARK: - Language Sync

    /// Observes `settingsStore.languageMode` and syncs to `currentLanguage`.
    ///
    /// This ensures that language changes made from SettingsView (which only
    /// updates `settingsStore`) are reflected in `currentLanguage` used during
    /// transcription.
    ///
    /// **Validates**: Requirement 16.9
    private func startLanguageSync() {
        languageSyncTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let mode = self.settingsStore.languageMode
                if self.currentLanguage != mode {
                    self.currentLanguage = mode
                }
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.settingsStore.languageMode
                    } onChange: {
                        continuation.resume()
                    }
                }
            }
        }
    }

    // MARK: - Hotkey Wiring

    /// Connects HotkeyMonitor events to the state machine.
    ///
    /// **Validates**: Requirement 1.1 (hotkey down → begin recording),
    /// Requirement 1.2 (hotkey up → end recording)
    private func setupHotkeyCallbacks() {
        hotkeyMonitor.onHotkeyDown = { [weak self] in
            guard let self else { return }
            Log.stateManager.info("Dictation hotkey pressed")
            Task { @MainActor in
                if self.settingsStore.handsFreeMode {
                    await self.toggleRecording()
                } else {
                    await self.beginRecording()
                }
            }
        }

        hotkeyMonitor.onHotkeyUp = { [weak self] in
            guard let self else { return }
            Log.stateManager.info("Dictation hotkey released")
            Task { @MainActor in
                if !self.settingsStore.handsFreeMode {
                    await self.endRecording()
                }
                // In hands-free mode, key-up is intentionally ignored.
            }
        }
    }

    // MARK: - Hands-Free Toggle

    /// Toggles recording state for hands-free mode.
    /// If idle, starts recording (with EOU monitoring when supported).
    /// If recording, stops recording.
    /// If in error state, dismisses the error and starts a new recording (issue #52).
    /// Ignores calls during .loading or .processing states.
    func toggleRecording() async {
        switch appState {
        case .idle:
            await beginRecording()
        case .recording:
            cancelEouMonitoring()
            await endRecording()
        case .loading, .processing:
            break
        case .error:
            // Issue #52: dismiss error and start new recording
            await resetToIdle()
            await beginRecording()
        }
    }

    // MARK: - EOU Monitoring

    /// Checks if the active transcription engine supports EOU detection
    /// and, if so, starts a background task that monitors for end-of-utterance.
    private func startEouMonitoringIfSupported() async {
        let supportsEou = await whisperService.supportsEndOfUtteranceDetection()
        guard supportsEou else { return }

        eouMonitoringTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let resultStream = await self.whisperService.transcribeStream(
                    await self.audioEngine.captureStream,
                    language: self.currentLanguage
                )

                var finalResult: TranscriptionResult?
                for try await result in resultStream {
                    if result.isEndOfUtterance {
                        finalResult = result
                        break
                    }
                }

                guard let finalResult, !Task.isCancelled, self.appState == .recording else {
                    return
                }

                // Transition to .processing BEFORE the await so that a concurrent
                // endRecording() (from the user pressing the hotkey at the same
                // instant EOU fires) sees .processing and bails out via its
                // `guard appState == .recording` check.
                self.appState = .processing
                self.audioLevelStream = nil

                await self.audioEngine.cancelCapture()

                AccessibilityNotification.Announcement("Speech ended, processing")
                    .post()

                self.soundFeedback.play(.recordingStopped)

                await self.insertTranscribedText(
                    finalResult.text, detectedLanguage: finalResult.detectedLanguage)
            } catch {
                guard !Task.isCancelled else { return }
                Log.stateManager.warning("EOU monitoring failed: \(error.localizedDescription)")
            }
        }
    }

    /// Cancels any active EOU monitoring task.
    private func cancelEouMonitoring() {
        eouMonitoringTask?.cancel()
        eouMonitoringTask = nil
    }

    // MARK: - Filler Word Removal

    /// Removes filler words from transcribed text when the setting is enabled.
    func applyFillerWordRemoval(to text: String) -> String {
        guard settingsStore.removeFillerWords, !text.isEmpty else { return text }
        return FillerWordCleaner.clean(text)
    }

    // MARK: - Custom Vocabulary Correction

    /// Corrects mis-transcribed proper nouns against the user's custom vocabulary
    /// when the setting is enabled and the list is non-empty.
    ///
    /// The language used for phonetic matching is the configured one when pinned
    /// or specific. In auto-detect mode it uses an engine-reported language when
    /// available; engines such as Parakeet that do not report one use the
    /// corrector's English fallback.
    func applyVocabularyCorrection(to text: String, detectedLanguage: String? = nil) -> String {
        guard settingsStore.customVocabularyEnabled,
              !settingsStore.customVocabulary.isEmpty,
              !text.isEmpty else { return text }
        return VocabularyCorrector.correct(
            text,
            vocabulary: settingsStore.customVocabulary,
            languageCode: settingsStore.languageMode.languageCode ?? detectedLanguage
        )
    }

    // MARK: - AI Text Correction

    /// Applies AI text correction if enabled and available.
    /// Returns the corrected text, or the original text if disabled, unavailable, or on failure.
    private func applyAITextCorrection(to text: String) async -> String {
        guard settingsStore.aiTextCorrectionEnabled,
              textCorrectionService.availability == .available,
              !text.isEmpty else { return text }
        processingStatusText = "Correcting…"
        let corrected = await textCorrectionService.correctText(
            text,
            style: settingsStore.aiTextCorrectionStyle
        )
        processingStatusText = nil
        return corrected
    }

    // MARK: - Auto-Suffix & Auto-Send Helpers

    /// Applies optional suffix to transcribed text based on settings.
    ///
    /// Returns `text + autoSuffixText` when the feature is enabled and both
    /// strings are non-empty; otherwise returns the original text unchanged.
    ///
    /// **Validates**: Requirements 3.1, 3.2, 3.3
    func applyAutoSuffix(to text: String) -> String {
        guard settingsStore.autoSuffixEnabled,
              !text.isEmpty,
              !settingsStore.autoSuffixText.isEmpty else {
            return text
        }
        return text + settingsStore.autoSuffixText
    }

    /// Simulates Enter keystroke if auto-send is enabled.
    ///
    /// **Validates**: Requirements 5.6, 5.7
    func applyAutoSendEnter() {
        guard settingsStore.autoSendEnterEnabled else { return }
        textInsertionService.simulateEnterKey()
    }

    // MARK: - Post-Transcription Pipeline

    /// Shared post-transcription pipeline: applies suffix, inserts text,
    /// optionally sends Enter, announces to VoiceOver, and resets to idle.
    ///
    /// On insertion failure, copies the text to the clipboard as a fallback.
    ///
    /// Called by both `endRecording()` and the EOU handler to avoid duplication.
    ///
    /// **Validates**: Requirements 3.1, 3.2, 3.3, 3.4, 4.1, 4.3, 4.4, 5.6, 5.7, 5.9
    func insertTranscribedText(_ text: String, detectedLanguage: String? = nil) async {
        guard !text.isEmpty else {
            await resetToIdle()
            return
        }

        let cleaned = applyFillerWordRemoval(to: text)

        // If filler removal left the text empty, treat as empty transcription
        guard !cleaned.isEmpty else {
            await resetToIdle()
            return
        }

        // AI text correction step (after filler removal, before suffix)
        let corrected = await applyAITextCorrection(to: cleaned)

        // Custom vocabulary correction — runs after AI correction so it has the
        // final say on the spelling of known proper nouns.
        let vocabCorrected = applyVocabularyCorrection(to: corrected, detectedLanguage: detectedLanguage)

        let finalText = applyAutoSuffix(to: vocabCorrected)

        do {
            try await textInsertionService.insertText(finalText)

            applyAutoSendEnter()

            AccessibilityNotification.Announcement("Text inserted")
                .post()
            await resetToIdle()
        } catch {
            ClipboardService.copy(finalText)
            await handleError(
                .textInsertionFailed(
                    "Text insertion failed. The transcribed text has been copied to your clipboard for manual pasting."
                )
            )
        }
    }

    // MARK: - State Machine

    /// Begins a new recording session.
    ///
    /// Transitions from `.idle` to `.recording`, starts audio capture,
    /// and exposes the audio level stream for the overlay.
    ///
    /// **Validates**: Requirement 1.1, 2.1, 12.5 (concurrent recording prevention)
    func beginRecording() async {
        // Requirement 12.5: Prevent concurrent recording sessions.
        // Only allow starting a new recording from the idle state.
        // Ignore the request if already recording, processing, or still loading.
        // Issue #52: If in error state, dismiss the error and proceed.
        if case .error = appState {
            await resetToIdle()
        }
        guard appState == .idle else {
            if appState == .loading {
                Log.stateManager.debug("beginRecording — still loading, ignoring hotkey")
            }
            return
        }

        // Check permissions before starting
        // If microphone permission is not determined, request it first
        if permissionManager.microphoneStatus == .notDetermined {
            Log.stateManager.debug("beginRecording — microphone permission not determined, requesting...")
            let granted = await permissionManager.requestMicrophoneAccess()
            if !granted {
                Log.stateManager.warning("beginRecording — microphone permission denied by user")
                // User just denied in the dialog - show error but don't open Settings yet
                // They just saw the dialog, so they know what happened
                appState = .error("Microphone access denied")
                errorMessage = "Microphone access denied"
                
                // Auto-dismiss after 3 seconds
                errorDismissTask?.cancel()
                errorDismissTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    await self?.resetToIdle()
                }
                return
            }
        }
        
        // Now check if all permissions are granted
        guard permissionManager.allPermissionsGranted else {
            Log.stateManager.warning("beginRecording — permissions not granted, aborting")
            // Permission was previously denied — open the appropriate System Settings pane
            if permissionManager.microphoneStatus == .denied {
                await handleError(.microphonePermissionDenied)
            } else {
                await handleError(.accessibilityPermissionDenied)
            }
            return
        }

        Log.stateManager.debug("beginRecording — transitioning .idle → .recording")

        // Transition to recording state
        appState = .recording
        errorMessage = nil

        let deviceUID = settingsStore.selectedAudioDeviceUID
        let audioEngine = self.audioEngine
        let startTask = Task {
            // Requirement 8.2: Use the user's selected input device.
            // Always set the device (including nil) so a previously-selected
            // device doesn't persist when the user switches back to "System Default".
            // A saved device that is no longer available is an error, not a silent
            // fallback to the system default.
            if let deviceUID {
                guard let deviceID = await audioEngine.deviceIDForUID(deviceUID) else {
                    Log.stateManager.error("beginRecording — selected device UID '\(deviceUID)' not found")
                    throw WisprError.audioRecordingFailed("Selected microphone is unavailable")
                }
                try await audioEngine.setInputDevice(deviceID)
            } else {
                try await audioEngine.setInputDevice(nil)
            }

            // Surface unrecoverable mid-recording failures (e.g. repeated Bluetooth
            // profile switches) instead of leaving a silent .recording session.
            await audioEngine.setOnCaptureFailure { [weak self] error in
                await self?.handleCaptureFailure(error)
            }

            // Requirement 2.1: Start audio capture
            return try await audioEngine.startCapture()
        }
        recordingStartTask = startTask

        do {
            let levelStream = try await startTask.value
            guard appState == .recording else { return }
            audioLevelStream = levelStream
            // The ready cue must follow microphone startup, never precede it.
            soundFeedback.play(.recordingStarted)
            AccessibilityNotification.Announcement("Recording started").post()
            // Start EOU monitoring only in hands-free mode.
            // Push-to-talk users control duration by holding the key,
            // so auto-stopping on silence would be unexpected.
            if settingsStore.handsFreeMode {
                await startEouMonitoringIfSupported()
            }
        } catch is CancellationError {
            // The hotkey was released before capture finished starting; endRecording()
            // already handled the (empty) session.
            Log.stateManager.debug("beginRecording — capture cancelled before it started")
        } catch let error as WisprError {
            if appState == .recording { await handleError(error) }
        } catch {
            if appState == .recording {
                await handleError(.audioRecordingFailed(error.localizedDescription))
            }
        }
    }

    /// Called by AudioEngine when an active capture cannot be recovered.
    private func handleCaptureFailure(_ error: WisprError) async {
        guard appState == .recording else { return }
        await handleError(error)
    }

    /// Ends the current recording session.
    ///
    /// Stops audio capture, transitions to `.processing`, runs transcription,
    /// inserts text, then returns to `.idle`.
    ///
    /// **Validates**: Requirement 1.2, 2.2, 3.1, 3.3, 3.4, 4.1, 4.3, 4.4
    ///
    /// ## Privacy (Requirements 11.1–11.4)
    ///
    /// The end-to-end flow preserves privacy at every step:
    /// 1. `AudioEngine.stopCapture()` returns in-memory audio samples and
    ///    immediately clears its internal buffer — no temp files are created.
    /// 2. `WhisperService.transcribe()` processes audio entirely on-device
    ///    via WhisperKit/CoreML — no network calls.
    /// 3. `TextInsertionService.insertText()` inserts text at the cursor and
    ///    discards it — no logging or persistence of transcribed content.
    /// 4. The local `audioSamples` and `result` variables are released when
    ///    this method returns, leaving no residual data in memory.
    func endRecording() async {
        // Only end if we're actually recording
        guard appState == .recording else { return }

        // Claim this release before suspending, so another release cannot stop
        // the same session twice. Wait for startup rather than stopping an
        // engine that has not started yet and stranding the new recording.
        appState = .processing
        do {
            _ = try await recordingStartTask?.value
        } catch {
            await handleError(.audioRecordingFailed(error.localizedDescription))
            return
        }
        recordingStartTask = nil

        // Cancel any active EOU monitoring so it doesn't race with this path
        cancelEouMonitoring()

        // Keep the end of the last word and the final hardware buffer when the
        // user releases the hotkey while still finishing a syllable.
        try? await Task.sleep(for: .milliseconds(200))

        // Requirement 2.2: Stop capture and get audio samples
        let audioSamples = await audioEngine.stopCapture()
        audioLevelStream = nil

        Log.stateManager.debug("endRecording — received \(audioSamples.count) samples from stopCapture()")

        soundFeedback.play(.recordingStopped)

        // Requirement 17.3, 17.11: Announce state change to assistive technologies
        AccessibilityNotification.Announcement("Processing speech")
            .post()

        // Guard against empty audio
        guard !audioSamples.isEmpty else {
            Log.stateManager.debug("endRecording — audio samples empty, returning to idle")
            await resetToIdle()
            return
        }

        do {
            // Requirement 3.1, 3.3: Transcribe audio
            let result = try await whisperService.transcribe(
                audioSamples,
                language: currentLanguage
            )

            #if DEBUG
            let preview = String(result.text.prefix(50))
            Log.stateManager.debug("endRecording — transcription: \"\(preview, privacy: .private)\" (len=\(result.text.count))")
            #endif

            await insertTranscribedText(result.text, detectedLanguage: result.detectedLanguage)

        } catch WisprError.emptyTranscription {
            // Requirement 3.4: Empty transcription — notify user and return to idle
            await handleError(.emptyTranscription)
        } catch let error as WisprError {
            await handleError(error)
        } catch {
            await handleError(.transcriptionFailed(error.localizedDescription))
        }
    }

    /// Handles an error by transitioning to the error state.
    ///
    /// Displays the error message and automatically returns to `.idle`
    /// after ~5 seconds.
    ///
    /// For permission errors, also opens System Settings to help the user fix the issue.
    ///
    /// **Validates**: Requirement 12.1
    func handleError(_ error: WisprError) async {
        Log.stateManager.error("handleError — \(error.localizedDescription)")

        // Cancel any pending audio capture
        await audioEngine.cancelCapture()
        audioLevelStream = nil

        let message = error.localizedDescription
        appState = .error(message)
        errorMessage = message

        // Requirement 17.3, 17.11: Announce error to assistive technologies
        AccessibilityNotification.Announcement("Error: \(message)")
            .post()
        
        // For permission errors, open System Settings to help user fix the issue
        // (We only reach here if permission was already denied, since .notDetermined
        // is handled in beginRecording() by requesting permission first)
        switch error {
        case .microphonePermissionDenied:
            permissionManager.openMicrophoneSettings()
        case .accessibilityPermissionDenied:
            permissionManager.openAccessibilitySettings()
        default:
            break
        }

        // Cancel any existing error dismiss timer
        errorDismissTask?.cancel()

        // Requirement 12.1: Auto-dismiss error after ~5 seconds
        errorDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return // Cancelled
            }
            guard let self else { return }
            // Only reset if still in error state (user may have already dismissed)
            if case .error = self.appState {
                await self.resetToIdle()
            }
        }
    }

    /// Resets the application to the idle state.
    ///
    /// Cleans up any active recording or processing and returns to `.idle`.
    ///
    /// **Validates**: Requirement 12.1
    func resetToIdle() async {
        errorDismissTask?.cancel()
        errorDismissTask = nil
        cancelEouMonitoring()
        recordingStartTask = nil
        appState = .idle
        errorMessage = nil
        audioLevelStream = nil
    }
    
    /// Marks the app as ready after model loading completes.
    /// Transitions from `.loading` to `.idle`.
    func markAsReady() {
        if appState == .loading {
            appState = .idle
            Log.stateManager.debug("markAsReady — app ready for dictation")
        }
    }

    // MARK: - Onboarding model

    /// What onboarding must do to get its default model ready.
    enum OnboardingModelResolution: Equatable {
        /// The model is loaded and saved as the active model.
        case ready
        /// The model must be downloaded first.
        case needsDownload(ModelInfo)
        /// Setup failed; the message is shown to the user.
        case failed(String)
    }

    /// Gets onboarding's default model (Parakeet V3) ready.
    ///
    /// A model already on disk is loaded and made active. Otherwise the caller
    /// is told to download it, then calls `markModelActive(_:)`.
    func resolveOnboardingModel() async -> OnboardingModelResolution {
        let models = await whisperService.availableModels()
        guard let model = models.first(where: { $0.id == ModelInfo.KnownID.parakeetV3 }) else {
            return .failed("Could not find Parakeet V3 model. Please restart the app and try again.")
        }

        switch await whisperService.modelStatus(model.id) {
        case .active:
            markModelActive(model.id)
            return .ready
        case .downloaded:
            do {
                try await whisperService.loadModel(model.id)
            } catch {
                return .failed("Failed to load model: \(error.localizedDescription)")
            }
            markModelActive(model.id)
            return .ready
        default:
            return .needsDownload(model)
        }
    }

    /// Saves `modelId` as the active model after it was downloaded and loaded.
    func markModelActive(_ modelId: String) {
        settingsStore.activeModelName = modelId
    }

    /// The model being activated from Settings, or `nil` when none is.
    private(set) var activatingModelName: String?

    /// The model the Settings picker shows: the one being activated, else the
    /// active one.
    var displayedModelName: String {
        activatingModelName ?? settingsStore.activeModelName
    }

    /// Starts activating a model chosen in Settings.
    ///
    /// The switch is owned here rather than by the view, so closing Settings
    /// or switching sidebar sections does not cancel it half way. A choice
    /// made while another activation runs is ignored.
    func requestModelActivation(_ modelName: String) {
        guard !modelName.isEmpty,
              modelName != settingsStore.activeModelName,
              activatingModelName == nil else { return }
        activatingModelName = modelName
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activatingModelName = nil }
            do {
                try await self.switchActiveModel(to: modelName)
            } catch {
                Log.stateManager.error(
                    "requestModelActivation — failed to activate '\(modelName)': \(error.localizedDescription)")
            }
        }
    }

    /// Switches the active transcription model.
    ///
    /// Unloads the current model, loads the new one, and persists the choice.
    /// Used by both SettingsView and ModelManagementView.
    ///
    /// - Parameter modelName: The model ID to switch to.
    /// - Throws: Propagates errors from the transcription engine.
    func switchActiveModel(to modelName: String) async throws {
        guard modelName != settingsStore.activeModelName else { return }
        Log.stateManager.debug("switchActiveModel — switching to '\(modelName)'")
        try await whisperService.switchModel(to: modelName)
        settingsStore.activeModelName = modelName
        Log.stateManager.debug("switchActiveModel — '\(modelName)' active")
    }

    /// Loads the persisted active model at startup.
    ///
    /// Transitions `.loading` → `.idle` on success, or `.loading` → `.error` → `.idle`
    /// on failure (auto-dismisses after 5 seconds so the app remains usable).
    func loadActiveModel() async {
        let modelName = settingsStore.activeModelName
        guard !modelName.isEmpty else {
            markAsReady()
            return
        }
        appState = .loading
        do {
            Log.stateManager.debug("loadActiveModel — loading '\(modelName)'")
            try await whisperService.loadModel(modelName)
            Log.stateManager.debug("loadActiveModel — '\(modelName)' loaded successfully")
            if permissionManager.microphoneStatus == .authorized,
               settingsStore.selectedAudioDeviceUID == nil {
                await audioEngine.prepareCapture()
            }
            markAsReady()
        } catch {
            Log.stateManager.error("loadActiveModel — failed to load '\(modelName)': \(error.localizedDescription)")
            appState = .error("Failed to load model — open Model Management to fix")
            errorMessage = "Failed to load model — open Model Management to fix"
            // Auto-dismiss to idle after 5 seconds so the app remains usable
            try? await Task.sleep(for: .seconds(5))
            if case .error = appState {
                appState = .idle
                errorMessage = nil
            }
        }
    }
}
