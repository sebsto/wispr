//
//  AudioCaptureConversionTests.swift
//  wispr
//
//  Unit tests for the capture conversion path and the configuration-change
//  recovery (issue #133). Pure logic only: no audio hardware needed.
//

import Testing
import Foundation
import AVFoundation
import WisprCore
@testable import WisprApp

// MARK: - Helpers

private let asrFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

/// Builds a mono buffer of a rising ramp, starting at overall sample `startIndex`.
private func rampBuffer(sampleRate: Double, frames: Int, startIndex: Int, step: Float) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    let data = buffer.floatChannelData![0]
    for i in 0..<frames {
        data[i] = Float(startIndex + i) * step
    }
    return buffer
}

/// Feeds one second of a rising ramp through the converter in `chunk`-frame buffers,
/// the way the AUHAL (512) or the engine tap delivers them.
private func convertOneSecondRamp(sampleRate: Double, chunk: Int) -> [Float] {
    let converter = CaptureBufferConverter(targetFormat: asrFormat)
    let totalFrames = Int(sampleRate)
    let step = Float(0.9) / Float(totalFrames)
    var output: [Float] = []
    var index = 0
    while index < totalFrames {
        let frames = min(chunk, totalFrames - index)
        if let samples = converter.convert(rampBuffer(sampleRate: sampleRate, frames: frames, startIndex: index, step: step)) {
            output.append(contentsOf: samples)
        }
        index += frames
    }
    return output
}

/// Largest drop between consecutive samples. A resampled rising ramp never drops by more
/// than filter ripple; feeding a buffer twice makes the signal jump back by a whole chunk.
private func largestBackwardJump(_ samples: [Float]) -> Float {
    zip(samples, samples.dropFirst()).map { $0 - $1 }.max() ?? 0
}

// MARK: - CaptureBufferConverter

@Suite("CaptureBufferConverter")
struct CaptureBufferConverterTests {

    @Test("48 kHz audio in 512-frame buffers converts to 16 kHz without duplicating samples")
    func convertsSmallBuffersWithoutDuplication() {
        let output = convertOneSecondRamp(sampleRate: 48000, chunk: 512)

        // One second at 16kHz, minus the converter's start-up latency.
        #expect(output.count >= 15_980)
        #expect(output.count <= 16_000)
        // A duplicated 512-frame chunk would jump back by about 0.0096.
        #expect(largestBackwardJump(output) < 0.001)
    }

    @Test("44.1 kHz audio in engine-tap-sized buffers converts to 16 kHz")
    func convertsTapSizedBuffers() {
        let output = convertOneSecondRamp(sampleRate: 44100, chunk: 4410)

        #expect(output.count > 15_500)
        #expect(output.count <= 16_000)
        #expect(largestBackwardJump(output) < 0.001)
    }

    @Test("Multi-channel audio is mixed down, so a voice on a later channel is kept",
          arguments: [(channels: 2, voice: 1), (channels: 4, voice: 2)])
    func mixesDownMultiChannelAudio(channels: Int, voice: Int) throws {
        // The same format the dedicated input unit uses for a multi-channel device.
        let format = try #require(InputDeviceCapture.clientFormat(sampleRate: 48000, channelCount: UInt32(channels)))
        let converter = CaptureBufferConverter(targetFormat: asrFormat)
        var output: [Float] = []
        for _ in 0..<10 {
            // A 400Hz tone on one channel only; the others are silent.
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            buffer.frameLength = 4800
            let data = buffer.floatChannelData!
            for channel in 0..<channels {
                for i in 0..<4800 {
                    data[channel][i] = channel == voice ? 0.5 * sin(2 * .pi * 400 * Float(i) / 48000) : 0
                }
            }
            output.append(contentsOf: converter.convert(buffer) ?? [])
        }

        let peak = output.map(abs).max() ?? 0
        #expect(output.count > 15_500)
        #expect(peak > 0.05, "Channel \(voice + 1) of \(channels) should reach the output, peak was \(peak)")
    }

    @Test("Multi-channel audio at 44.1 kHz converts without reading overwritten input")
    func multiChannelRampHasNoBackwardJumps() throws {
        let channels = 4
        let chunk = 4410
        let format = try #require(InputDeviceCapture.clientFormat(sampleRate: 44100, channelCount: UInt32(channels)))
        let converter = CaptureBufferConverter(targetFormat: asrFormat)
        let step = Float(0.9) / 44100
        var output: [Float] = []
        // The same rising ramp on every channel, so the mono mix is that ramp.
        for index in stride(from: 0, to: 44100, by: chunk) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk))!
            buffer.frameLength = AVAudioFrameCount(chunk)
            let data = buffer.floatChannelData!
            for channel in 0..<channels {
                for i in 0..<chunk { data[channel][i] = Float(index + i + 1) * step }
            }
            output.append(contentsOf: converter.convert(buffer) ?? [])
        }

        #expect(output.count > 15_500)
        #expect(largestBackwardJump(output) < 0.001)
    }

    @Test("An empty buffer produces no samples")
    func emptyBufferReturnsNil() {
        let converter = CaptureBufferConverter(targetFormat: asrFormat)
        let empty = rampBuffer(sampleRate: 48000, frames: 0, startIndex: 0, step: 0)

        #expect(converter.convert(empty) == nil)
    }
}

// MARK: - Configuration-change recovery

/// Records what ConfigurationChangeRecovery asked for.
private actor RecoveryLog {
    var restarts = 0
    var failures: [String] = []
    func restarted() { restarts += 1 }
    func failed(_ message: String) { failures.append(message) }
}

private func makeRecovery(log: RecoveryLog, restartError: (any Error)? = nil) -> ConfigurationChangeRecovery {
    ConfigurationChangeRecovery(
        limit: AudioEngine.maxConfigurationChangeRestarts,
        restart: {
            await log.restarted()
            if let restartError { throw restartError }
        },
        reportFailure: { await log.failed($0) }
    )
}

@Suite("Configuration change recovery")
struct ConfigurationChangeRecoveryTests {

    @Test("Capture restarts 3 times per session, and the 4th change reports a failure")
    func givesUpAfterThreeRestarts() async {
        let log = RecoveryLog()
        let recovery = makeRecovery(log: log)

        for _ in 1...4 { await recovery.handle() }

        #expect(AudioEngine.maxConfigurationChangeRestarts == 3)
        #expect(await log.restarts == 3)
        #expect(await log.failures.count == 1)
    }

    @Test("A restart that fails reports a failure")
    func reportsFailedRestart() async {
        let log = RecoveryLog()
        let recovery = makeRecovery(log: log, restartError: WisprError.audioRecordingFailed("device gone"))

        await recovery.handle()

        #expect(await log.restarts == 1)
        #expect(await log.failures.count == 1)
    }

    @Test("A restart cancelled because recording stopped reports nothing")
    func ignoresCancelledRestart() async {
        let log = RecoveryLog()
        let recovery = makeRecovery(log: log, restartError: CancellationError())

        await recovery.handle()

        #expect(await log.restarts == 1)
        #expect(await log.failures.isEmpty)
    }
}
