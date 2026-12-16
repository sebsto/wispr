//
//  CaptureEngineLifetimeTests.swift
//  wispr
//
//  An AVAudioEngine exists only while capturing from the system default input (#144).
//  Formats are faked, so no headset is needed.
//

import Testing
import AVFoundation
@testable import WisprApp

private func mono(_ rate: Double) -> AVAudioFormat {
    AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
}

@Suite("Capture tap format")
struct CaptureTapFormatTests {

    @Test("A tap at the HFP rate does not match an input node still at the A2DP rate")
    func hfpTapOnA2DPNodeMismatches() {
        // Bose NC 700: the device reports 16 kHz while the node still runs its input at
        // 44.1 kHz. Tapping at 16 kHz raises an NSException.
        #expect(AudioEngine.tapMismatchesInput(
            nodeInput: mono(44100), nodeOutput: mono(44100), tap: mono(16000)))
    }

    @Test("The node's own output format does not match an input at another rate")
    func staleOutputRateMismatches() {
        // No explicit tap format, so the tap uses the node's output format, still 16 kHz
        // after a headset. Starting fails with -10868.
        #expect(AudioEngine.tapMismatchesInput(
            nodeInput: mono(44100), nodeOutput: mono(16000), tap: nil))
    }

    @Test("A tap at the input node's rate matches")
    func matchingTap() {
        #expect(!AudioEngine.tapMismatchesInput(
            nodeInput: mono(16000), nodeOutput: mono(44100), tap: mono(16000)))
        #expect(!AudioEngine.tapMismatchesInput(
            nodeInput: mono(48000), nodeOutput: mono(48000), tap: nil))
    }
}

@Suite("AudioEngine holds no engine between dictations", .serialized)
struct CaptureEngineLifetimeTests {

    @Test("No engine is held before the first dictation")
    func noEngineAtLaunch() async {
        let engine = AudioEngine(defaultInputIsBluetooth: { false })
        #expect(await !engine.holdsEngine)
    }

    @Test("The engine is released at stop for a wired or built-in default input",
          .enabled(if: isLocalTestEnvironment, "Requires microphone permission"))
    func wiredDefaultIsReleasedAtStop() async throws {
        // A stopped engine follows the default device, so it would open a headset's mic
        // and hold it in HFP once the user switches to it.
        let engine = AudioEngine(defaultInputIsBluetooth: { false })
        _ = try await engine.startCapture()
        #expect(await engine.holdsEngine)
        _ = await engine.stopCapture()
        #expect(await !engine.holdsEngine)
    }

    @Test("The engine is released on cancel",
          .enabled(if: isLocalTestEnvironment, "Requires microphone permission"))
    func engineIsReleasedOnCancel() async throws {
        let engine = AudioEngine(defaultInputIsBluetooth: { false })
        _ = try await engine.startCapture()
        await engine.cancelCapture()
        #expect(await !engine.holdsEngine)
    }
}
