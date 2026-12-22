import Foundation
import AVFoundation
import MediaToolbox
import os
import DJukeboxCommon

// AVPlayer.volume is capped at 1.0, so it can only attenuate. To BOOST local
// (streaming) playback above unity — matching what the server does with
// AVAudioUnitEQ — we tap the decoded PCM with an MTAudioProcessingTap and
// multiply every sample by a gain factor > 1.0. The tap sits on the AVPlayer's
// decoded output, so streaming/buffering is untouched.
//
// Each AVPlayerItem gets its OWN PlaybackGain (and its own tap), so a track's
// gain can never bleed into the next one during the queue transition. The state
// is read on the realtime audio thread and written from the main / networking
// threads, so it is guarded by an OSAllocatedUnfairLock (iOS 16+/macOS 13+). The
// critical section is a two-field copy — negligible cost on the audio thread, and
// contention is effectively nil (writes are rare: per-track and slider drags).
// @unchecked Sendable: all mutable state lives behind the lock.
public final class PlaybackGain: @unchecked Sendable {
    private struct State {
        var linearGain: Float = 1.0   // 1.0 = unity, 2.0 = +6 dB, etc.
        var isFloat: Bool = true      // is the tap's negotiated format 32-bit float?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    // The shared sink the tap writes per-channel output peaks to (for the VU
    // meter). Optional so a gain tap can exist without metering; immutable after
    // init, so it is safe to read from the realtime audio thread. All taps for a
    // player point at the same meter — only one track plays at a time, so whichever
    // tap is live owns the current levels.
    let levelMeter: AudioLevelMeter?

    public init(levelMeter: AudioLevelMeter? = nil) {
        self.levelMeter = levelMeter
    }

    // Same units as the server: decibels in, linear multiplier stored. Boost is
    // capped at the per-track +24 dB, but the value passed here is the COMBINED
    // per-track + master level, and the master attenuation can pull it well below
    // -24, so the low end is bounded only by the pipeline's -96 dB floor.
    public func setDecibels(_ db: Double) {
        let clamped = max(-96.0, min(24.0, db))
        let linear = Float(pow(10.0, clamped / 20.0))
        state.withLock { $0.linearGain = linear }
    }

    var linearGain: Float { state.withLock { $0.linearGain } }

    fileprivate func setIsFloat(_ value: Bool) {
        state.withLock { $0.isFloat = value }
    }

    // one locked read for the audio callback
    fileprivate var snapshot: (gain: Float, isFloat: Bool) {
        state.withLock { ($0.linearGain, $0.isFloat) }
    }

    // Builds an audio mix carrying a fresh tap bound to this gain, for one asset's
    // audio track. Attach it to an AVPlayerItem via `item.audioMix`.
    func makeAudioMix(for track: AVAssetTrack) -> AVAudioMix {
        // +1 retain handed to the tap via clientInfo; released in gainTapFinalize
        let clientInfo = UnsafeMutableRawPointer(Unmanaged.passRetained(self).toOpaque())
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: clientInfo,
            init: gainTapInit,
            finalize: gainTapFinalize,
            prepare: gainTapPrepare,
            unprepare: gainTapUnprepare,
            process: gainTapProcess)

        // MTAudioProcessingTapCreate's out-parameter type changed across SDKs:
        // Swift 6.1 toolchains (Xcode 16.x) import it as Unmanaged<MTAudioProcessingTap>?
        // (manual retain/release), while Swift 6.2+ toolchains (Xcode 26+) bridge it
        // directly as MTAudioProcessingTap? (ARC-managed). Our CI matrix runs both.
        #if swift(>=6.2)
        var tap: MTAudioProcessingTap?
        #else
        var tap: Unmanaged<MTAudioProcessingTap>?
        #endif
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                kMTAudioProcessingTapCreationFlag_PreEffects, &tap)

        let params = AVMutableAudioMixInputParameters(track: track)
        if status == noErr, let tap = tap {
            #if swift(>=6.2)
            params.audioTapProcessor = tap
            #else
            params.audioTapProcessor = tap.takeRetainedValue()
            #endif
        } else {
            // creation failed → gainTapFinalize won't run, so balance the retain
            Unmanaged<PlaybackGain>.fromOpaque(clientInfo).release()
            Log.e("could not create audio gain tap: \(status)")
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }
}

// Escape hatch for handing a non-Sendable AVFoundation object (AVPlayerItem /
// AVAudioMix) across a Sendable callback boundary. Safe here because the boxed
// value is only ever touched on the main thread.
final class UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - MTAudioProcessingTap C callbacks (non-capturing; state via tap storage)

private let gainTapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    // stash the (already-retained) PlaybackGain pointer for the other callbacks
    tapStorageOut.pointee = clientInfo
}

private let gainTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    // balance the passRetained() done when the tap was created
    Unmanaged<PlaybackGain>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private let gainTapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
    let gain = Unmanaged<PlaybackGain>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let asbd = processingFormat.pointee
    gain.setIsFloat((asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32)
}

private let gainTapUnprepare: MTAudioProcessingTapUnprepareCallback = { _ in }

// Largest |sample| over a channel, walking every `stride`-th float from `start`.
// stride 1 = non-interleaved (one buffer per channel); stride N = interleaved.
@inline(__always)
private func peakAbs(_ p: UnsafeMutablePointer<Float>, count: Int,
                     stride: Int = 1, start: Int = 0) -> Float {
    var peak: Float = 0
    var i = start
    while i < count {
        let a = abs(p[i])
        if a > peak { peak = a }
        i += stride
    }
    return peak
}

private let gainTapProcess: MTAudioProcessingTapProcessCallback = {
    tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in

    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                    flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }

    let playbackGain = Unmanaged<PlaybackGain>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let (gain, isFloat) = playbackGain.snapshot
    // we can only touch 32-bit float PCM; leave anything else untouched (and
    // unmeasured — the meter simply reads zero and the tube rests)
    guard isFloat else { return }

    let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)

    // apply the boost/attenuation (skip the multiply entirely at unity)
    if gain != 1.0 {
        for buffer in buffers {
            guard let raw = buffer.mData else { continue }
            let samples = raw.assumingMemoryBound(to: Float.self)
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            for i in 0 ..< count { samples[i] *= gain }
        }
    }

    // measure the post-gain per-channel peak for the VU meter. Handle both the
    // non-interleaved layout (one buffer per channel) and the interleaved one
    // (a single buffer of L,R,L,R…); mono mirrors its one channel to both tubes.
    guard let meter = playbackGain.levelMeter else { return }
    var leftPeak: Float = 0
    var rightPeak: Float = 0
    if buffers.count >= 2 {
        if let l = buffers[0].mData {
            leftPeak = peakAbs(l.assumingMemoryBound(to: Float.self),
                               count: Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.stride)
        }
        if let r = buffers[1].mData {
            rightPeak = peakAbs(r.assumingMemoryBound(to: Float.self),
                                count: Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.stride)
        }
    } else if let only = buffers.first, let raw = only.mData {
        let p = raw.assumingMemoryBound(to: Float.self)
        let count = Int(only.mDataByteSize) / MemoryLayout<Float>.stride
        let channels = Int(only.mNumberChannels)
        if channels >= 2 {
            leftPeak = peakAbs(p, count: count, stride: channels, start: 0)
            rightPeak = peakAbs(p, count: count, stride: channels, start: 1)
        } else {
            leftPeak = peakAbs(p, count: count)
            rightPeak = leftPeak
        }
    }
    meter.record(left: leftPeak, right: rightPeak)
}
