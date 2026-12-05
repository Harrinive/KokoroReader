import Foundation
import AVFoundation

/// Low-latency PCM audio player built on `AVAudioEngine` -> `AVAudioPlayerNode` -> `AVAudioUnitTimePitch`.
///
/// Key audio engineering choices:
/// 1. Pitch-preserving speed scaling via Apple's native `AVAudioUnitTimePitch` allows Kokoro to always
///    synthesize at crisp 1.0x articulation (preventing Kokoro's high-speed duration compression &
///    leading-silence trimmer from chopping short opening words like "The" / "In" / "But"), while also
///    making speed adjustments take effect instantaneously mid-sentence without re-synthesizing.
/// 2. Clean silence lead-in padding prevents macOS CoreAudio / Bluetooth (AirPods) output wake-up ramps
///    from muffling or clipping the attack of the first word, while compensating `currentTime()` so
///    word-level highlighting stays sub-millisecond synchronized.
@MainActor
public final class PCMAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let inputFormat: AVAudioFormat
    private var configObserver: NSObjectProtocol?

    private var isPlayingBuffer = false
    private var isPausedState = false
    private var isEngineWarm = false
    private var configChangedWhilePaused = false
    private var currentContentDuration: Double = 0
    private var currentLeadInSeconds: Double = 0
    private var currentToken: UUID?
    private var completionHandler: (() -> Void)?

    public init(sampleRate: Double = 24_000) {
        self.inputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        timePitch.pitch = 0
        timePitch.rate = 1.0
        timePitch.overlap = 8.0

        engine.attach(playerNode)
        engine.attach(timePitch)
        engine.connect(playerNode, to: timePitch, format: inputFormat)
        engine.connect(timePitch, to: engine.mainMixerNode, format: inputFormat)

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleConfigurationChange()
            }
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        playerNode.stop()
        engine.stop()
    }

    /// Update pitch-preserving playback speed live (takes effect immediately even mid-sentence).
    public func setPlaybackRate(_ rate: Double) {
        let clamped = Float(min(4.0, max(0.25, rate)))
        timePitch.rate = clamped
    }

    /// Pre-initialize the audio graph silently while the first TTS request is in flight.
    public func prewarm() {
        if !engine.isRunning {
            engine.prepare()
        }
    }

    /// Play a single sentence's raw 16-bit signed little-endian mono PCM buffer at `playbackRate`.
    /// Calls `onFinished` on the main actor once the audio finishes playing naturally (not on stop).
    public func play(
        audio: SynthesizedAudio,
        playbackRate: Double = 1.0,
        onFinished: @escaping @MainActor () -> Void
    ) throws {
        // Cancel any previous sentence's completion callback; keep track of whether audio output was already active
        let wasAlreadyWarm = isEngineWarm && engine.isRunning
        cancelCurrentPlayback(resetWarmState: false)

        // Longer lead-in when waking CoreAudio / Bluetooth DAC from idle; short clean breath between sentences.
        // Scale in source seconds so wall-clock lead-in remains ~90ms (cold) / ~30ms (warm) even at 2x speed.
        let wallLeadIn: Double = wasAlreadyWarm ? 0.030 : 0.095
        let clampedRate = min(4.0, max(0.25, playbackRate))
        let sourceLeadIn = wallLeadIn * clampedRate
        let wallTailPad: Double = 0.035
        let sourceTailPad = wallTailPad * clampedRate

        guard let buffer = makeFloatPCMBuffer(
            from: audio.pcmData,
            sampleRate: audio.sampleRate,
            leadInSeconds: sourceLeadIn,
            tailPadSeconds: sourceTailPad
        ) else {
            onFinished()
            return
        }

        timePitch.rate = Float(clampedRate)
        try ensureEngineRunning()

        let token = UUID()
        currentToken = token
        currentContentDuration = audio.duration
        currentLeadInSeconds = sourceLeadIn
        isPlayingBuffer = true
        isPausedState = false
        isEngineWarm = true
        configChangedWhilePaused = false
        completionHandler = onFinished

        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.currentToken == token else { return }
                if self.isPausedState {
                    // CoreAudio flushed the scheduled buffer during a route change while paused;
                    // mark for clean replay on resume instead of advancing sentences in the background.
                    self.configChangedWhilePaused = true
                    return
                }
                self.isPlayingBuffer = false
                self.isPausedState = false
                let cb = self.completionHandler
                self.completionHandler = nil
                cb?()
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    public func pause() {
        guard isPlayingBuffer, !isPausedState else { return }
        playerNode.pause()
        isPausedState = true
        if engine.isRunning {
            engine.pause()
        }
        isEngineWarm = false
    }

    /// Resumes a paused buffer. Returns `false` if audio hardware changed while paused
    /// or no resumable buffer is loaded, allowing callers to replay the sentence cleanly.
    @discardableResult
    public func resume() -> Bool {
        guard isPlayingBuffer, isPausedState, !configChangedWhilePaused else { return false }
        do {
            try ensureEngineRunning()
            playerNode.play()
            isPausedState = false
            isEngineWarm = true
            return true
        } catch {
            return false
        }
    }

    public func stop() {
        cancelCurrentPlayback(resetWarmState: true)
    }

    /// Current playback position in seconds within the active sentence's original Kokoro timeline
    /// (excluding lead-in silence padding).
    public func currentTime() -> Double? {
        guard isPlayingBuffer,
              let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else {
            return nil
        }
        let rawSeconds = Double(playerTime.sampleTime) / playerTime.sampleRate
        let adjusted = rawSeconds - currentLeadInSeconds
        return max(0, min(adjusted, currentContentDuration))
    }

    // MARK: - Helpers

    private func cancelCurrentPlayback(resetWarmState: Bool) {
        currentToken = nil
        completionHandler = nil
        isPlayingBuffer = false
        isPausedState = false
        configChangedWhilePaused = false
        currentContentDuration = 0
        currentLeadInSeconds = 0
        playerNode.stop()
        if resetWarmState {
            isEngineWarm = false
            if engine.isRunning {
                engine.pause()
            }
        }
    }

    private func ensureEngineRunning() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    private func handleConfigurationChange() {
        if isPausedState {
            configChangedWhilePaused = true
            isEngineWarm = false
            return
        }
        let wasPlaying = isPlayingBuffer
        isEngineWarm = false
        if wasPlaying {
            if !engine.isRunning {
                try? engine.start()
            }
            playerNode.play()
        }
    }

    private func makeFloatPCMBuffer(
        from pcm16Data: Data,
        sampleRate: Double,
        leadInSeconds: Double,
        tailPadSeconds: Double
    ) -> AVAudioPCMBuffer? {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return nil }

        let leadInFrames = max(0, Int((leadInSeconds * sampleRate).rounded()))
        let tailFrames = max(0, Int((tailPadSeconds * sampleRate).rounded()))
        let totalFrames = leadInFrames + sampleCount + tailFrames

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) ?? inputFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
              let channelData = buffer.floatChannelData?[0] else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(totalFrames)

        // Zero-fill lead-in and tail silence pads
        if leadInFrames > 0 {
            channelData.initialize(repeating: 0, count: leadInFrames)
        }
        if tailFrames > 0 {
            (channelData + leadInFrames + sampleCount).initialize(repeating: 0, count: tailFrames)
        }

        // Convert Int16 PCM -> Float32 with a gentle 3ms anti-click fade on edges
        let fadeSamples = min(sampleCount / 4, Int(0.003 * sampleRate))
        pcm16Data.withUnsafeBytes { rawBuffer in
            let int16Ptr = rawBuffer.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                var sample = Float(Int16(littleEndian: int16Ptr[i])) * scale
                if fadeSamples > 0 {
                    if i < fadeSamples {
                        sample *= Float(i) / Float(fadeSamples)
                    } else if i >= sampleCount - fadeSamples {
                        sample *= Float(sampleCount - 1 - i) / Float(fadeSamples)
                    }
                }
                channelData[leadInFrames + i] = sample
            }
        }
        return buffer
    }
}
