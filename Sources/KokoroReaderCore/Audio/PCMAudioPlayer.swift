import Foundation
import AVFoundation

/// Low-latency PCM audio player built on `AVAudioEngine` + `AVAudioPlayerNode`.
/// Provides sub-millisecond playback timing for synchronized word-level highlighting,
/// clean pause/resume, and automatic recovery across macOS audio device changes.
@MainActor
public final class PCMAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let inputFormat: AVAudioFormat
    private var configObserver: NSObjectProtocol?

    private var isPlayingBuffer = false
    private var isPausedState = false
    private var currentDuration: Double = 0
    private var currentToken: UUID?
    private var completionHandler: (() -> Void)?

    public init(sampleRate: Double = 24_000) {
        self.inputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: inputFormat)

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

    /// Play a single sentence's raw 16-bit signed little-endian mono PCM buffer.
    /// Calls `onFinished` on the main actor once the audio finishes playing naturally (not on stop).
    public func play(audio: SynthesizedAudio, onFinished: @escaping @MainActor () -> Void) throws {
        stop()

        guard let buffer = makeFloatPCMBuffer(from: audio.pcmData, sampleRate: audio.sampleRate) else {
            onFinished()
            return
        }

        try ensureEngineRunning()

        let token = UUID()
        currentToken = token
        currentDuration = audio.duration
        isPlayingBuffer = true
        isPausedState = false
        completionHandler = onFinished

        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.currentToken == token else { return }
                self.isPlayingBuffer = false
                self.isPausedState = false
                let cb = self.completionHandler
                self.completionHandler = nil
                cb?()
            }
        }
        playerNode.play()
    }

    public func pause() {
        guard isPlayingBuffer, !isPausedState else { return }
        playerNode.pause()
        isPausedState = true
    }

    public func resume() {
        guard isPlayingBuffer, isPausedState else { return }
        try? ensureEngineRunning()
        playerNode.play()
        isPausedState = false
    }

    public func stop() {
        currentToken = nil
        completionHandler = nil
        isPlayingBuffer = false
        isPausedState = false
        currentDuration = 0
        playerNode.stop()
    }

    /// Current playback position in seconds within the active sentence buffer.
    public func currentTime() -> Double? {
        guard isPlayingBuffer,
              let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else {
            return nil
        }
        let t = Double(playerTime.sampleTime) / playerTime.sampleRate
        return max(0, min(t, currentDuration))
    }

    // MARK: - Helpers

    private func ensureEngineRunning() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    private func handleConfigurationChange() {
        // Reconnect and restart engine if hardware output device changed (e.g., AirPods switch)
        let wasPlaying = isPlayingBuffer && !isPausedState
        if !engine.isRunning {
            try? engine.start()
        }
        if wasPlaying {
            playerNode.play()
        }
    }

    private func makeFloatPCMBuffer(from pcm16Data: Data, sampleRate: Double) -> AVAudioPCMBuffer? {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return nil }

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) ?? inputFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channelData = buffer.floatChannelData?[0] else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcm16Data.withUnsafeBytes { rawBuffer in
            let int16Ptr = rawBuffer.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                channelData[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
            }
        }
        return buffer
    }
}
