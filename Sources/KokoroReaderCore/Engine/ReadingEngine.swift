import Foundation

/// Central state machine & streaming pipeline coordinating capture, lazy auto-continuation,
/// lookahead TTS prefetching, sample-accurate PCM playback, and synchronized word highlighting.
@MainActor
public final class ReadingEngine {
    public typealias SnapshotObserver = @MainActor (PlaybackSnapshot) -> Void

    public private(set) var settings: ReaderSettings
    public private(set) var state: SessionState = .idle

    private let captureManager: CaptureManager
    private let ttsProvider: TTSProvider
    private let audioPlayer: PCMAudioPlayer
    private let wordAligner: WordAligner

    private var observers: [(UUID, SnapshotObserver)] = []

    // Active reading session state
    private var sessionGeneration: Int = 0
    private var activeSession: DocumentSession?
    private var queue: [SentenceUnit] = []
    private var currentIndex: Int = 0
    private var continuationExhausted: Bool = false
    private var continuationStopReason: ContinuationStopReason?

    // Producer-consumer prefetch cache keyed by SentenceUnit.id
    private var prefetchTasks: [UUID: Task<(SynthesizedAudio, [AlignedWord]), Error>] = [:]
    private var activePlaybackTask: Task<Void, Never>?

    // Highlight synchronization clock
    private var activeAlignedWords: [AlignedWord] = []
    private var lastEmittedWord: AlignedWord?
    private var lastEmittedWordRange: NSRange?
    private var highlightTimer: Timer?

    public init(
        settings: ReaderSettings = .load(),
        captureManager: CaptureManager = CaptureManager(),
        ttsProvider: TTSProvider? = nil,
        audioPlayer: PCMAudioPlayer? = nil,
        wordAligner: WordAligner = WordAligner()
    ) {
        self.settings = settings
        self.captureManager = captureManager
        self.audioPlayer = audioPlayer ?? PCMAudioPlayer()
        self.wordAligner = wordAligner
        if let provider = ttsProvider {
            self.ttsProvider = provider
        } else {
            let initialURL = settings.baseURL
            self.ttsProvider = KokoroFastAPIProvider(baseURL: initialURL)
        }
    }

    // MARK: - Observer Registration (Extensible UI Hook)

    @discardableResult
    public func addObserver(_ observer: @escaping SnapshotObserver) -> UUID {
        let id = UUID()
        observers.append((id, observer))
        observer(currentSnapshot())
        return id
    }

    public func removeObserver(_ id: UUID) {
        observers.removeAll { $0.0 == id }
    }

    // MARK: - Settings & Provider Queries

    public func updateSettings(_ transform: (inout ReaderSettings) -> Void) {
        let oldVoice = settings.voice
        let oldSpeed = settings.speed
        transform(&settings)
        settings.save()

        // Speed is applied live via pitch-preserving AVAudioUnitTimePitch, so changing speed
        // takes effect immediately mid-sentence without invalidating prefetched 1.0x audio!
        if settings.speed != oldSpeed {
            audioPlayer.setPlaybackRate(settings.speed)
        }

        // If voice changed mid-session, invalidate not-yet-played prefetched sentences.
        if settings.voice != oldVoice {
            let activeID = (currentIndex < queue.count) ? queue[currentIndex].id : nil
            for (id, task) in prefetchTasks where id != activeID {
                task.cancel()
                prefetchTasks.removeValue(forKey: id)
            }
            if state == .speaking || state == .loading {
                schedulePrefetch(from: currentIndex)
            }
        }
        emitSnapshot()
    }

    public func checkTTSHealth() async -> Bool {
        await ttsProvider.checkHealth()
    }

    public func fetchAvailableVoices() async throws -> [VoiceDescriptor] {
        try await ttsProvider.fetchVoices()
    }

    // MARK: - Primary Controls

    /// Bound to `Option+Esc`: start reading current selection if idle, or stop immediately if active.
    public func toggleReadingFromHotkey() {
        if state.isActive {
            stop(reason: nil)
        } else {
            startCapturingAndReading()
        }
    }

    public func startCapturingAndReading() {
        stop(reason: nil, emitIdle: false)

        sessionGeneration += 1
        let gen = sessionGeneration
        state = .capturing
        emitSnapshot()

        // Capture must inspect frontmost app synchronously right after hotkey press
        guard let session = captureManager.captureFrontmostSelection(settings: settings),
              !session.initialSentences.isEmpty else {
            state = .error("No selected text found")
            emitSnapshot()
            // Clear transient error state back to idle after a brief moment
            scheduleErrorReset(for: gen)
            return
        }

        beginSession(session, generation: gen)
    }

    public func togglePauseResume() {
        switch state {
        case .speaking:
            audioPlayer.pause()
            stopHighlightTimer()
            state = .paused
            emitSnapshot()
        case .paused:
            audioPlayer.resume()
            state = .speaking
            startHighlightTimer()
            emitSnapshot()
        default:
            break
        }
    }

    public func nextSentence() {
        guard state.isActive, activeSession != nil else { return }
        let nextIdx = currentIndex + 1
        if nextIdx >= queue.count {
            _ = pullMoreSentencesIfNeeded()
        }
        guard nextIdx < queue.count else {
            stop(reason: continuationStopReason?.userMessage ?? "End of content")
            return
        }
        playSentence(at: nextIdx, generation: sessionGeneration)
    }

    public func previousSentence() {
        guard state.isActive, activeSession != nil else { return }
        let prevIdx = max(0, currentIndex - 1)
        playSentence(at: prevIdx, generation: sessionGeneration)
    }

    public func stop(reason: String? = nil, emitIdle: Bool = true) {
        sessionGeneration += 1
        activePlaybackTask?.cancel()
        activePlaybackTask = nil

        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()

        stopHighlightTimer()
        audioPlayer.stop()

        activeSession = nil
        queue.removeAll()
        currentIndex = 0
        continuationExhausted = false
        continuationStopReason = nil
        activeAlignedWords.removeAll()
        lastEmittedWord = nil
        lastEmittedWordRange = nil

        if emitIdle {
            state = .idle
            emitSnapshot(stopReason: reason)
        }
    }

    // MARK: - Session & Prefetch Pipeline

    private func beginSession(_ session: DocumentSession, generation: Int) {
        guard generation == sessionGeneration else { return }

        activeSession = session
        queue = session.initialSentences
        currentIndex = 0
        continuationExhausted = !settings.autoContinue
        continuationStopReason = nil

        playSentence(at: 0, generation: generation)
    }

    private func playSentence(at index: Int, generation: Int, resetAudioEngine: Bool = true) {
        guard generation == sessionGeneration, index < queue.count else { return }

        activePlaybackTask?.cancel()
        stopHighlightTimer()
        if resetAudioEngine {
            audioPlayer.stop()
        }

        currentIndex = index
        activeAlignedWords = []
        lastEmittedWord = nil
        lastEmittedWordRange = nil
        state = .loading

        let sentence = queue[index]
        emitSnapshot()

        // Fire TTS synthesis for the CURRENT sentence immediately so time-to-first-audio is minimal,
        // then lazily fetch lookahead paragraphs & prefetch upcoming sentences while sentence #0 renders.
        schedulePrefetch(forRange: index..<(index + 1))

        guard let task = prefetchTasks[sentence.id] else { return }

        // Defer lookahead DOM stepping slightly onto the next run-loop tick so the first HTTP request
        // is already in flight before any extra AX IPC occurs.
        Task { @MainActor [weak self] in
            guard let self = self, self.sessionGeneration == generation else { return }
            self.ensureQueuedLookahead(from: index)
            self.schedulePrefetch(from: index)
        }

        activePlaybackTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let (audio, aligned) = try await task.value
                guard self.sessionGeneration == generation, !Task.isCancelled else { return }

                self.activeAlignedWords = aligned
                self.lastEmittedWord = aligned.first
                self.lastEmittedWordRange = aligned.first?.sourceRange
                self.state = .speaking
                self.emitSnapshot(activeWord: aligned.first)
                self.startHighlightTimer()

                try self.audioPlayer.play(audio: audio, playbackRate: self.settings.speed) { [weak self] in
                    guard let self = self, self.sessionGeneration == generation else { return }
                    self.handleSentenceFinished(completedIndex: index, generation: generation)
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.sessionGeneration == generation else { return }
                self.stopHighlightTimer()
                self.audioPlayer.stop()
                self.state = .error(error.localizedDescription)
                self.emitSnapshot()
                self.scheduleErrorReset(for: generation)
            }
        }
    }

    private func handleSentenceFinished(completedIndex: Int, generation: Int) {
        guard generation == sessionGeneration else { return }
        stopHighlightTimer()

        // Free audio cache for sentences well behind the playhead (keep previous 1 for instant Prev)
        if completedIndex >= 2 {
            let oldID = queue[completedIndex - 2].id
            prefetchTasks.removeValue(forKey: oldID)
        }

        let nextIndex = completedIndex + 1
        if nextIndex >= queue.count {
            _ = pullMoreSentencesIfNeeded()
        }

        if nextIndex < queue.count {
            playSentence(at: nextIndex, generation: generation, resetAudioEngine: false)
        } else {
            let msg = continuationStopReason?.userMessage
            stop(reason: msg)
        }
    }

    private func ensureQueuedLookahead(from index: Int) {
        let targetCount = index + 1 + max(1, settings.lookaheadCount)
        while queue.count < targetCount && !continuationExhausted {
            if !pullMoreSentencesIfNeeded() {
                break
            }
        }
    }

    @discardableResult
    private func pullMoreSentencesIfNeeded() -> Bool {
        guard settings.autoContinue, !continuationExhausted, let session = activeSession else {
            return false
        }
        switch session.fetchNextChunk(settings: settings) {
        case .sentences(let more) where !more.isEmpty:
            queue.append(contentsOf: more)
            return true
        case .sentences:
            continuationExhausted = true
            continuationStopReason = .endOfDocument
            return false
        case .stopped(let reason):
            continuationExhausted = true
            continuationStopReason = reason
            return false
        }
    }

    private func schedulePrefetch(from index: Int) {
        let end = min(queue.count, index + 1 + max(0, settings.lookaheadCount))
        schedulePrefetch(forRange: index..<end)
    }

    private func schedulePrefetch(forRange range: Range<Int>) {
        let voice = settings.voice
        // Always synthesize at natural 1.0x speed so Kokoro's neural duration predictor and
        // leading-silence trimmer never slur or chop the opening word (e.g. "The", "In", "But").
        // Playback speed is applied cleanly in real time by `PCMAudioPlayer`'s `AVAudioUnitTimePitch`.
        let synthesisSpeed = 1.0
        let provider = ttsProvider
        let aligner = wordAligner

        for i in range where i >= 0 && i < queue.count {
            let unit = queue[i]
            if prefetchTasks[unit.id] != nil { continue }

            prefetchTasks[unit.id] = Task.detached(priority: i == currentIndex ? .userInitiated : .utility) {
                let audio = try await provider.synthesize(text: unit.spokenText, voice: voice, speed: synthesisSpeed)
                try Task.checkCancellation()
                let aligned = aligner.align(displayText: unit.displayText, timestamps: audio.timestamps)
                return (audio, aligned)
            }
        }
    }

    // MARK: - Word Highlight Sync Clock (40Hz)

    private func startHighlightTimer() {
        stopHighlightTimer()
        let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickHighlight()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        highlightTimer = timer
    }

    private func stopHighlightTimer() {
        highlightTimer?.invalidate()
        highlightTimer = nil
    }

    private func tickHighlight() {
        guard state == .speaking, let t = audioPlayer.currentTime() else { return }
        guard let word = WordAligner.activeWord(at: t, in: activeAlignedWords) else { return }
        if lastEmittedWordRange != word.sourceRange {
            lastEmittedWord = word
            lastEmittedWordRange = word.sourceRange
            emitSnapshot(activeWord: word)
        }
    }

    private func scheduleErrorReset(for generation: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard let self = self, self.sessionGeneration == generation else { return }
            if case .error = self.state {
                self.state = .idle
                self.emitSnapshot()
            }
        }
    }

    // MARK: - Snapshot Broadcasting

    private func currentSnapshot(activeWord: AlignedWord? = nil, stopReason: String? = nil) -> PlaybackSnapshot {
        let sentence = (currentIndex < queue.count) ? queue[currentIndex] : nil
        let resolvedWord = activeWord ?? ((state == .speaking || state == .paused) ? lastEmittedWord : nil)
        return PlaybackSnapshot(
            state: state,
            sentence: sentence,
            sentenceIndex: currentIndex,
            activeWord: resolvedWord,
            sourceAppPID: activeSession?.appInfo.pid,
            stopReason: stopReason
        )
    }

    private func emitSnapshot(activeWord: AlignedWord? = nil, stopReason: String? = nil) {
        let snap = currentSnapshot(activeWord: activeWord, stopReason: stopReason)
        for (_, observer) in observers {
            observer(snap)
        }
    }
}
