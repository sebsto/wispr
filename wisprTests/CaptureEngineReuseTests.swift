//
//  CaptureEngineReuseTests.swift
//  wispr
//
//  Decides when the AVAudioEngine kept between dictations must be replaced
//  or released (#144). Formats and device descriptions are faked, so no
//  headset is needed.
//

import Testing
import AVFoundation
import Synchronization
@testable import WisprApp

private func mono(_ rate: Double) -> AVAudioFormat {
    AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
}

@Suite("Capture Engine Reuse")
struct CaptureEngineReuseTests {

    @Test("A kept engine still at the A2DP rate is replaced before tapping at the HFP rate")
    func staleInputRateNeedsNewEngine() {
        // Bose NC 700: the device reports 16 kHz while the engine prepared at launch
        // still runs its input at 44.1 kHz. Tapping at 16 kHz raises an NSException.
        #expect(CaptureEngineReuse.needsNewEngine(
            nodeInput: mono(44100), nodeOutput: mono(44100), tap: mono(16000)))
    }

    @Test("A kept engine still at the headset rate is replaced after switching to the built-in mic")
    func staleOutputRateNeedsNewEngine() {
        // Headset (16 kHz) -> MacBook mic (44.1 kHz): no explicit tap format, so the tap uses
        // the node's output format, still 16 kHz. Starting fails with -10868.
        #expect(CaptureEngineReuse.needsNewEngine(
            nodeInput: mono(44100), nodeOutput: mono(16000), tap: nil))
    }

    @Test("A kept engine whose input matches the tap format is reused")
    func matchingEngineIsReused() {
        #expect(!CaptureEngineReuse.needsNewEngine(
            nodeInput: mono(16000), nodeOutput: mono(44100), tap: mono(16000)))
        #expect(!CaptureEngineReuse.needsNewEngine(
            nodeInput: mono(48000), nodeOutput: mono(48000), tap: nil))
    }
}

/// A default input that a test can switch, like the user does in System Settings.
private nonisolated final class FakeDefaultInput: Sendable {
    private let bluetooth = Mutex(false)
    var isBluetooth: Bool {
        get { bluetooth.withLock { $0 } }
        set { bluetooth.withLock { $0 = newValue } }
    }
}

@Suite("AudioEngine releases the device for a Bluetooth default input")
struct BluetoothDefaultEngineTests {

    @Test("No engine is prepared at launch while the default input is Bluetooth")
    func bluetoothDefaultIsNotPrepared() async {
        // Preparing opens the headset's mic and switches it to HFP before anyone dictates.
        let engine = AudioEngine(defaultInputIsBluetooth: { true })
        await engine.prepareCapture()
        #expect(await !engine.hasKeptEngine)
    }

    @Test("An engine is prepared at launch for a wired or built-in default input",
          .enabled(if: isLocalTestEnvironment, "Requires an audio input device"))
    func wiredDefaultIsPrepared() async {
        let engine = AudioEngine(defaultInputIsBluetooth: { false })
        await engine.prepareCapture()
        #expect(await engine.hasKeptEngine)
    }

    @Test("The engine is released at stop while the default input is Bluetooth",
          .enabled(if: isLocalTestEnvironment, "Requires microphone permission"))
    func bluetoothDefaultIsReleasedAtStop() async throws {
        // A kept engine holds the headset in HFP, so all other sound plays in call quality.
        let engine = AudioEngine(defaultInputIsBluetooth: { true })
        _ = try await engine.startCapture()
        _ = await engine.stopCapture()
        #expect(await !engine.hasKeptEngine)
    }

    @Test("The engine is kept at stop for a wired or built-in default input",
          .enabled(if: isLocalTestEnvironment, "Requires microphone permission"))
    func wiredDefaultIsKeptAtStop() async throws {
        let engine = AudioEngine(defaultInputIsBluetooth: { false })
        _ = try await engine.startCapture()
        _ = await engine.stopCapture()
        #expect(await engine.hasKeptEngine)
    }

    @Test("A kept engine is released when the default input switches to Bluetooth",
          .enabled(if: isLocalTestEnvironment, "Requires an audio input device"))
    func keptEngineIsReleasedOnSwitchToBluetooth() async {
        // A stopped engine follows the default device: switching to the headset opens
        // its mic and holds it in HFP until the next dictation.
        let defaultInput = FakeDefaultInput()
        let engine = AudioEngine(defaultInputIsBluetooth: { defaultInput.isBluetooth })
        await engine.prepareCapture()
        #expect(await engine.hasKeptEngine)

        defaultInput.isBluetooth = true
        await engine.keptEngineReconfigured()
        #expect(await !engine.hasKeptEngine)
    }
}
