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
    private let persistSettings: Bool

    private var observers: [(UUID, SnapshotObserver)] = []

    // Active reading session state
    private var sessionGeneration: Int = 0
    private var activeSession: DocumentSession?
    private var queue: [SentenceUnit] = []
    private var currentIndex: Int = 0
    private var continuationExhausted: Bool = false
    private var continuationStopReason: ContinuationStopReason?

    // Serial prioritized TTS synthesis pipeline (concurrency = 1 prevents Kokoro's single
    // `_inference_lock` from starving sentence #0 behind speculative lookahead requests).
    private static let targetLookaheadChars = 360
    private static let maxLookaheadSentences = 8

    private var audioCache: [UUID: (SynthesizedAudio, [AlignedWord])] = [:]
    private var currentSynthesisUnitID: UUID?
    private var currentSynthesisTask: Task<Void, Never>?
    private var synthesisWaiters: [UUID: [(UUID, CheckedContinuation<(SynthesizedAudio, [AlignedWord]), Error>)]] = [:]
    private var activePlaybackTask: Task<Void, Never>?

    // Dedicated serial background queues so AX/clipboard capture and continuation stepping
    // never freeze MainActor UI, HUD updates, or hotkey cancellation.
    private let captureQueue = DispatchQueue(
        label: "com.harry.kokororeader.capture",
        qos: .userInitiated
    )
    private let continuationQueue = DispatchQueue(
        label: "com.harry.kokororeader.continuation",
        qos: .userInitiated
    )
    private var continuationFetchGeneration: Int? = nil
    private var isFetchingContinuation: Bool { continuationFetchGeneration == sessionGeneration }
    private var continuationWaiters: [CheckedContinuation<Void, Never>] = []

    // Highlight synchronization clock
    private var activeAlignedWords: [AlignedWord] = []
    private var lastEmittedWord: AlignedWord?
    private var lastEmittedWordRange: NSRange?
    private var highlightTimer: Timer?

    // Pause/resume lifecycle
    public var pauseExpirationInterval: TimeInterval = 600
    private var pausedWhileLoading: Bool = false
    private var pendingResumeIndex: Int?
    private var pauseExpirationTask: Task<Void, Never>?

    public init(
        settings: ReaderSettings = .load(),
        captureManager: CaptureManager = CaptureManager(),
        ttsProvider: TTSProvider? = nil,
        audioPlayer: PCMAudioPlayer? = nil,
        wordAligner: WordAligner = WordAligner(),
        persistSettings: Bool = true
    ) {
        self.settings = settings
        self.captureManager = captureManager
        self.audioPlayer = audioPlayer ?? PCMAudioPlayer()
        self.wordAligner = wordAligner
        self.persistSettings = persistSettings
        if let provider = ttsProvider {
            self.ttsProvider = provider
        } else {
            let urlBox = BaseURLBox(settings.baseURL)
            self.baseURLBox = urlBox
            self.ttsProvider = KokoroFastAPIProvider(baseURLProvider: { urlBox.value })
        }
    }

    private var baseURLBox: BaseURLBox?

    private final class BaseURLBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: String
        init(_ initial: String) { self._value = initial }
        var value: String {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); defer { lock.unlock() }; _value = newValue }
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
        let oldBaseURL = settings.baseURL
        transform(&settings)
        if persistSettings {
            settings.save()
        }

        if settings.baseURL != oldBaseURL {
            baseURLBox?.value = settings.baseURL
        }

        // Speed is applied live via pitch-preserving AVAudioUnitTimePitch, so changing speed
        // takes effect immediately mid-sentence without invalidating prefetched 1.0x audio!
        if settings.speed != oldSpeed {
            audioPlayer.setPlaybackRate(settings.speed)
        }

        // If voice changed mid-session, invalidate not-yet-played prefetched sentences.
        if settings.voice != oldVoice {
            let activeID = (currentIndex < queue.count) ? queue[currentIndex].id : nil
            for id in Array(audioCache.keys) where id != activeID {
                audioCache.removeValue(forKey: id)
            }
            if let synthID = currentSynthesisUnitID, synthID != activeID {
                currentSynthesisTask?.cancel()
                currentSynthesisTask = nil
                currentSynthesisUnitID = nil
            }
            if state == .speaking || state == .loading {
                pumpSynthesisQueue(generation: sessionGeneration)
            }
        }
        emitSnapshot()
    }

    /// Adjusts reading speed by `delta`, clamped to `[ReaderSettings.minSpeed, ReaderSettings.maxSpeed]`.
    @discardableResult
    public func adjustSpeed(by delta: Double) -> Double {
        let target = ReaderSettings.clampedSpeed(settings.speed + delta)
        if abs(target - settings.speed) >= 0.001 {
            updateSettings { $0.speed = target }
        }
        return settings.speed
    }

    /// Resets reading speed to `ReaderSettings.defaultSpeed` (`1.00x`).
    @discardableResult
    public func resetSpeed() -> Double {
        let target = ReaderSettings.defaultSpeed
        if abs(target - settings.speed) >= 0.001 {
            updateSettings { $0.speed = target }
        }
        return settings.speed
    }

    public func checkTTSHealth() async -> Bool {
        await ttsProvider.checkHealth()
    }

    public func fetchAvailableVoices() async throws -> [VoiceDescriptor] {
        try await ttsProvider.fetchVoices()
    }

    // MARK: - Primary Controls

    /// Bound to `Option+Esc`:
    /// - `.idle` / `.error`: capture current selection and start reading.
    /// - `.speaking` / `.loading`: if a new selection is detected, restart immediately with it;
    ///   otherwise pause playback (hiding UI and suspending audio).
    /// - `.paused`: if a new selection is detected, restart with it; otherwise resume where paused.
    /// - `.capturing`: cancel capture.
    public func toggleReadingFromHotkey() {
        switch state {
        case .speaking, .loading:
            pauseOrRestartFromHotkey()
        case .capturing:
            stop(reason: nil)
        case .paused:
            resumeOrRestartFromHotkey()
        case .idle, .error:
            startCapturingAndReading()
        }
    }

    public func startCapturingAndReading() {
        stop(reason: nil, emitIdle: false)

        sessionGeneration += 1
        let gen = sessionGeneration
        state = .capturing
        emitSnapshot()

        // Snapshot frontmost app synchronously on MainActor right after hotkey press, then run
        // AX/clipboard capture off MainActor so cold Electron retries never freeze the UI or
        // block cancellation via a second Option+Esc press.
        guard let appInfo = captureManager.frontmostAppInfo() else {
            state = .error("No active application found")
            emitSnapshot()
            scheduleErrorReset(for: gen)
            return
        }

        let currentSettings = settings
        nonisolated(unsafe) let manager = captureManager
        captureQueue.async { [weak self] in
            let session = manager.captureSelection(from: appInfo, settings: currentSettings)
            nonisolated(unsafe) let capturedSession = session
            Task { @MainActor [weak self] in
                guard let self = self, self.sessionGeneration == gen else { return }
                guard let session = capturedSession, !session.initialSentences.isEmpty else {
                    self.state = .error("No selected text found")
                    self.emitSnapshot()
                    self.scheduleErrorReset(for: gen)
                    return
                }
                self.beginSession(session, generation: gen)
            }
        }
    }

    public func togglePauseResume() {
        switch state {
        case .speaking, .loading:
            pause()
        case .paused:
            resume()
        default:
            break
        }
    }

    public func pause() {
        switch state {
        case .speaking:
            audioPlayer.pause()
            stopHighlightTimer()
            pausedWhileLoading = false
            pendingResumeIndex = nil
            state = .paused
            schedulePauseExpiration(for: sessionGeneration)
            emitSnapshot()
        case .loading:
            activePlaybackTask?.cancel()
            activePlaybackTask = nil
            stopHighlightTimer()
            audioPlayer.stop()
            pausedWhileLoading = true
            if pendingResumeIndex == nil {
                pendingResumeIndex = currentIndex
            }
            state = .paused
            schedulePauseExpiration(for: sessionGeneration)
            emitSnapshot()
        default:
            break
        }
    }

    public func resume() {
        guard state == .paused, activeSession != nil else { return }
        cancelPauseExpiration()
        let gen = sessionGeneration

        if pausedWhileLoading {
            let targetIdx = pendingResumeIndex ?? currentIndex
            pausedWhileLoading = false
            pendingResumeIndex = nil
            resumeFromLoading(at: targetIdx, generation: gen)
            return
        }

        if audioPlayer.resume() {
            state = .speaking
            startHighlightTimer()
            emitSnapshot()
            ensureLookaheadQueuedAsync(from: currentIndex, generation: gen)
            pumpSynthesisQueue(generation: gen)
        } else {
            // Audio route changed or buffer was dropped while paused -> replay current sentence from cache
            playSentence(at: currentIndex, generation: gen)
        }
    }

    private func pauseOrRestartFromHotkey() {
        guard state == .speaking || state == .loading else { return }
        // Silence audio immediately so even a clipboard-fallback probe feels instantaneous.
        if state == .speaking {
            audioPlayer.pause()
            stopHighlightTimer()
        }

        if let candidate = probeNewSelectionForCurrentSession() {
            AXHelpers.diagLog("[ReadingEngine] New selection detected while active -> restarting session")
            startSession(candidate)
            return
        }

        AXHelpers.diagLog("[ReadingEngine] No new selection while active -> pausing session")
        pause()
    }

    private func resumeOrRestartFromHotkey() {
        guard state == .paused else { return }

        if let candidate = probeNewSelectionForCurrentSession() {
            AXHelpers.diagLog("[ReadingEngine] New selection detected while paused -> restarting session")
            startSession(candidate)
            return
        }

        AXHelpers.diagLog("[ReadingEngine] No new selection while paused -> resuming session")
        resume()
    }

    private func probeNewSelectionForCurrentSession() -> DocumentSession? {
        let existingFP = activeSession?.selectionFingerprint

        guard let candidate = captureManager.probeFrontmostSelection(
            settings: settings,
            existingFingerprint: existingFP
        ), !candidate.initialSentences.isEmpty else {
            return nil
        }

        let isSameFallback = (existingFP == nil || candidate.selectionFingerprint == nil)
            && (candidate.appInfo.pid == activeSession?.appInfo.pid)
            && (candidate.initialSentences.map(\.displayText) == activeSession?.initialSentences.map(\.displayText))

        return isSameFallback ? nil : candidate
    }

    private func startSession(_ session: DocumentSession) {
        stop(reason: nil, emitIdle: false)
        sessionGeneration += 1
        let gen = sessionGeneration
        state = .capturing
        emitSnapshot()
        beginSession(session, generation: gen)
    }

    private func resumeFromLoading(at targetIdx: Int, generation: Int) {
        if targetIdx < queue.count {
            playSentence(at: targetIdx, generation: generation)
            return
        }
        guard !continuationExhausted else {
            stop(reason: continuationStopReason?.userMessage ?? "End of content")
            return
        }
        pendingResumeIndex = targetIdx
        state = .loading
        emitSnapshot()
        activePlaybackTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            await self.waitForOneContinuationChunk(generation: generation)
            guard self.sessionGeneration == generation, !Task.isCancelled else { return }
            if targetIdx < self.queue.count {
                self.playSentence(at: targetIdx, generation: generation)
            } else {
                self.stop(reason: self.continuationStopReason?.userMessage ?? "End of content")
            }
        }
    }

    public func nextSentence() {
        guard state.isActive, activeSession != nil else { return }
        cancelPauseExpiration()
        pausedWhileLoading = false
        let gen = sessionGeneration
        let nextIdx = currentIndex + 1
        if nextIdx < queue.count {
            playSentence(at: nextIdx, generation: gen)
            return
        }
        guard !continuationExhausted else {
            stop(reason: continuationStopReason?.userMessage ?? "End of content")
            return
        }
        activePlaybackTask?.cancel()
        stopHighlightTimer()
        audioPlayer.stop()
        pendingResumeIndex = nextIdx
        state = .loading
        emitSnapshot()
        activePlaybackTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            await self.waitForOneContinuationChunk(generation: gen)
            guard self.sessionGeneration == gen, !Task.isCancelled else { return }
            if nextIdx < self.queue.count {
                self.playSentence(at: nextIdx, generation: gen)
            } else {
                self.stop(reason: self.continuationStopReason?.userMessage ?? "End of content")
            }
        }
    }

    public func previousSentence() {
        guard state.isActive, activeSession != nil else { return }
        cancelPauseExpiration()
        pausedWhileLoading = false
        let prevIdx = max(0, currentIndex - 1)
        playSentence(at: prevIdx, generation: sessionGeneration)
    }

    public func stop(reason: String? = nil, emitIdle: Bool = true) {
        sessionGeneration += 1
        cancelPauseExpiration()
        pausedWhileLoading = false
        pendingResumeIndex = nil
        activePlaybackTask?.cancel()
        activePlaybackTask = nil

        currentSynthesisTask?.cancel()
        currentSynthesisTask = nil
        currentSynthesisUnitID = nil

        let pendingSynthesis = synthesisWaiters
        synthesisWaiters.removeAll()
        for list in pendingSynthesis.values {
            for (_, cont) in list {
                cont.resume(throwing: CancellationError())
            }
        }
        audioCache.removeAll()

        let pendingCont = continuationWaiters
        continuationWaiters.removeAll()
        for cont in pendingCont {
            cont.resume()
        }
        continuationFetchGeneration = nil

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

        cancelPauseExpiration()
        pausedWhileLoading = false
        pendingResumeIndex = index
        activePlaybackTask?.cancel()
        stopHighlightTimer()
        if resetAudioEngine {
            audioPlayer.stop()
        }

        currentIndex = index
        activeAlignedWords = []
        lastEmittedWord = nil
        lastEmittedWordRange = nil

        let sentence = queue[index]
        let isAlreadyCached = (audioCache[sentence.id] != nil)
        if !isAlreadyCached || state == .paused {
            state = .loading
        }

        // 1. Fire TTS synthesis for the CURRENT sentence FIRST (before emitSnapshot / AX highlight
        //    bounds queries) so HTTP #0 is already in flight on the GPU with zero contention.
        pumpSynthesisQueue(generation: generation)

        // 2. Silently prewarm AVAudioEngine while waiting for the first sentence's audio.
        if index == 0 && !isAlreadyCached {
            audioPlayer.prewarm()
        }

        // 3. Notify UI/highlighters while synthesis runs in parallel.
        if !isAlreadyCached {
            emitSnapshot()
        }

        // 4. Populate upcoming sentences on the background AX continuation queue so lookahead is
        //    ready the instant sentence #0 finishes synthesizing (without firing competing HTTP calls).
        ensureLookaheadQueuedAsync(from: index, generation: generation)

        let playStartTime = CFAbsoluteTimeGetCurrent()
        activePlaybackTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let (audio, aligned) = try await self.awaitSynthesized(for: sentence, generation: generation)
                guard self.sessionGeneration == generation, !Task.isCancelled else { return }

                if index == 0 {
                    let ttsWaitMs = Int(((CFAbsoluteTimeGetCurrent() - playStartTime) * 1000).rounded())
                    AXHelpers.diagLog("[ReadingEngine] firstSentenceReady app=\(self.activeSession?.appInfo.localizedName ?? "?") chars=\(sentence.spokenText.count) waitMs=\(ttsWaitMs)")
                }

                self.activeAlignedWords = aligned
                self.lastEmittedWord = aligned.first
                self.lastEmittedWordRange = aligned.first?.sourceRange
                self.pendingResumeIndex = nil
                self.state = .speaking
                self.emitSnapshot(activeWord: aligned.first)
                self.startHighlightTimer()

                // Current sentence is now playing: make sure serial background prefetch continues.
                self.pumpSynthesisQueue(generation: generation)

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
            audioCache.removeValue(forKey: oldID)
        }

        let nextIndex = completedIndex + 1
        if nextIndex < queue.count {
            playSentence(at: nextIndex, generation: generation, resetAudioEngine: false)
            return
        }

        guard !continuationExhausted else {
            let msg = continuationStopReason?.userMessage
            stop(reason: msg)
            return
        }

        // Background AX continuation is still fetching the next paragraph; await it without blocking MainActor.
        pendingResumeIndex = nextIndex
        state = .loading
        emitSnapshot()
        activePlaybackTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            await self.waitForOneContinuationChunk(generation: generation)
            guard self.sessionGeneration == generation, !Task.isCancelled else { return }
            if nextIndex < self.queue.count {
                self.playSentence(at: nextIndex, generation: generation, resetAudioEngine: false)
            } else {
                let msg = self.continuationStopReason?.userMessage
                self.stop(reason: msg)
            }
        }
    }

    // MARK: - Duration-Aware Lookahead & Background Continuation

    private func lookaheadWindowEnd(from index: Int) -> Int {
        guard index < queue.count else { return queue.count }
        let minAhead = max(1, settings.lookaheadCount)
        let maxAhead = max(minAhead, Self.maxLookaheadSentences)
        let limit = min(queue.count, index + 1 + maxAhead)

        var end = index + 1
        var aheadCount = 0
        var aheadChars = 0

        while end < limit {
            aheadCount += 1
            aheadChars += queue[end].spokenText.count
            end += 1
            if aheadCount >= minAhead && aheadChars >= Self.targetLookaheadChars {
                break
            }
        }
        return end
    }

    private func needsMoreLookaheadFromSession(from index: Int) -> Bool {
        guard settings.autoContinue, !continuationExhausted, activeSession != nil else {
            return false
        }
        let minAhead = max(1, settings.lookaheadCount)
        let maxAhead = max(minAhead, Self.maxLookaheadSentences)
        let aheadStart = index + 1
        let aheadCount = max(0, queue.count - aheadStart)
        if aheadCount >= maxAhead { return false }
        if aheadCount < minAhead { return true }

        var aheadChars = 0
        for i in aheadStart..<queue.count {
            aheadChars += queue[i].spokenText.count
            if aheadChars >= Self.targetLookaheadChars {
                return false
            }
        }
        return true
    }

    private func ensureLookaheadQueuedAsync(from index: Int, generation: Int) {
        guard generation == sessionGeneration,
              !isFetchingContinuation,
              needsMoreLookaheadFromSession(from: index),
              let session = activeSession else {
            return
        }

        continuationFetchGeneration = generation
        let currentSettings = settings
        nonisolated(unsafe) let sessionRef = session

        continuationQueue.async { [weak self] in
            let result = sessionRef.fetchNextChunk(settings: currentSettings)
            nonisolated(unsafe) let chunkResult = result
            Task { @MainActor [weak self] in
                guard let self = self, self.sessionGeneration == generation else { return }
                self.continuationFetchGeneration = nil

                let waiters = self.continuationWaiters
                self.continuationWaiters.removeAll()
                defer {
                    for cont in waiters {
                        cont.resume()
                    }
                }

                switch chunkResult {
                case .sentences(let more) where !more.isEmpty:
                    self.queue.append(contentsOf: more)
                    if self.state == .speaking || self.state == .loading {
                        self.pumpSynthesisQueue(generation: generation)
                        if self.needsMoreLookaheadFromSession(from: self.currentIndex) {
                            self.ensureLookaheadQueuedAsync(from: self.currentIndex, generation: generation)
                        }
                    }
                case .sentences:
                    self.continuationExhausted = true
                    self.continuationStopReason = .endOfDocument
                case .stopped(let reason):
                    self.continuationExhausted = true
                    self.continuationStopReason = reason
                }
            }
        }
    }

    private func waitForOneContinuationChunk(generation: Int) async {
        guard generation == sessionGeneration, !continuationExhausted else { return }
        if !isFetchingContinuation {
            ensureLookaheadQueuedAsync(from: currentIndex, generation: generation)
        }
        guard isFetchingContinuation else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if !isFetchingContinuation || sessionGeneration != generation {
                cont.resume()
            } else {
                continuationWaiters.append(cont)
            }
        }
    }

    // MARK: - Serial Prioritized Synthesis Pump

    private func awaitSynthesized(
        for unit: SentenceUnit,
        generation: Int
    ) async throws -> (SynthesizedAudio, [AlignedWord]) {
        if let cached = audioCache[unit.id] {
            return cached
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                guard self.sessionGeneration == generation, !Task.isCancelled else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if let cached = self.audioCache[unit.id] {
                    cont.resume(returning: cached)
                    return
                }
                self.synthesisWaiters[unit.id, default: []].append((waiterID, cont))
                self.pumpSynthesisQueue(generation: generation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSynthesisWaiter(unitID: unit.id, waiterID: waiterID)
            }
        }
    }

    private func cancelSynthesisWaiter(unitID: UUID, waiterID: UUID) {
        guard var list = synthesisWaiters[unitID] else { return }
        if let idx = list.firstIndex(where: { $0.0 == waiterID }) {
            let (_, cont) = list.remove(at: idx)
            if list.isEmpty {
                synthesisWaiters.removeValue(forKey: unitID)
            } else {
                synthesisWaiters[unitID] = list
            }
            cont.resume(throwing: CancellationError())
        }
    }

    private func pumpSynthesisQueue(generation: Int) {
        guard generation == sessionGeneration,
              activeSession != nil,
              currentIndex < queue.count else {
            return
        }

        let currentUnit = queue[currentIndex]

        // Highest priority: current sentence MUST finish alone before any lookahead HTTP fires.
        if audioCache[currentUnit.id] == nil {
            if currentSynthesisUnitID == currentUnit.id && currentSynthesisTask != nil {
                return
            }
            // Preempt any lower-priority lookahead synthesis (e.g. user pressed Next/Prev)
            if currentSynthesisTask != nil {
                currentSynthesisTask?.cancel()
                currentSynthesisTask = nil
                currentSynthesisUnitID = nil
            }
            startSynthesis(for: currentUnit, priority: .userInitiated, generation: generation)
            return
        }

        // Current sentence is already cached/playing: synthesize at most ONE lookahead unit at a time.
        guard currentSynthesisTask == nil else { return }

        let windowEnd = lookaheadWindowEnd(from: currentIndex)
        for i in (currentIndex + 1)..<windowEnd {
            let unit = queue[i]
            if audioCache[unit.id] == nil {
                startSynthesis(for: unit, priority: .utility, generation: generation)
                return
            }
        }
    }

    private func startSynthesis(for unit: SentenceUnit, priority: TaskPriority, generation: Int) {
        let voice = settings.voice
        // Always synthesize at natural 1.0x speed so Kokoro's neural duration predictor and
        // leading-silence trimmer never slur or chop the opening word (e.g. "The", "In", "But").
        // Playback speed is applied cleanly in real time by `PCMAudioPlayer`'s `AVAudioUnitTimePitch`.
        let synthesisSpeed = 1.0
        let provider = ttsProvider
        let aligner = wordAligner
        let unitID = unit.id
        let spokenText = unit.spokenText
        let displayText = unit.displayText

        currentSynthesisUnitID = unitID
        currentSynthesisTask = Task.detached(priority: priority) { [weak self] in
            do {
                let audio = try await provider.synthesize(text: spokenText, voice: voice, speed: synthesisSpeed)
                try Task.checkCancellation()
                let aligned = aligner.align(displayText: displayText, timestamps: audio.timestamps)
                await MainActor.run { [weak self] in
                    self?.finishSynthesis(unitID: unitID, generation: generation, result: .success((audio, aligned)))
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    self?.finishSynthesis(unitID: unitID, generation: generation, result: .failure(CancellationError()))
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.finishSynthesis(unitID: unitID, generation: generation, result: .failure(error))
                }
            }
        }
    }

    private func finishSynthesis(
        unitID: UUID,
        generation: Int,
        result: Result<(SynthesizedAudio, [AlignedWord]), Error>
    ) {
        guard generation == sessionGeneration, currentSynthesisUnitID == unitID else { return }
        currentSynthesisTask = nil
        currentSynthesisUnitID = nil

        switch result {
        case .success(let pair):
            audioCache[unitID] = pair
            if let waiters = synthesisWaiters.removeValue(forKey: unitID) {
                for (_, cont) in waiters {
                    cont.resume(returning: pair)
                }
            }
            if state == .speaking || state == .loading {
                pumpSynthesisQueue(generation: generation)
            }

        case .failure(is CancellationError):
            // Preempted or stopped; do not error the session.
            return

        case .failure(let error):
            if let waiters = synthesisWaiters.removeValue(forKey: unitID), !waiters.isEmpty {
                for (_, cont) in waiters {
                    cont.resume(throwing: error)
                }
            }
            // If this was a speculative lookahead failure, do not interrupt active playback;
            // playback will retry cleanly if/when it reaches this sentence.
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

    private func schedulePauseExpiration(for generation: Int) {
        cancelPauseExpiration()
        let timeout = pauseExpirationInterval
        guard timeout > 0 else { return }
        let nanos = UInt64(timeout * 1_000_000_000)
        pauseExpirationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard let self = self,
                  !Task.isCancelled,
                  self.sessionGeneration == generation,
                  self.state == .paused else {
                return
            }
            AXHelpers.diagLog("[ReadingEngine] Paused session expired after \(Int(timeout))s -> returning to idle")
            self.stop(reason: nil)
        }
    }

    private func cancelPauseExpiration() {
        pauseExpirationTask?.cancel()
        pauseExpirationTask = nil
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
