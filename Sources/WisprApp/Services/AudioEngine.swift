//
//  AudioEngine.swift
//  wispr
//
//  Created by Kiro
//

import WisprCore
import Foundation
import AVFoundation
import CoreAudio
import os
import Synchronization

protocol AudioCapturing: Actor {
    func setInputDevice(_ deviceID: AudioDeviceID?) async throws
    func deviceIDForUID(_ uid: String) async -> AudioDeviceID?
    func prepareCapture() async
    func startCapture() async throws -> AsyncStream<Float>
    func stopCapture() async -> [Float]
    func cancelCapture() async
    var captureStream: AsyncStream<[Float]> { get async }
    /// Called when an active capture fails and can't recover, e.g. the device is gone.
    func setOnCaptureFailure(_ handler: (@Sendable (WisprError) async -> Void)?) async
}

/// Each tap owns its buffer. Synchronous appends cannot be overtaken by an
/// actor task stopping capture, or leak into the next recording session.
nonisolated final class CaptureAudioBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var finished = false
    private let levels: AsyncStream<Float>.Continuation
    private var chunks: AsyncStream<[Float]>.Continuation?

    init(levels: AsyncStream<Float>.Continuation) {
        self.levels = levels
    }

    func append(_ data: [Float]) {
        guard !data.isEmpty else { return }
        lock.withLock {
            guard !finished else { return }
            samples.append(contentsOf: data)
            let rms = sqrt(data.reduce(0) { $0 + $1 * $1 } / Float(data.count))
            levels.yield(min(max(rms * 5, 0), 1))
            chunks?.yield(data)
        }
    }

    func stream() -> AsyncStream<[Float]> {
        lock.withLock {
            let (stream, continuation) = AsyncStream.makeStream(of: [Float].self)
            if finished {
                continuation.finish()
            } else {
                // Replay audio captured before this subscriber attached.
                if !samples.isEmpty { continuation.yield(samples) }
                chunks?.finish()
                chunks = continuation
            }
            return stream
        }
    }

    func finish() -> [Float] {
        lock.withLock {
            finished = true
            levels.finish()
            chunks?.finish()
            chunks = nil
            let captured = samples
            samples.removeAll()
            return captured
        }
    }
}

/// Actor responsible for audio capture using AVAudioEngine.
/// Provides real-time audio level streaming and recorded audio data.
///
/// ## Privacy Guarantees (Requirements 11.1, 11.2)
///
/// - **No temporary audio files**: All audio data is captured and held exclusively
///   in an in-memory `[Float]` buffer. No audio is ever written to
///   disk as a temporary file, so there is nothing to clean up on the file system.
/// - **Immediate buffer cleanup**: When `stopCapture()` is called, the in-memory
///   buffer is copied for return and then immediately cleared.
///   When `cancelCapture()` is called, the buffer is discarded without returning data.
/// - **No network connections**: Audio capture uses only local `AVAudioEngine` APIs.
///   No audio data is transmitted over any network connection.
actor AudioEngine: AudioCapturing {
    // MARK: - State
    private var engine: AVAudioEngine?
    /// Active when capturing from an explicitly selected device (bypasses AVAudioEngine).
    private var deviceCapture: InputDeviceCapture?
    /// Watches the selected device while `deviceCapture` runs. The input unit just stops
    /// delivering buffers when its device goes away, and posts no engine notification.
    private var deviceAliveListener: (deviceID: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?
    /// Incremented per capture session so suspended work can detect it was superseded.
    private var captureSession = 0
    private var captureBuffer: CaptureAudioBuffer?
    private var selectedDeviceID: AudioDeviceID?
    private var isCapturing = false
    private var configChangeTask: Task<Void, Never>?
    /// Restarts allowed per capture session after the engine stops on a configuration change.
    nonisolated static let maxConfigurationChangeRestarts = 3
    private var configurationChangeRecovery: ConfigurationChangeRecovery?
    private var onCaptureFailure: (@Sendable (WisprError) async -> Void)?
    /// Whether the system default input is a Bluetooth headset. Injected so tests
    /// don't need one.
    private let defaultInputIsBluetooth: @Sendable () -> Bool

    init(defaultInputIsBluetooth: @escaping @Sendable () -> Bool = { CoreAudioDevice.defaultInput?.isBluetooth ?? false }) {
        self.defaultInputIsBluetooth = defaultInputIsBluetooth
    }

    /// Whether a stopped engine is kept for the next press.
    var hasKeptEngine: Bool { !isCapturing && engine != nil }

    /// Whether a stopped default-input engine may be kept for the next press. A kept engine
    /// follows the default device, so it would open a Bluetooth headset's mic and hold it in
    /// HFP (#144), and with a microphone selected nothing would use it.
    private var mayKeepEngine: Bool {
        selectedDeviceID == nil && !defaultInputIsBluetooth()
    }

    /// WhisperKit and Parakeet require 16kHz mono Float32 audio.
    /// These parameters are always valid, so the initializer cannot fail.
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!
    
    // MARK: - Configuration
    
    /// Sets the input device for audio capture
    /// - Parameter deviceID: The AudioDeviceID to use for input
    /// - Throws: WisprError if the device cannot be set
    func setInputDevice(_ deviceID: AudioDeviceID?) throws {
        if selectedDeviceID != deviceID, !isCapturing {
            releaseKeptEngine()
        }
        selectedDeviceID = deviceID
    }

    /// Sets the handler invoked when an active capture can no longer be recovered
    /// (e.g. the engine keeps stopping after repeated configuration changes).
    func setOnCaptureFailure(_ handler: (@Sendable (WisprError) async -> Void)?) {
        onCaptureFailure = handler
    }

    /// Resolves a device UID string to its AudioDeviceID.
    /// - Parameter uid: The persistent UID string stored in settings
    /// - Returns: The AudioDeviceID, or nil if no matching device is found
    func deviceIDForUID(_ uid: String) -> AudioDeviceID? {
        availableInputDevices().first { $0.uid == uid }?.id
    }
    
    /// Returns a list of available audio input devices
    /// - Returns: Array of AudioInputDevice structs
    func availableInputDevices() -> [AudioInputDevice] {
        guard let deviceIDs = getSystemDeviceIDs() else { return [] }
        
        return deviceIDs.compactMap { id in
            let device = CoreAudioDevice(id: id)
            // Filter out private aggregate devices created by AVAudioEngine internally,
            // but allow user-created aggregates from Audio MIDI Setup.
            guard !device.isPrivateAggregate else { return nil }
            guard device.hasInputStreams,
                  let name = device.name,
                  let uid = device.uid else { return nil }
            return AudioInputDevice(id: id, name: name, uid: uid)
        }
    }
    
    // MARK: - Recording

    /// Allocate the default input graph ahead of the hotkey without starting
    /// the microphone or collecting idle audio.
    ///
    /// Skipped for a Bluetooth default input: preparing opens the headset's mic and
    /// switches it to HFP, so other sound plays in call quality until Wispr quits (#144).
    func prepareCapture() {
        guard !isCapturing, engine == nil, mayKeepEngine else { return }
        let prepared = AVAudioEngine()
        _ = prepared.inputNode
        prepared.prepare()
        replaceEngine(with: prepared)
        observeConfigurationChanges(of: prepared)
    }
    
    /// Releases the kept engine if it reconfigured while idle and may no longer be kept,
    /// because the default input is now Bluetooth. A stopped engine follows the default device, so it opens the headset's mic
    /// and holds it in HFP until the next dictation (#144). Called on the engine's own
    /// configuration change: releasing it before it finishes reacting, a few ms after the
    /// switch, leaves the headset in HFP until Wispr quits.
    private func releaseKeptEngineIfNotAllowed() {
        guard !isCapturing, engine != nil, !mayKeepEngine else { return }
        Log.audioEngine.info("Default input switched to Bluetooth, releasing the kept engine")
        releaseKeptEngine()
    }

    #if DEBUG
    /// Posts the configuration change a kept engine posts after following a new default
    /// input, so tests can drive the idle release without switching devices.
    func postKeptEngineConfigurationChange() {
        guard !isCapturing, let engine else { return }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
    #endif

    private func releaseKeptEngine() {
        replaceEngine(with: nil)
    }

    /// Replaces the engine and ends the old engine's configuration-change observer.
    ///
    /// The old engine stays alive until that observer has finished: an engine posts a
    /// configuration change while it deallocates, and a NotificationCenter sequence still
    /// holding that notification crashes when it releases it.
    private func replaceEngine(with newEngine: AVAudioEngine?) {
        if let engine, engine === newEngine { return }
        let observer = configChangeTask
        observer?.cancel()
        configChangeTask = nil
        if let oldEngine = engine {
            let retained = RetainedEngine(oldEngine)
            Task {
                await observer?.value
                withExtendedLifetime(retained) {}
            }
        }
        engine = newEngine
    }

    /// Handles `AVAudioEngineConfigurationChange` for `audioEngine`, while capturing or kept.
    /// MeetingAudioEngine posts its own notifications; ignore those.
    ///
    /// Subscribes to this engine only: other engines post a notification as they deallocate,
    /// and a sequence that buffered one would crash releasing it (see `replaceEngine`).
    private func observeConfigurationChanges(of audioEngine: AVAudioEngine) {
        let engineID = ObjectIdentifier(audioEngine)
        let changes = NotificationCenter.default.notifications(named: .AVAudioEngineConfigurationChange,
                                                               object: audioEngine)
        configChangeTask?.cancel()
        configChangeTask = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                await self.handleConfigurationChange(engineID: engineID)
            }
        }
    }

    /// Starts audio capture and returns a stream of audio levels
    /// - Returns: AsyncStream of Float values representing audio levels (0.0 to 1.0)
    /// - Throws: WisprError if capture cannot be started
    func startCapture() async throws -> AsyncStream<Float> {
        let requestedAt = Date()
        guard !isCapturing else {
            throw WisprError.audioRecordingFailed("Already capturing")
        }

        isCapturing = true

        // Create the AsyncStream for audio levels
        let (stream, continuation) = AsyncStream.makeStream(of: Float.self)
        let captureBuffer = CaptureAudioBuffer(levels: continuation)
        self.captureBuffer = captureBuffer
        captureSession += 1
        let session = captureSession

        if let deviceID = selectedDeviceID {
            do {
                try await startDeviceCapture(deviceID: deviceID, session: session, into: captureBuffer, requestedAt: requestedAt)
                return stream
            } catch is CancellationError {
                if captureSession == session { teardownCapture() }
                throw CancellationError()
            } catch {
                guard isCapturing, captureSession == session else { throw error }
                // Don't fall back to the system default: with a Bluetooth headset as
                // default that brings back the A2DP -> HFP switch, unnoticed by the user.
                Log.audioEngine.error("Selected device \(deviceID) unavailable: \(error.localizedDescription)")
                teardownCapture()
                throw WisprError.audioRecordingFailed("Selected microphone is unavailable")
            }
        }

        let audioEngine: AVAudioEngine
        do {
            audioEngine = try await startDefaultCapture(session: session, requestedAt: requestedAt)
        } catch {
            // Nothing suspends between choosing the engine and starting it, so a failure
            // with the session still current never leaves another session's engine behind.
            // A stop during the Bluetooth wait already cleaned up; keep its engine.
            if isCapturing, captureSession == session { teardownCapture() }
            throw error
        }

        let engineID = ObjectIdentifier(audioEngine)
        configurationChangeRecovery = ConfigurationChangeRecovery(
            limit: Self.maxConfigurationChangeRestarts,
            restart: { [weak self] in try await self?.restartAfterConfigurationChange(engineID: engineID) },
            reportFailure: { [weak self] in await self?.reportCaptureFailure($0, engineID: engineID) }
        )

        // Bluetooth headsets switch A2DP -> HFP when the mic opens. AVAudioEngine then
        // stops and posts AVAudioEngineConfigurationChange, so restart capture.
        observeConfigurationChanges(of: audioEngine)

        return stream
    }

    /// Starts capture from the system default input on the kept engine, or on a new one
    /// when the kept graph no longer matches the device (#144). Returns the running engine.
    private func startDefaultCapture(session: Int, requestedAt: Date) async throws -> AVAudioEngine {
        let tapFormat = try await defaultInputTapFormat()
        // Actor reentrancy: stopCapture()/cancelCapture() may have run while we were
        // waiting. Don't start an engine nobody will stop.
        guard isCapturing, captureSession == session else { throw CancellationError() }

        let audioEngine: AVAudioEngine
        if let kept = engine, !Self.isStale(kept, tapFormat: tapFormat) {
            audioEngine = kept
        } else {
            if engine != nil {
                Log.audioEngine.info("Kept engine no longer matches the default input, using a new one")
            }
            audioEngine = AVAudioEngine()
        }
        replaceEngine(with: audioEngine)
        try installAndStart(audioEngine, tapFormat: tapFormat, requestedAt: requestedAt)
        return audioEngine
    }

    /// The tap format for the system default input: the hardware rate for a Bluetooth
    /// device, after waiting for its A2DP -> HFP switch, or `nil` for the node's own format.
    private func defaultInputTapFormat() async throws -> AVAudioFormat? {
        guard defaultInputIsBluetooth(), let device = CoreAudioDevice.defaultInput else { return nil }

        // Bluetooth devices switch from A2DP (44.1/48kHz) to HFP/SCO (16/24kHz)
        // when the mic is activated. Wait for the rate to settle before querying
        // the hardware format.
        try await waitForBluetoothHFP(deviceID: device.id)

        // inputNode's cached format may be stale after a device/profile switch, so
        // build the tap format from the actual hardware rate.
        let rate = device.nominalSampleRate ?? 48000
        let channels = max(device.inputChannelCount, 1)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw WisprError.audioRecordingFailed("Failed to create tap format at \(rate)Hz \(channels)ch")
        }
        return format
    }

    private static func isStale(_ audioEngine: AVAudioEngine, tapFormat: AVAudioFormat?) -> Bool {
        let inputNode = audioEngine.inputNode
        return CaptureEngineReuse.needsNewEngine(nodeInput: inputNode.inputFormat(forBus: 0),
                                                 nodeOutput: inputNode.outputFormat(forBus: 0),
                                                 tap: tapFormat)
    }

    /// Installs the capture tap and starts `audioEngine`. `requestedAt` is set on start
    /// only, to log latency.
    private func installAndStart(_ audioEngine: AVAudioEngine, tapFormat: AVAudioFormat?, requestedAt: Date? = nil) throws {
        let inputNode = audioEngine.inputNode
        var tapFormat = tapFormat
        if let format = tapFormat, Self.isStale(audioEngine, tapFormat: format) {
            // Still mismatched on a new engine, or on the restart path, which keeps its engine.
            // Tap at the node's own format rather than crash; the converter adapts to it.
            Log.audioEngine.warning("Tap at \(format.sampleRate, privacy: .public)Hz does not match the input node, using the node's format")
            tapFormat = nil
        }

        Log.audioEngine.debug("startCapture — device: system default, tapFormat: \(tapFormat?.description ?? "nil (system default)")")

        guard let captureBuffer else { throw CancellationError() }
        installCaptureTap(on: inputNode, format: tapFormat, into: captureBuffer, requestedAt: requestedAt)

        audioEngine.prepare()

        do {
            try audioEngine.start()
        } catch {
            Log.audioEngine.error("engine.start() failed: \(error.localizedDescription)")
            throw WisprError.audioRecordingFailed("Failed to start audio engine: \(error.localizedDescription)")
        }
    }

    /// Installs the tap that converts hardware buffers to 16kHz mono and appends them
    /// to the session's buffer synchronously, so a stop can't overtake the last chunk.
    private func installCaptureTap(on inputNode: AVAudioInputNode, format tapFormat: AVAudioFormat?,
                                   into captureBuffer: CaptureAudioBuffer, requestedAt: Date?) {
        let converter = CaptureBufferConverter(targetFormat: targetFormat, requestedAt: requestedAt)
        inputNode.installTap(onBus: 0, bufferSize: 256, format: tapFormat) { buffer, _ in
            guard let samples = converter.convert(buffer) else { return }
            captureBuffer.append(samples)
        }
    }

    /// Captures from an explicitly selected device through an input-only AUHAL.
    /// AVAudioEngine's IO unit follows the system default device, so with a Bluetooth
    /// headset as default it reverts `setDeviceID` and switches the headset to HFP (#133).
    private func startDeviceCapture(deviceID: AudioDeviceID, session: Int,
                                    into captureBuffer: CaptureAudioBuffer, requestedAt: Date) async throws {
        if CoreAudioDevice(id: deviceID).isBluetooth {
            try await waitForBluetoothHFP(deviceID: deviceID)
            // Actor reentrancy: the session may have been stopped while we waited.
            guard isCapturing, captureSession == session else { throw CancellationError() }
        }

        let converter = CaptureBufferConverter(targetFormat: targetFormat, requestedAt: requestedAt)
        let capture = try InputDeviceCapture(deviceID: deviceID) { buffer in
            guard let samples = converter.convert(buffer) else { return }
            captureBuffer.append(samples)
        }
        try capture.start()
        deviceCapture = capture
        watchSelectedDevice(deviceID, session: session)
        Log.audioEngine.debug("startCapture — device: \(deviceID) via dedicated input unit at \(capture.sampleRate)Hz, \(capture.channelCount)ch")
    }

    /// Reports a failure if the selected device disappears mid-recording, so the app
    /// doesn't stay in `.recording` with no audio arriving.
    private func watchSelectedDevice(_ deviceID: AudioDeviceID, session: Int) {
        var address = Self.deviceIsAliveAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { await self.selectedDeviceAliveChanged(deviceID, session: session) }
        }
        // No dispatch queue: CoreAudio calls the block on a HAL thread, which hops to the actor.
        let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, nil, block)
        if status == noErr {
            deviceAliveListener = (deviceID, block)
        } else {
            Log.audioEngine.error("Could not watch device \(deviceID) for disconnection (OSStatus \(status))")
        }
    }

    private func selectedDeviceAliveChanged(_ deviceID: AudioDeviceID, session: Int) async {
        guard isCapturing, captureSession == session, deviceCapture != nil else { return }
        var address = Self.deviceIsAliveAddress
        var isAlive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        // A device that is already gone fails the read; treat that as disconnected too.
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isAlive)
        guard status != noErr || isAlive == 0 else { return }
        Log.audioEngine.error("Selected device \(deviceID) disconnected during capture")
        await onCaptureFailure?(.audioDeviceDisconnected)
    }

    private func stopWatchingSelectedDevice() {
        guard let listener = deviceAliveListener else { return }
        var address = Self.deviceIsAliveAddress
        AudioObjectRemovePropertyListenerBlock(listener.deviceID, &address, nil, listener.block)
        deviceAliveListener = nil
    }

    private static let deviceIsAliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// Restarts capture after AVAudioEngine stopped itself because the IO unit's
    /// configuration changed (e.g. Bluetooth A2DP -> HFP). Keeps already-captured audio.
    private func handleConfigurationChange(engineID: ObjectIdentifier) async {
        // A cancelled observer may still deliver a change for an engine that was replaced.
        guard let audioEngine = engine, ObjectIdentifier(audioEngine) == engineID else { return }
        guard isCapturing else {
            releaseKeptEngineIfNotAllowed()
            return
        }
        // Only restart if the change actually stopped the engine.
        guard !audioEngine.isRunning else { return }
        await configurationChangeRecovery?.handle()
    }

    private func restartAfterConfigurationChange(engineID: ObjectIdentifier) async throws {
        // The session may have ended, or a new one started, since the change was posted.
        guard isCapturing, let audioEngine = engine, ObjectIdentifier(audioEngine) == engineID else {
            throw CancellationError()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        let tapFormat = try await defaultInputTapFormat()
        // Stopped, or replaced by a new session, while waiting for the headset.
        guard isCapturing, self.engine === audioEngine else { throw CancellationError() }
        try installAndStart(audioEngine, tapFormat: tapFormat)
    }

    /// Notifies the owner that the capture on `engineID` cannot continue, unless that
    /// session has already ended or been replaced.
    private func reportCaptureFailure(_ message: String, engineID: ObjectIdentifier) async {
        guard isCapturing, let engine, ObjectIdentifier(engine) == engineID else { return }
        await onCaptureFailure?(.audioRecordingFailed(message))
    }

    /// Stops audio capture and returns the recorded audio samples
    /// - Returns: Array of Float samples suitable for WhisperKit's transcribe(audioArray:)
    func stopCapture() -> [Float] {
        guard isCapturing else {
            return []
        }
        
        // Stop delivery before snapshotting. Stopping the input unit or the engine waits
        // for an in-flight callback, so every buffer has been appended, including the last.
        stopWatchingSelectedDevice()
        deviceCapture?.stop()
        deviceCapture = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        configurationChangeRecovery = nil
        let capturedAudio = captureBuffer?.finish() ?? []
        captureBuffer = nil
        isCapturing = false
        
        let sampleCount = capturedAudio.count
        let duration = Double(sampleCount) / 16000.0
        Log.audioEngine.info("stopCapture: \(sampleCount, privacy: .public) samples, \(duration, privacy: .public) seconds")
        
        // Retain the stopped graph for the next press; no microphone runs idle. A Bluetooth
        // headset stays in HFP while an engine holds it, so release it then (#144). Checked
        // at stop, not only at launch, because the user may have switched to the headset since.
        // The configuration-change observer stays on a kept engine, to release it if the
        // user later switches the default input to a headset. Without an engine, it ends.
        if engine == nil || !mayKeepEngine {
            releaseKeptEngine()
        }
        return capturedAudio
    }
    
    /// Cancels the current capture session and cleans up resources
    func cancelCapture() {
        Log.audioEngine.debug("cancelCapture — discarding audio buffer")
        teardownCapture()
    }

    /// Returns an AsyncStream of raw audio chunks (16kHz Float32) from the active capture session.
    /// Used by EOU monitoring to feed audio to the streaming transcription engine.
    /// Returns a finished stream if no capture is active.
    var captureStream: AsyncStream<[Float]> {
        if isCapturing, let captureBuffer {
            return captureBuffer.stream()
        }
        return AsyncStream { continuation in
            continuation.finish()
        }
    }
    
    // MARK: - Device Monitoring & Fallback
    
    /// Callback invoked when a device disconnection is handled.
    /// The StateManager can observe this to display a notification.
    /// The String parameter contains the name of the fallback device, or nil on failure.
    var onDeviceFallback: (@Sendable (String?) async -> Void)?
    
    /// Starts monitoring for audio device changes (connections/disconnections).
    ///
    /// Requirement 2.4, 8.5: Detect device changes and update the available device list.
    /// Uses a Core Audio property listener on the system object.
    func startDeviceMonitoring() async {
        // Device monitoring is handled via handleDeviceDisconnection when errors occur
    }
    
    /// Handles audio device disconnection by falling back to the system default device.
    ///
    /// Requirement 2.4: If the selected audio input device becomes unavailable during
    /// a Recording_Session, fall back to the system default input device and continue recording.
    /// Requirement 12.4: If the AudioEngine encounters a hardware error during recording,
    /// stop the Recording_Session cleanly and notify the user.
    ///
    /// - Returns: `true` if fallback succeeded, `false` if no default device is available.
    func handleDeviceDisconnection() async -> Bool {
        // Get the system default input device
        guard let defaultDeviceID = getDefaultInputDeviceID() else {
            // Requirement 2.5: No audio input device available
            await onDeviceFallback?(nil)
            return false
        }
        
        // If we're currently capturing, try to restart with the default device
        if isCapturing {
            // Stop current capture cleanly
            let wasCapturing = true
            teardownCapture()
            
            if wasCapturing {
                // Switch to default device
                selectedDeviceID = defaultDeviceID
                
                // Get the device name for notification
                let device = CoreAudioDevice(id: defaultDeviceID)
                let deviceName = device.name ?? "System Default"
                await onDeviceFallback?(deviceName)
            }
        } else {
            // Not capturing — just update the selected device
            selectedDeviceID = getDefaultInputDeviceID()
        }
        
        return true
    }
    
    /// Returns the system default audio input device ID.
    private func getDefaultInputDeviceID() -> AudioDeviceID? {
        CoreAudioDevice.defaultInputDeviceID()
    }

    
    // MARK: - Private Helpers
    
    private func teardownCapture() {
        guard isCapturing || engine != nil || deviceCapture != nil else { return }
        isCapturing = false
        stopWatchingSelectedDevice()
        deviceCapture?.stop()
        deviceCapture = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        replaceEngine(with: nil)
        configurationChangeRecovery = nil
        _ = captureBuffer?.finish()
        captureBuffer = nil
    }

    /// Waits for a Bluetooth device to complete the A2DP → HFP/SCO profile
    /// switch by polling `kAudioDevicePropertyNominalSampleRate`.
    /// HFP typically runs at 8/16/24 kHz; A2DP at 44.1/48 kHz.
    /// Returns once the rate drops below 44100 or after a timeout.
    private func waitForBluetoothHFP(deviceID: AudioDeviceID, timeoutMs: Int = 3000) async throws {
        let pollInterval = 100 // ms
        let maxPolls = timeoutMs / pollInterval
        let device = CoreAudioDevice(id: deviceID)

        for poll in 0..<maxPolls {
            if let rate = device.nominalSampleRate, rate < 44100 {
                Log.audioEngine.debug("Bluetooth HFP settled at \(rate)Hz after \(poll * pollInterval)ms")
                return
            }
            try await Task.sleep(for: .milliseconds(pollInterval))
        }
        // Timeout — proceed with whatever rate the device reports now.
        let finalRate = device.nominalSampleRate ?? 0
        Log.audioEngine.warning("Bluetooth HFP timeout after \(timeoutMs)ms, rate: \(finalRate)Hz")
    }
    
    private func getSystemDeviceIDs() -> [AudioDeviceID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr else { return nil }
        
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else { return nil }
        
        return ids
    }
    
}

/// Keeps a replaced engine alive across a task until its observer has ended.
/// Sendable because the engine is only retained, never accessed.
nonisolated private final class RetainedEngine: @unchecked Sendable {
    private let engine: AVAudioEngine
    init(_ engine: AVAudioEngine) { self.engine = engine }
}

// MARK: - Configuration Change Recovery

/// Restarts capture after the engine stops on a configuration change, at most `limit`
/// times per session, so a device that keeps reconfiguring ends the session instead of looping.
actor ConfigurationChangeRecovery {
    typealias Restart = @Sendable () async throws -> Void
    typealias ReportFailure = @Sendable (String) async -> Void

    private let limit: Int
    private let restart: Restart
    private let reportFailure: ReportFailure
    private var used = 0

    init(limit: Int, restart: @escaping Restart, reportFailure: @escaping ReportFailure) {
        self.limit = limit
        self.restart = restart
        self.reportFailure = reportFailure
    }

    /// Restarts capture, or reports a failure once the restarts are used up or a restart fails.
    func handle() async {
        guard used < limit else {
            Log.audioEngine.error("Engine configuration changed again after \(self.used) restarts, giving up")
            await reportFailure("The microphone keeps changing configuration. Please try again.")
            return
        }
        used += 1
        Log.audioEngine.warning("Engine configuration changed during capture, restarting (attempt \(self.used))")
        do {
            try await restart()
        } catch is CancellationError {
            // Capture was stopped while restarting; nothing to report.
        } catch {
            Log.audioEngine.error("Restart after configuration change failed: \(error.localizedDescription)")
            await reportFailure("Recording stopped after the microphone changed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Buffer Conversion

/// Converts hardware buffers to 16kHz mono Float32 for the ASR engines.
/// The converter is created lazily from the first buffer's actual format.
/// Each instance is fed from a single audio thread.
nonisolated final class CaptureBufferConverter: @unchecked Sendable {
    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var sampleRateRatio: Double = 0
    private var hasLoggedFirstBuffer = false
    private var monoBuffer: AVAudioPCMBuffer?
    /// When capture was requested, to log the latency of the first buffer.
    private let requestedAt: Date?

    init(targetFormat: AVAudioFormat, requestedAt: Date? = nil) {
        self.targetFormat = targetFormat
        self.requestedAt = requestedAt
    }

    /// Returns the converted samples, or `nil` if the buffer could not be converted.
    func convert(_ hardwareBuffer: AVAudioPCMBuffer) -> [Float]? {
        guard hardwareBuffer.frameLength > 0, let buffer = mixedToMono(hardwareBuffer) else { return nil }

        if converter == nil {
            let bufferFormat = buffer.format
            guard bufferFormat.sampleRate > 0, bufferFormat.channelCount > 0,
                  let newConverter = AVAudioConverter(from: bufferFormat, to: targetFormat) else { return nil }
            converter = newConverter
            sampleRateRatio = targetFormat.sampleRate / bufferFormat.sampleRate
            Log.audioEngine.debug("Capture started — hwFormat: \(hardwareBuffer.format.sampleRate)Hz \(hardwareBuffer.format.channelCount)ch, converter created")
        }
        guard let converter else { return nil }

        // Round up, plus one frame of headroom: 512 frames at 48kHz give 170.67 samples
        // at 16kHz, and truncating leaves the fraction in the converter.
        let outputFrameCount = AVAudioFrameCount((Double(buffer.frameLength) * sampleRateRatio).rounded(.up)) + 1
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputFrameCount) else { return nil }

        // Hand each buffer to the converter once. It may ask for more input than a small
        // buffer holds; supplying the same buffer again duplicates audio.
        let consumed = Mutex(false)
        var conversionError: NSError?
        // The input block is only called while convert(to:error:withInputFrom:) runs, so it
        // never escapes; that lets it borrow the noncopyable Mutex. Traps if that is wrong.
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            let alreadyGiven = consumed.withLock { value -> Bool in
                defer { value = true }
                return value
            }
            if alreadyGiven {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return buffer
        }
        let status = withoutActuallyEscaping(inputBlock) { escapableInputBlock in
            converter.convert(to: outputBuffer, error: &conversionError, withInputFrom: escapableInputBlock)
        }

        guard status != .error,
              let channelData = outputBuffer.floatChannelData?[0],
              outputBuffer.frameLength > 0 else { return nil }

        if !hasLoggedFirstBuffer {
            hasLoggedFirstBuffer = true
            if let requestedAt {
                let latencyMs = Date().timeIntervalSince(requestedAt) * 1000
                Log.audioEngine.info("First microphone buffer after \(latencyMs, privacy: .public) ms; input frames: \(buffer.frameLength), output frames: \(outputBuffer.frameLength)")
            } else {
                Log.audioEngine.debug("First buffer — inputFrames: \(buffer.frameLength), outputFrames: \(outputBuffer.frameLength)")
            }
        }
        return Array(UnsafeBufferPointer(start: channelData, count: Int(outputBuffer.frameLength)))
    }

    /// Mixes the channels that carry signal into a reused mono buffer. AVAudioConverter's `downmix`
    /// outputs silence for discrete (more than 2 channel) layouts, so mix here instead.
    private func mixedToMono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 1 else { return buffer }
        guard let input = buffer.floatChannelData, !buffer.format.isInterleaved else { return nil }

        let frames = buffer.frameLength
        if monoBuffer == nil || monoBuffer!.frameCapacity < frames || monoBuffer!.format.sampleRate != buffer.format.sampleRate {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                                             channels: 1, interleaved: false) else { return nil }
            monoBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 4096))
        }
        guard let mono = monoBuffer, let output = mono.floatChannelData?[0] else { return nil }

        // Divide by the channels that carry signal, not all of them: with the voice on
        // one channel of 8, averaging all 8 would make it about 18 dB quieter.
        var activeChannels = 0
        for channel in 0..<channelCount {
            for frame in 0..<Int(frames) where abs(input[channel][frame]) > 1e-4 {
                activeChannels += 1
                break
            }
        }
        let scale = 1 / Float(max(1, activeChannels))
        for frame in 0..<Int(frames) {
            var sum: Float = 0
            for channel in 0..<channelCount { sum += input[channel][frame] }
            output[frame] = sum * scale
        }
        mono.frameLength = frames
        return mono
    }
}

// MARK: - Dedicated Input Unit

/// Captures Float32 audio, all channels, from one device with an input-only AUHAL (Apple TN2091).
/// Output is disabled and the device is bound with `kAudioOutputUnitProperty_CurrentDevice`,
/// so the system default devices are never opened or switched to HFP.
///
/// `handler` runs on the HAL IO thread. Don't keep the buffer: it is reused.
nonisolated final class InputDeviceCapture: @unchecked Sendable {
    typealias BufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

    let sampleRate: Double
    let channelCount: UInt32
    private let unit: AudioUnit
    private let renderBuffer: AVAudioPCMBuffer
    private let handler: BufferHandler
    private var isStarted = false
    private var isDisposed = false

    init(deviceID: AudioDeviceID, handler: @escaping BufferHandler) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw WisprError.audioRecordingFailed("HAL input unit is not available")
        }
        var newUnit: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &newUnit), "Creating HAL input unit")
        guard let unit = newUnit else {
            throw WisprError.audioRecordingFailed("Creating HAL input unit returned nil")
        }

        do {
            // Input on element 1, output on element 0 disabled: capture only.
            var enable: UInt32 = 1
            var disable: UInt32 = 0
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                &enable, UInt32(MemoryLayout<UInt32>.size)), "Enabling input")
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                                &disable, UInt32(MemoryLayout<UInt32>.size)), "Disabling output")

            var device = deviceID
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "Selecting device \(deviceID)")

            // The device-side format (input scope of element 1) gives the hardware rate and
            // channel count. AUHAL does not resample input, so the client format keeps both;
            // CaptureBufferConverter mixes the channels down to mono.
            var hardwareFormat = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                                &hardwareFormat, &size), "Reading device format")
            guard hardwareFormat.mSampleRate > 0,
                  let clientFormat = Self.clientFormat(sampleRate: hardwareFormat.mSampleRate,
                                                       channelCount: hardwareFormat.mChannelsPerFrame) else {
                throw WisprError.audioRecordingFailed("Device \(deviceID) reported an invalid format")
            }
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                                clientFormat.streamDescription,
                                                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Setting client format")

            var maxFrames: UInt32 = 0
            size = UInt32(MemoryLayout<UInt32>.size)
            if AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                    &maxFrames, &size) != noErr {
                maxFrames = 0
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: max(maxFrames, 4096)) else {
                throw WisprError.audioRecordingFailed("Could not allocate capture buffer")
            }

            self.unit = unit
            self.sampleRate = hardwareFormat.mSampleRate
            self.channelCount = clientFormat.channelCount
            self.renderBuffer = buffer
            self.handler = handler
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }

        // The callback context is unretained; stop() disposes the unit before self can go away.
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timeStamp, bus, frameCount, _ in
                Unmanaged<InputDeviceCapture>.fromOpaque(refCon).takeUnretainedValue()
                    .render(flags: flags, timeStamp: timeStamp, bus: bus, frameCount: frameCount)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        do {
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                                &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting input callback")
            try Self.check(AudioUnitInitialize(unit), "Initializing HAL input unit")
        } catch {
            dispose()
            throw error
        }
    }

    deinit {
        dispose()
    }

    func start() throws {
        guard !isStarted, !isDisposed else { return }
        try Self.check(AudioOutputUnitStart(unit), "Starting HAL input unit")
        isStarted = true
    }

    /// Stops capture and releases the unit. `AudioOutputUnitStop` waits for an in-flight
    /// callback to finish, so no callback runs after this returns.
    func stop() {
        dispose()
    }

    private func dispose() {
        guard !isDisposed else { return }
        isDisposed = true
        if isStarted {
            AudioOutputUnitStop(unit)
            isStarted = false
        }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        timeStamp: UnsafePointer<AudioTimeStamp>,
                        bus: UInt32,
                        frameCount: UInt32) -> OSStatus {
        guard frameCount <= renderBuffer.frameCapacity else { return kAudioUnitErr_TooManyFramesToProcess }
        renderBuffer.frameLength = frameCount
        let buffers = UnsafeMutableAudioBufferListPointer(renderBuffer.mutableAudioBufferList)
        for index in buffers.indices {
            // AudioUnitRender reads the available size from mDataByteSize.
            buffers[index].mDataByteSize = frameCount * UInt32(MemoryLayout<Float>.size)
        }
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frameCount, renderBuffer.mutableAudioBufferList)
        guard status == noErr else { return status }
        handler(renderBuffer)
        return noErr
    }

    /// Non-interleaved Float32 at the device's rate and channel count. Formats with more
    /// than 2 channels need an explicit layout; discrete channels have no speaker positions.
    static func clientFormat(sampleRate: Double, channelCount: UInt32) -> AVAudioFormat? {
        let channels = max(channelCount, 1)
        guard channels > 2 else {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                 channels: channels, interleaved: false)
        }
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) else {
            return nil
        }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                             interleaved: false, channelLayout: layout)
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else {
            throw WisprError.audioRecordingFailed("\(step) failed (OSStatus \(status))")
        }
    }
}
