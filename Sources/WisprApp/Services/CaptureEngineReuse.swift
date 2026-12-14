//
//  CaptureEngineReuse.swift
//  wispr
//

import AVFoundation

/// Decides whether the `AVAudioEngine` kept between dictations can be used again (#144).
///
/// The engine is prepared at launch and kept after each stop, so the next press starts
/// faster (#114). Its input node caches the formats of the device it was built for.
nonisolated enum CaptureEngineReuse {
    /// Whether the kept engine's graph no longer matches the format the tap would use.
    ///
    /// A `nil` tap format means the tap uses the node's output format. `installTap` raises
    /// an NSException, which Swift can't catch, when the tap rate differs from the node's
    /// input rate; a stale output rate makes `start()` fail with -10868 instead.
    static func needsNewEngine(nodeInput: AVAudioFormat, nodeOutput: AVAudioFormat, tap: AVAudioFormat?) -> Bool {
        (tap ?? nodeOutput).sampleRate != nodeInput.sampleRate
    }
}
