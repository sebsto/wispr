# Per-Engine Device Routing Design

## Overview

`AudioEngine` captures from the input device chosen in Settings without changing the macOS system default input device. Other apps keep their input, and a Bluetooth headset that is the system default is not switched into HFP when Wispr records from a different mic.

There are two capture paths:

| Selection | Path |
|---|---|
| A specific device | `InputDeviceCapture`, a dedicated input-only AUHAL bound to that device |
| System Default | `AVAudioEngine`, whose input node follows the system default |

Both paths feed `CaptureBufferConverter`, which produces the 16kHz mono Float32 audio the ASR engines need.

## Glossary

- **AUHAL**: the `kAudioUnitSubType_HALOutput` audio unit. With input enabled and output disabled it captures from one device only (Apple TN2091).
- **`kAudioOutputUnitProperty_CurrentDevice`**: binds an AUHAL to a specific `AudioDeviceID` without changing the system default.
- **A2DP / HFP**: Bluetooth profiles. A2DP is high-quality playback with no mic. HFP (SCO) enables the mic at 16 or 24kHz and lowers playback quality. macOS switches a headset to HFP when its mic is opened.
- **Configuration change**: `AVAudioEngineConfigurationChange`, posted when the engine's IO unit changes format or device. The engine stops itself when it is posted.

## Why AVAudioEngine is not used for a selected device

`AVAudioEngine`'s input node follows the system default device. Setting `kAudioOutputUnitProperty_CurrentDevice` on `inputNode.audioUnit`, or calling `inputNode.auAudioUnit.setDeviceID(_:)`, is reverted to the default device about 75ms later. Each re-apply also makes coreaudiod open the default device, so a Bluetooth default headset switches to HFP and back, and the engine reconfigures and stops in a loop. An input-only AUHAL never opens the default devices.

## Design

### Selected device: `InputDeviceCapture`

- Creates an AUHAL, enables input on element 1, disables output on element 0, and binds the device with `kAudioOutputUnitProperty_CurrentDevice`.
- Reads the device-side stream format (input scope, element 1) and sets the client format to Float32, non-interleaved, at the device's sample rate and channel count. AUHAL does not resample input. Devices with more than 2 channels get a discrete channel layout, which `AVAudioFormat` requires above stereo.
- An input callback calls `AudioUnitRender` into a preallocated buffer and passes it to the handler on the HAL IO thread.
- `stop()` stops and disposes of the unit. `AudioOutputUnitStop` waits for an in-flight callback, so no callback runs after it returns.
- If the unit cannot be created or started, or the Bluetooth HFP wait fails, `startCapture()` falls back to the system default path.

### System default: `AVAudioEngine`

- A new `AVAudioEngine` is created for every session, so no device or format state carries over between sessions.
- For a Bluetooth default device, the tap format is built from the device's current nominal rate and channel count, because the input node's cached format can be stale after a profile switch. Otherwise the tap uses the hardware format (`nil`).
- `AudioEngine` observes `AVAudioEngineConfigurationChange`, filtered to its own engine (`MeetingAudioEngine` posts its own). When the change has stopped the engine during capture, `ConfigurationChangeRecovery` reinstalls the tap and restarts the engine, keeping the audio captured so far.
- `ConfigurationChangeRecovery` allows 3 restarts per session. A 4th change, or a restart that fails, is reported through `setOnCaptureFailure`, and `StateManager` shows the error instead of continuing a silent recording. A restart cancelled because recording stopped reports nothing.

### Bluetooth HFP wait

Before capturing from a Bluetooth device, on either path, `waitForBluetoothHFP` polls the device's nominal sample rate for up to 3s until it drops below 44.1kHz. On macOS 26 a headset's input device already reports its HFP rate while the output is in A2DP, so the wait returns immediately (verified with a Bose NC 700 HP).

### Conversion: `CaptureBufferConverter`

- Averages all channels of a multi-channel buffer into mono first, so a voice on any channel is kept. `AVAudioConverter`'s `downmix` is not used: it outputs silence for discrete layouts with more than 2 channels.
- Creates an `AVAudioConverter` from the first mono buffer's format to 16kHz mono Float32.
- Hands each hardware buffer to the converter once, then returns `.noDataNow`. Supplying the same buffer again duplicates audio when buffers are small (512 frames from the AUHAL).
- Sizes the output buffer by rounding up, plus one frame, so fractional frames (512 frames at 48kHz give 170.67 at 16kHz) are not left in the converter.

## Preserved behaviour

- `startCapture()` throws `audioRecordingFailed("Already capturing")` if a session is active.
- `stopCapture()` returns the captured samples and tears down; `cancelCapture()` discards them.
- Audio stays in memory only (`[Float]`), as described in the privacy guarantees.
- `StateManager.beginRecording()` resolves the selected device UID on every recording, and uses the system default when the UID is not found.
- `availableInputDevices()`, `deviceIDForUID()` and `setInputDevice()` keep their signatures.

## Testing

Unit tests in `wisprTests/AudioCaptureConversionTests.swift`, no audio hardware needed:

- `CaptureBufferConverter`: 512-frame/48kHz and 4410-frame/44.1kHz buffers convert to the right number of samples with no duplicated audio; an empty buffer produces nothing; a voice on channel 2 of a stereo buffer, or channel 3 of a 4-channel buffer, is kept.
- `ConfigurationChangeRecovery`, with a fake restart and `AudioEngine`'s restart limit: 3 restarts then a failure; a failed restart reports a failure; a cancelled restart reports nothing.

Manual tests with a Bluetooth headset:

| Setup | Expected |
|---|---|
| System Default, headset is the default | Records and transcribes; a configuration change mid-recording restarts capture |
| Built-in mic selected, headset is the default | Headset stays in A2DP, no beeps, built-in mic is used |
| Headset selected | Records and transcribes through the dedicated input unit |

The configuration-change notification wiring, the engine-running check and multi-channel capture through the AUHAL need real hardware and are not unit tested.
