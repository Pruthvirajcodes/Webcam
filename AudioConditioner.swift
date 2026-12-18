import Accelerate
import AVFoundation
import Foundation

/// Strictly causal, zero-dependency real-time speech front-end for `Webcam.app`.
///
/// Architecture guarantees:
/// - **Zero MP4 contamination:** Call ONLY on the copied 16 kHz mono Float32 `AVAudioPCMBuffer`
///   produced by `PCMConverter.convert(_:)` on `Webcam.speech` (NEVER mutate the capture
///   `CMSampleBuffer` shared with `Recorder.sound` / `AVAssetWriterInput`).
/// - **Zero algorithmic lookahead latency:** Processes strictly causal 10 ms sub-frames (160 samples
///   @ 16 kHz) using `Accelerate/vDSP` (~10–20 µs per 10 ms frame on Apple Silicon M2).
/// - **No waveform silence gating or neural denoising:** Track 07 ground-truth WER ablations across
///   Parakeet TDT 110M, Kroko Zipformer, and Whisper `small.en` proved that inline waveform gating
///   and neural denoisers (GTCRN, RNNoise) degrade quiet-speech WER by +3% to +28% despite higher SNR.
///   Instead, use an external Silero VAD v5 on the *control plane* (gating ASR chunk submission),
///   while this conditioner delivers clean, un-pumped, DC-free speech to the ASR encoder.
///
/// Signal chain (per 10 ms causal frame):
///   1. 1st-order causal DC blocker (fc ≈ 20 Hz, pole R = exp(-2π·20/sr)):
///      Eliminates Logitech Brio 100's measured +0.0078 (-42.1 dBFS) hardware DC bias (>90 dB rejection)
///      without attenuating or phase-distorting male vocal F0 (85–130 Hz), unlike an 80 Hz 2nd-order HPF.
///   2. Causal Noise-Floor-Aware Slow Macro Speech Leveler:
///      Tracks minimum-statistics noise floor, rejects isolated keyboard clicks via crest factor & 40 ms
///      persistence, locks quickly on initial quiet speech, then glides slowly (tau_up = 550 ms,
///      tau_down = 200 ms) toward -22 dBFS — preserving intra-word syllable dynamics.
///      Noise-ceiling capped (noise_out <= -46 dBFS) and gain-clamped [0, +14 dB] so normal/loud mics
///      pass through at 0 dB untouched.
///   3. Zero-zipper per-sample linear gain ramp (`vDSP_vrampmul`) + 0-sample-latency smooth `tanh`
///      soft-knee peak limiter (knee -3 dBFS / 0.708, ceiling -1 dBFS / 0.891).
public final class AudioConditioner {

    public struct Configuration: Sendable {
        /// Sample rate in Hz (16_000 for ASR tap; 48_000 also supported).
        public var sampleRate: Double = 16_000.0
        /// Causal analysis frame duration in milliseconds (default 10 ms = 160 samples @ 16 kHz).
        public var frameDurationMs: Double = 10.0
        /// 1st-order DC blocker corner frequency in Hz (20 Hz preserves male F0 85–130 Hz).
        public var dcBlockerCutoffHz: Double = 20.0
        /// Target macro speech RMS in dBFS (-22 dBFS keeps quiet Brio voice clean without over-boosting noise).
        public var targetSpeechRMSdBFS: Float = -22.0
        /// Maximum upward gain in dB (+14 dB matches/beats static +12 dB on quiet speech without clipping).
        public var maxGainDB: Float = 14.0
        /// Minimum gain in dB (0 dB leaves normal/loud voices completely untouched).
        public var minGainDB: Float = 0.0
        /// Maximum allowed output noise floor in dBFS (prevents quiet-room noise inflation).
        public var maxOutputNoiseDBFS: Float = -46.0
        /// Slow upward macro gain time constant in seconds (prevents intra-syllable pumping).
        public var boostTauSeconds: Double = 0.55
        /// Downward macro gain time constant in seconds.
        public var attackTauSeconds: Double = 0.20
        /// Fast initial lock-on time constant for the first ~250 ms of quiet speech.
        public var initialLockTauSeconds: Double = 0.10
        /// Number of confirmed speech frames (10 ms each) using fast initial lock-on.
        public var initialLockFrames: Int = 25
        /// Minimum SNR above estimated noise floor (dB) to qualify as candidate speech.
        public var speechSNRThresholdDB: Float = 7.5
        /// Absolute RMS floor (dBFS) below which frames are never treated as speech.
        public var absoluteSpeechFloorDBFS: Float = -55.0
        /// Crest factor ceiling (dB) above which a frame is treated as an impulsive click, not speech.
        public var clickCrestThresholdDB: Float = 14.0
        /// Consecutive candidate frames (4 × 10 ms = 40 ms) required to reject 10–30 ms keyboard clicks.
        public var speechConfirmFrames: Int = 4
        /// Hangover frames (25 × 10 ms = 250 ms) after speech ends before noise floor resumes upward drift.
        public var hangoverFrames: Int = 25
        /// Soft-knee peak limiter threshold (linear amplitude; 0.708 ≈ -3.0 dBFS).
        public var limiterKneeLinear: Float = 0.708
        /// Hard ceiling of smooth tanh limiter (linear amplitude; 0.891 ≈ -1.0 dBFS).
        public var limiterCeilingLinear: Float = 0.891

        public init() {}
    }

    /// Snapshot of live diagnostics useful for UI voice meter & telemetry.
    public struct Telemetry: Sendable {
        /// Current applied macro gain in dB (`0 ... +14 dB`).
        public let gainDB: Float
        /// Estimated causal background noise floor in dBFS.
        public let noiseFloorDBFS: Float
        /// DC-blocked perceptual normalized voice level in `0...1` (replaces DC-biased `rmsLevel`).
        public let normalizedLevel: Float
        /// Whether the internal causal gate currently considers speech active.
        public let isSpeechActive: Bool
    }

    public let config: Configuration
    public private(set) var telemetry = Telemetry(
        gainDB: 0, noiseFloorDBFS: -64, normalizedLevel: 0, isSpeechActive: false
    )

    private let frameLength: Int
    private let dcPoleR: Float
    private let alphaBoost: Float
    private let alphaAttack: Float
    private let alphaFastInit: Float

    // 1st-order DC blocker state: y[n] = x[n] - x[n-1] + R * y[n-1]
    private var dcPrevX: Float = 0
    private var dcPrevY: Float = 0

    // Macro-AGC & noise-floor state
    private var noiseFloorDB: Float = -64.0
    private var noiseInitialized: Bool = false
    private var speechRMSEMAdB: Float = -26.0
    private var speechFramesSeen: Int = 0
    private var gainDB: Float = 0.0
    private var prevLinearGain: Float = 1.0
    private var consecutiveCandidates: Int = 0
    private var hangoverRemaining: Int = 0

    public init(configuration: Configuration = Configuration()) {
        self.config = configuration
        self.frameLength = max(32, Int((configuration.sampleRate * configuration.frameDurationMs / 1000.0).rounded()))
        let dt = Double(self.frameLength) / configuration.sampleRate
        self.dcPoleR = Float(exp(-2.0 * Double.pi * configuration.dcBlockerCutoffHz / configuration.sampleRate))
        self.alphaBoost = Float(1.0 - exp(-dt / max(0.01, configuration.boostTauSeconds)))
        self.alphaAttack = Float(1.0 - exp(-dt / max(0.01, configuration.attackTauSeconds)))
        self.alphaFastInit = Float(1.0 - exp(-dt / max(0.01, configuration.initialLockTauSeconds)))
    }

    /// Resets filter and AGC state (call when switching microphones or starting a new speech session).
    public func reset() {
        dcPrevX = 0
        dcPrevY = 0
        noiseFloorDB = -64.0
        noiseInitialized = false
        speechRMSEMAdB = -26.0
        speechFramesSeen = 0
        gainDB = 0.0
        prevLinearGain = 1.0
        consecutiveCandidates = 0
        hangoverRemaining = 0
        telemetry = Telemetry(gainDB: 0, noiseFloorDBFS: -64, normalizedLevel: 0, isSpeechActive: false)
    }

    /// Conditions an isolated mono Float32 `AVAudioPCMBuffer` in place (e.g. output of `PCMConverter`).
    /// Never call this on a shared buffer that is also written to MP4!
    @discardableResult
    public func processInPlace(_ buffer: AVAudioPCMBuffer, externalSpeechHint: Bool? = nil) -> Telemetry {
        guard let channelData = buffer.floatChannelData, buffer.frameLength > 0 else {
            return telemetry
        }
        let samples = UnsafeMutableBufferPointer(start: channelData[0], count: Int(buffer.frameLength))
        return processInPlace(samples, externalSpeechHint: externalSpeechHint)
    }

    /// Conditions a contiguous Float32 PCM buffer in place in strictly causal 10 ms slices.
    /// - Parameters:
    ///   - samples: Mono Float32 PCM samples (`-1.0 ... 1.0`).
    ///   - externalSpeechHint: Optional speech flag from an external causal VAD (e.g. Silero VAD v5
    ///     run on DC-blocked audio). Pass `nil` to use the built-in zero-dependency causal gate.
    @discardableResult
    public func processInPlace(
        _ samples: UnsafeMutableBufferPointer<Float>,
        externalSpeechHint: Bool? = nil
    ) -> Telemetry {
        guard let base = samples.baseAddress, samples.count > 0 else { return telemetry }

        var offset = 0
        let total = samples.count
        while offset < total {
            let count = min(frameLength, total - offset)
            let ptr = base.advanced(by: offset)
            processSubframe(ptr, count: count, externalSpeechHint: externalSpeechHint)
            offset += count
        }
        return telemetry
    }

    private func processSubframe(_ ptr: UnsafeMutablePointer<Float>, count: Int, externalSpeechHint: Bool?) {
        // 1. Strictly causal 1st-order DC blocker (20 Hz): y[n] = x[n] - x[n-1] + R * y[n-1]
        var xPrev = dcPrevX
        var yPrev = dcPrevY
        let r = dcPoleR
        for i in 0..<count {
            let x = ptr[i]
            let y = x - xPrev + r * yPrev
            xPrev = x
            yPrev = y
            ptr[i] = y
        }
        dcPrevX = xPrev
        dcPrevY = yPrev

        // 2. Vectorized frame RMS & peak magnitude via Accelerate/vDSP
        var rms: Float = 0
        var peak: Float = 0
        vDSP_rmsqv(ptr, 1, &rms, vDSP_Length(count))
        vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(count))

        let rmsDB = Self.dBFS(rms)
        let peakDB = Self.dBFS(peak)
        let crestDB = peakDB - rmsDB

        // Initialize causal noise floor from first non-silent frame
        if !noiseInitialized && rmsDB > -90.0 {
            noiseFloorDB = min(max(rmsDB, -72.0), -44.0)
            noiseInitialized = true
        }

        // 3. Speech gate (rejects isolated 10-30 ms mechanical keyboard clicks)
        let isSpeechForAGC: Bool
        let activeSpeech: Bool
        if let hint = externalSpeechHint {
            isSpeechForAGC = hint && rmsDB > -58.0 && crestDB < (config.clickCrestThresholdDB + 0.5)
            activeSpeech = isSpeechForAGC
        } else {
            let candidate =
                (rmsDB > noiseFloorDB + config.speechSNRThresholdDB) &&
                (rmsDB > config.absoluteSpeechFloorDBFS) &&
                (crestDB < config.clickCrestThresholdDB)
            consecutiveCandidates = candidate ? (consecutiveCandidates + 1) : 0
            if consecutiveCandidates >= config.speechConfirmFrames {
                hangoverRemaining = config.hangoverFrames
                activeSpeech = true
            } else if hangoverRemaining > 0 {
                hangoverRemaining -= 1
                activeSpeech = true
            } else {
                activeSpeech = false
            }
            isSpeechForAGC = candidate && activeSpeech
        }

        // 4. Causal minimum-statistics noise floor tracker (ignores high-crest clicks)
        if rmsDB > -90.0 && crestDB < (config.clickCrestThresholdDB - 0.5) {
            if rmsDB < noiseFloorDB {
                noiseFloorDB += 0.15 * (rmsDB - noiseFloorDB)
            } else if !activeSpeech {
                noiseFloorDB += 0.004 * (rmsDB - noiseFloorDB)
            }
            noiseFloorDB = min(max(noiseFloorDB, -75.0), -36.0)
        }

        // 5. Slow macro-gain adaptation (ONLY during confirmed speech; FREEZE during silence)
        if isSpeechForAGC {
            if speechFramesSeen == 0 {
                speechRMSEMAdB = rmsDB
            } else {
                let emaAlpha: Float = speechFramesSeen < config.initialLockFrames ? 0.20 : 0.03
                speechRMSEMAdB += emaAlpha * (rmsDB - speechRMSEMAdB)
            }
            speechFramesSeen += 1

            let rawNeeded = config.targetSpeechRMSdBFS - speechRMSEMAdB
            let noiseCap = max(0.0, config.maxOutputNoiseDBFS - noiseFloorDB)
            let desired = max(config.minGainDB, min(rawNeeded, config.maxGainDB, noiseCap))

            let alpha: Float
            if speechFramesSeen <= config.initialLockFrames && desired > gainDB {
                alpha = alphaFastInit
            } else if desired < gainDB {
                alpha = alphaAttack
            } else {
                alpha = alphaBoost
            }
            gainDB += alpha * (desired - gainDB)
        }

        // 6. Zero-zipper linear gain ramp via vDSP_vrampmul
        let targetLinear = Self.linearAmp(fromDB: gainDB)
        var startGain = prevLinearGain
        var stepGain = count > 1 ? (targetLinear - prevLinearGain) / Float(count - 1) : 0
        vDSP_vrampmul(ptr, 1, &startGain, &stepGain, ptr, 1, vDSP_Length(count))
        prevLinearGain = targetLinear

        // 7. Zero-latency smooth tanh soft-knee peak limiter (knee -3 dBFS, ceiling -1 dBFS)
        let knee = config.limiterKneeLinear
        let ceiling = config.limiterCeilingLinear
        let headroom = max(1e-4, ceiling - knee)
        let invHeadroom = 1.0 / headroom

        var postPeak: Float = 0
        vDSP_maxmgv(ptr, 1, &postPeak, vDSP_Length(count))
        if postPeak > knee {
            for i in 0..<count {
                let v = ptr[i]
                let mag = abs(v)
                if mag > knee {
                    let limited = knee + headroom * tanhf((mag - knee) * invHeadroom)
                    ptr[i] = v >= 0 ? limited : -limited
                }
            }
        }

        // Update perceptual voice level meter (0...1, -52 dBFS -> 0.0, -6 dBFS -> 1.0) on DC-blocked audio
        let postRMSdB = rmsDB + gainDB
        let norm = min(1.0, max(0.0, (postRMSdB + 52.0) / 46.0))
        telemetry = Telemetry(
            gainDB: gainDB,
            noiseFloorDBFS: noiseFloorDB,
            normalizedLevel: norm < 0.01 ? 0 : norm,
            isSpeechActive: activeSpeech
        )
    }

    @inline(__always)
    private static func dBFS(_ amplitude: Float) -> Float {
        20.0 * log10f(max(abs(amplitude), 1e-10))
    }

    @inline(__always)
    private static func linearAmp(fromDB db: Float) -> Float {
        powf(10.0, db / 20.0)
    }
}
