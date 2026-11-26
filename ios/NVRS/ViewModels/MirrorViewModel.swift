import AVFoundation
import Combine
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// One mirrored line. Carries an identity so the list keeps its place
/// while new speech arrives at the top.
struct SpokenLine: Identifiable {
    let id = UUID()
    let text: String
}

@MainActor
final class MirrorViewModel: ObservableObject {
    @Published private(set) var connectionState: TransportState = .idle
    /// Everything mirrored so far, newest first, capped at the user's limit.
    @Published private(set) var speechLog: [SpokenLine] = []
    @Published private(set) var pcSynthDescription: String?
    @Published private(set) var pcConfig: SynthConfig?
    @Published var isConnectEnabled = false
    @Published var isLocalSpeechMuted = false
    /// The PC's own speakers, as last reported by the add-on. `pcMuteAllowed`
    /// mirrors the opt-in checkbox in NVDA's NVRS settings — without it the
    /// PC ignores mute requests, so the control stays hidden.
    @Published private(set) var isPCAudioMuted = false
    @Published private(set) var pcMuteAllowed = false
    /// NVDA's speech is paused (shift key on the PC).
    @Published private(set) var isSpeechPaused = false

    // Diagnostics
    @Published private(set) var envelopesReceived = 0
    @Published private(set) var utterancesStarted = 0
    @Published private(set) var audioError: String?
    /// Why the add-on refused us, or why we refused it: a protocol mismatch
    /// between the two halves. Distinct from a transport failure, because the
    /// fix is "update one side", not "check the network".
    @Published private(set) var compatibilityProblem: String?
    @Published private(set) var bytesReceived = 0
    @Published private(set) var linesParsed = 0
    @Published private(set) var decodeFailures = 0
    /// Pause-shortening spike: last offline-render report, newest first line.
    @Published private(set) var probeReport: [String] = []
    @Published private(set) var isProbing = false
    /// Times the audio graph was torn down mid-speech and the speech it was
    /// playing had to be queued again.
    @Published private(set) var audioResets = 0
    /// Times a call, Siri or an alarm took the audio session, and times the
    /// media server restarted under us. Each one dropped queued speech.
    @Published private(set) var audioInterruptions = 0
    @Published private(set) var mediaServicesResets = 0
    /// Keystroke cancels held back so fast typing queues instead of
    /// swallowing itself.
    @Published private(set) var typingCancelsHeld = 0
    /// Utterances that fell back to plain speak() because the render failed.
    @Published private(set) var trimFallbacks = 0
    @Published private(set) var lastTrimFailure: String?
    /// The fallbacks split by cause. A hung render is heard as a stall; a
    /// voice returning nothing is not. One timeout used to drag several of
    /// the latter behind it, so the two counts climbing together is the
    /// signature of a cascade rather than of independent failures.
    @Published private(set) var trimTimeouts = 0
    @Published private(set) var trimEmptyRenders = 0
    /// What a *healthy* render costs. Failures are excluded on purpose: a
    /// timeout is pinned to the watchdog rather than to the voice, so
    /// leaving it in hides the slowest render that actually succeeded -
    /// which is the number a length-scaled timeout has to be sized against.
    @Published private(set) var successfulRenders = 0
    @Published private(set) var averageRenderSeconds = 0.0
    @Published private(set) var slowestRenderSeconds = 0.0
    /// Length of that slowest successful render, so its cost can be read
    /// against the size of the text instead of guessed at.
    @Published private(set) var slowestRenderCharacters = 0
    /// How long the renderer had been quiet before the last render that
    /// hung. A cold re-warm predicts a long gap here; anything else
    /// predicts a short one — which is the whole point of recording it.
    @Published private(set) var lastTimeoutIdleSeconds: Double?
    /// Length of the utterance that hung. A long one points at the flat
    /// timeout cutting off honest work; a short one points at a real stall.
    @Published private(set) var lastTimeoutCharacters: Int?
    /// Utterances too long to render, spoken the plain way instead. Says
    /// how much text is losing pause shortening to the length limit.
    @Published private(set) var longUtterancesSpokenPlain = 0
    @Published private(set) var longestPlainCharacters = 0
    /// Where speech that rendered fine can still go missing: stopped by the
    /// PC, cut short by the voice, or dropped on the way to the speaker.
    /// Each one points at a different fix, which is why they are counted
    /// apart.
    @Published private(set) var cutOffByCancel = 0
    @Published private(set) var cutOffByInterrupt = 0
    @Published private(set) var buffersAfterEnd = 0
    @Published private(set) var rendersWithBuffersAfterEnd = 0
    /// Renders that kept going after an early end marker, and were kept
    /// whole because the renderer waited for them.
    @Published private(set) var rendersResumedAfterEnd = 0
    /// What the end grace has to cover: how long the voice went quiet
    /// after an early end before its audio came back.
    @Published private(set) var resumeCount = 0
    @Published private(set) var resumeGapTotal = 0.0
    @Published private(set) var longestResumeGap = 0.0
    /// Renders the voice never said it had finished, ended by the backup
    /// wait instead. Each one cost the full 50 ms the finish signal saves.
    @Published private(set) var rendersEndedByBackup = 0
    /// Whether the voice's own "finished" callback could end a render
    /// instead of the grace: it has to come every time, and never before
    /// audio that is still on its way.
    @Published private(set) var voiceFinishMeasured = 0
    @Published private(set) var voiceFinishSeen = 0
    @Published private(set) var voiceFinishBeforeAudio = 0
    @Published private(set) var voiceFinishDelayTotal = 0.0
    @Published private(set) var longestVoiceFinishDelay = 0.0
    @Published private(set) var mismatchedBuffers = 0
    @Published private(set) var reconnectsWhilePlaying = 0
    /// Rendered audio against the length of the text. A render that says
    /// only part of its text shows up as a thinnest figure far below the
    /// average. Short utterances are left out: a single letter is mostly
    /// silence, so its ratio says nothing about truncation.
    @Published private(set) var averageAudioPerCharacter = 0.0
    @Published private(set) var thinnestAudioPerCharacter: Double?
    @Published private(set) var thinnestAudioCharacters = 0
    @Published private(set) var thinnestAudioSeconds = 0.0
    private let audioRatioMinimumCharacters = 20
    private var totalAudioSeconds = 0.0
    private var totalAudioCharacters = 0
    private var totalRenderSeconds = 0.0
    private var probeToken = 0

    /// The diagnostics section as plain lines. One source for both the
    /// display and the copy button, so what lands in a bug report is
    /// exactly what was on screen — the probe report does the same.
    var diagnosticLines: [String] {
        var lines = [
            "Bytes \(bytesReceived), lines \(linesParsed), bad \(decodeFailures), received \(envelopesReceived), spoken \(utterancesStarted).",
        ]
        if let audioError {
            lines.append("Audio session error: \(audioError)")
        }
        if audioResets > 0 {
            lines.append("Audio graph reset \(audioResets) times; the speech it was playing was queued again.")
        }
        if audioInterruptions + mediaServicesResets > 0 {
            lines.append("Audio was interrupted \(audioInterruptions) times and the media server restarted \(mediaServicesResets) times; queued speech was dropped each time.")
        }
        if typingCancelsHeld > 0 {
            lines.append("Queued \(typingCancelsHeld) keystroke echoes instead of cutting them off.")
        }
        if trimFallbacks > 0 {
            lines.append("Pause shortening fell back \(trimFallbacks) times. Last reason: \(lastTrimFailure ?? "unknown").")
            lines.append("Of the failed renders, \(trimTimeouts) hung and \(trimEmptyRenders) came back empty.")
            var hung: [String] = []
            if let idle = lastTimeoutIdleSeconds {
                hung.append(String(format: "quiet for %.1f s", idle))
            }
            if let characters = lastTimeoutCharacters {
                hung.append("\(characters) characters")
            }
            if !hung.isEmpty {
                lines.append("Before the last one hung: \(hung.joined(separator: ", ")).")
            }
        }
        if longUtterancesSpokenPlain > 0 {
            lines.append("Spoke \(longUtterancesSpokenPlain) utterances the plain way for being too long (longest \(longestPlainCharacters) characters).")
        }
        if successfulRenders > 0 {
            let average = String(format: "%.0f", averageRenderSeconds * 1000)
            let slowest = String(format: "%.0f", slowestRenderSeconds * 1000)
            lines.append("Render \(average) ms average, \(slowest) ms slowest (\(slowestRenderCharacters) characters), over \(successfulRenders) successful renders.")
        }
        if let thinnest = thinnestAudioPerCharacter {
            let average = String(format: "%.0f", averageAudioPerCharacter * 1000)
            let least = String(format: "%.0f", thinnest * 1000)
            let seconds = String(format: "%.1f", thinnestAudioSeconds)
            lines.append("Audio \(average) ms per character on average, \(least) ms at the least (\(thinnestAudioCharacters) characters, \(seconds) s).")
        }
        if cutOffByCancel + cutOffByInterrupt > 0 {
            lines.append("The PC cut speech off \(cutOffByCancel) times with a cancel and \(cutOffByInterrupt) times with new speech.")
        }
        if rendersResumedAfterEnd > 0 {
            lines.append("Kept \(rendersResumedAfterEnd) renders going past an early end; that audio used to be cut off.")
        }
        if resumeCount > 0 {
            let average = String(format: "%.0f", resumeGapTotal / Double(resumeCount) * 1000)
            let longest = String(format: "%.0f", longestResumeGap * 1000)
            lines.append("Audio came back \(resumeCount) times after an early end, \(average) ms later on average and \(longest) ms at the longest.")
        }
        if rendersEndedByBackup > 0 {
            lines.append("The voice never said it had finished in \(rendersEndedByBackup) renders; the backup wait ended them.")
        }
        if voiceFinishMeasured > 0 {
            let reliable = voiceFinishSeen - voiceFinishBeforeAudio
            if reliable > 0 {
                let average = String(format: "%.0f", voiceFinishDelayTotal / Double(reliable) * 1000)
                let longest = String(format: "%.0f", longestVoiceFinishDelay * 1000)
                lines.append("The voice said it had finished in \(voiceFinishSeen) of \(voiceFinishMeasured) renders, \(average) ms after its last audio on average and \(longest) ms at the longest. \(voiceFinishBeforeAudio) times, more audio came after it said so.")
            } else {
                lines.append("The voice said it had finished in \(voiceFinishSeen) of \(voiceFinishMeasured) renders. \(voiceFinishBeforeAudio) times, more audio came after it said so.")
            }
        }
        if buffersAfterEnd > 0 {
            lines.append("\(rendersWithBuffersAfterEnd) renders ended early; \(buffersAfterEnd) buffers of audio came after the end and were not played.")
        }
        if mismatchedBuffers > 0 {
            lines.append("Left \(mismatchedBuffers) buffers out of renders for having a different format.")
        }
        if reconnectsWhilePlaying > 0 {
            lines.append("Reconnected the speech player \(reconnectsWhilePlaying) times with audio still queued.")
        }
        return lines
    }

    let settings: SettingsStore
    /// One engine for beeps, mirrored speech and the probe alike.
    private let audioHost: AudioEngineHost
    private let renderer: SpeechRenderer
    private let renderProbe: OfflineRenderProbe
    private let soundPlayer = SoundPlayer()
    private let audioSession = AudioSessionController()
    private var transport: SpeechTransport?
    /// Where the live transport points. The settings fields can be edited
    /// without reconnecting, so they are not a reliable answer to "connected
    /// to what".
    @Published private(set) var connectedHost: String?
    private var connectedPort: Int?
    private var cancellables: Set<AnyCancellable> = []

    init(settings: SettingsStore) {
        // Built locally: stored properties can't be read until every one of
        // them has a value.
        let host = AudioEngineHost()
        self.settings = settings
        audioHost = host
        renderer = SpeechRenderer(host: host)
        renderProbe = OfflineRenderProbe(host: host)
        renderer.onActivity = { [weak self] active in
            guard let self else { return }
            if active {
                self.audioSession.speechActivity()
            } else {
                self.audioSession.rendererBecameIdle()
            }
        }
        audioSession.isRendererIdle = { [weak self] in
            self?.renderer.isIdle ?? true
        }
        audioSession.startSilentEngine = { [weak self] in
            self?.renderer.startAudioKeepAlive()
        }
        audioSession.stopSilentEngine = { [weak self] in
            self?.renderer.stopAudioKeepAlive()
        }
        audioSession.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            self.audioInterruptions += 1
            self.renderer.cancelAll()
            self.audioHost.interrupted()
        }
        audioSession.onMediaServicesReset = { [weak self] in
            guard let self else { return }
            self.mediaServicesResets += 1
            self.renderer.cancelAll()
            self.audioHost.recreateEngine()
        }
        renderer.onUtteranceStarted = { [weak self] in
            self?.utterancesStarted += 1
        }
        renderer.onTrimFailure = { [weak self] reason in
            self?.trimFallbacks += 1
            self?.lastTrimFailure = reason
        }
        renderer.onRenderOutcome = { [weak self] outcome in
            guard let self else { return }
            // Late buffers arrive after their own render has been reported,
            // so they ride on the next outcome, whatever became of it.
            if outcome.buffersAfterEnd > 0 {
                self.buffersAfterEnd += outcome.buffersAfterEnd
                self.rendersWithBuffersAfterEnd += 1
            }
            self.mismatchedBuffers += outcome.mismatchedBuffers
            if outcome.resumedAfterEnd > 0 {
                self.rendersResumedAfterEnd += 1
                self.resumeCount += outcome.resumedAfterEnd
                self.resumeGapTotal += outcome.resumeGapTotal
                self.longestResumeGap = max(self.longestResumeGap, outcome.longestResumeGap)
            }
            if outcome.endedByBackup {
                self.rendersEndedByBackup += 1
            }
            if let finish = outcome.previousVoiceFinish {
                self.voiceFinishMeasured += 1
                if let delay = finish.afterLastAudio {
                    self.voiceFinishSeen += 1
                    if finish.audioAfterFinish {
                        self.voiceFinishBeforeAudio += 1
                    } else {
                        self.voiceFinishDelayTotal += delay
                        self.longestVoiceFinishDelay = max(self.longestVoiceFinishDelay, delay)
                    }
                }
            }
            if outcome.reconnectedWhilePlaying {
                self.reconnectsWhilePlaying += 1
            }
            if outcome.timedOut {
                self.trimTimeouts += 1
                self.lastTimeoutIdleSeconds = outcome.idleSeconds
                self.lastTimeoutCharacters = outcome.characterCount
                return
            }
            if outcome.failure != nil {
                self.trimEmptyRenders += 1
                return
            }
            self.successfulRenders += 1
            self.totalRenderSeconds += outcome.renderSeconds
            self.averageRenderSeconds = self.totalRenderSeconds / Double(self.successfulRenders)
            if outcome.renderSeconds > self.slowestRenderSeconds {
                self.slowestRenderSeconds = outcome.renderSeconds
                self.slowestRenderCharacters = outcome.characterCount
            }
            if outcome.characterCount >= self.audioRatioMinimumCharacters {
                self.totalAudioSeconds += outcome.originalSeconds
                self.totalAudioCharacters += outcome.characterCount
                self.averageAudioPerCharacter = self.totalAudioSeconds / Double(self.totalAudioCharacters)
                let ratio = outcome.originalSeconds / Double(outcome.characterCount)
                if ratio < self.thinnestAudioPerCharacter ?? .infinity {
                    self.thinnestAudioPerCharacter = ratio
                    self.thinnestAudioCharacters = outcome.characterCount
                    self.thinnestAudioSeconds = outcome.originalSeconds
                }
            }
        }
        renderer.onLongUtteranceSpokenPlain = { [weak self] characters in
            guard let self else { return }
            self.longUtterancesSpokenPlain += 1
            self.longestPlainCharacters = max(self.longestPlainCharacters, characters)
        }
        renderer.onAudioReset = { [weak self] in
            self?.audioResets += 1
        }
        renderer.onTypingCancelHeld = { [weak self] in
            self?.typingCancelsHeld += 1
        }
        renderer.onSpeechCutOff = { [weak self] byCancel in
            guard let self else { return }
            if byCancel {
                self.cutOffByCancel += 1
            } else {
                self.cutOffByInterrupt += 1
            }
        }
        // A connection that died while the app couldn't run shows up as
        // failed only after backoff; reconnect right away instead when the
        // app returns to the foreground (iOS) or the Mac wakes from sleep.
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // An interruption whose end was never reported left the
                // session down; coming back to the app is the way back.
                self?.audioSession.resumeIfInterrupted()
                self?.reconnectAfterForeground()
            }
        }
        #elseif os(macOS)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconnectAfterForeground()
            }
        }
        #endif
        applyBaselines()
        // React to settings changes: update baselines live.
        settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.applyBaselines()
                    self.trimSpeechLog()
                    self.audioSession.setKeepAliveWanted(
                        self.settings.keepAliveInBackground && self.isConnectEnabled
                    )
                }
            }
            .store(in: &cancellables)
        // Picking a saved connection means "talk to that PC now". Edits to
        // the fields do not reconnect on every keystroke; the status names
        // the host actually in use, so a stale one is visible.
        settings.connectionSelected
            .sink { [weak self] in
                guard let self, self.isConnectEnabled,
                      self.connectedHost != self.settings.host || self.connectedPort != self.settings.port
                else { return }
                self.reconnect()
            }
            .store(in: &cancellables)
        if settings.autoConnect, !settings.host.isEmpty {
            connect()
        }
    }

    private func applyBaselines() {
        renderer.baseVoiceIdentifier = effectiveVoiceIdentifier()
        renderer.baseRate = effectiveRate()
        renderer.basePitch = Float(settings.basePitch)
        renderer.baseVolume = Float(settings.baseVolume)
        // Assigning the mode re-arms trimming after it disabled itself on a
        // voice that won't render, so touching any setting is the way back.
        renderer.pauseMode = settings.pauseMode
        renderer.pauseFactor = settings.pauseFactor
        renderer.trimCharacterLimit = settings.pauseCharacterLimit
    }

    /// The phone voice, honoring "follow PC voice": an explicit mapping
    /// wins; otherwise auto-pick a same-language sibling of the user's
    /// chosen voice (PC English Eloquence → phone English Eloquence).
    private func effectiveVoiceIdentifier() -> String? {
        guard settings.followPCVoice, let config = pcConfig else {
            return settings.voiceIdentifier
        }
        let key = Self.pcVoiceKey(for: config)
        if let mapped = settings.pcVoices.first(where: { $0.key == key })?.phoneVoiceId {
            return mapped
        }
        if let lang = config.lang, let auto = Self.autoVoice(
            forPCLang: lang,
            near: settings.voiceIdentifier
        ) {
            return auto
        }
        return settings.voiceIdentifier
    }

    /// The phone rate. "Follow PC rate" makes NVDA's rate a *relative*
    /// multiplier on the local baseline — the same 0–100 scale with 50 as the
    /// nominal midpoint that every prosody offset already uses — rather than
    /// replacing the baseline with it.
    ///
    /// It replaced it until now, which meant the slider did nothing at all
    /// while a PC was connected, with nothing in the UI to say so, and left
    /// the rate pinned to wherever NVDA's number happened to land: a normal
    /// NVDA rate of 80 mapped straight onto 0.8, near the top of AVSpeech's
    /// range, with no way to pull it back.
    private func effectiveRate() -> Float {
        let base = Float(settings.baseRate)
        guard settings.followPCRate, let rate = pcConfig?.rate else { return base }
        return min(max(base * (Float(rate) / 50.0), 0.05), 1.0)
    }

    static func pcVoiceKey(for config: SynthConfig) -> String {
        "\(config.synth)|\(config.voice ?? "")"
    }

    /// Same persona in the target language if available (Apple Eloquence
    /// personas exist per language), then same engine family, then any
    /// voice of that language.
    nonisolated static func autoVoice(forPCLang lang: String, near currentId: String?) -> String? {
        let bcp47 = lang.replacingOccurrences(of: "_", with: "-")
        let primary = bcp47.prefix(2)
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language == bcp47 || $0.language.prefix(2) == primary
        }
        guard !candidates.isEmpty else { return nil }
        let exact = candidates.filter { $0.language == bcp47 }
        let pool = exact.isEmpty ? candidates : exact
        if let currentId, let current = AVSpeechSynthesisVoice(identifier: currentId) {
            if current.language.prefix(2) == primary {
                return currentId // already speaking that language
            }
            if let samePersona = pool.first(where: { $0.name == current.name }) {
                return samePersona.identifier
            }
            let family = currentId.split(separator: ".").dropLast(2).joined(separator: ".")
            if !family.isEmpty, let sameFamily = pool.first(where: { $0.identifier.hasPrefix(family) }) {
                return sameFamily.identifier
            }
        }
        return AVSpeechSynthesisVoice(language: bcp47)?.identifier ?? pool.first?.identifier
    }

    // MARK: - Connection control

    func connect() {
        disconnectTransportOnly()
        guard !settings.host.isEmpty, settings.port > 0, settings.port <= 65535 else {
            connectionState = .disconnected("Host and port are not configured")
            return
        }
        let tcp = TCPSpeechTransport(
            host: settings.host,
            port: UInt16(settings.port),
            secret: settings.secret
        )
        tcp.onEvent = { [weak self, weak tcp] event in
            DispatchQueue.main.async {
                guard let self, let tcp, tcp === self.transport as? TCPSpeechTransport else {
                    // A replaced transport's trailing events must not
                    // clobber the live connection's state.
                    return
                }
                self.handle(event)
            }
        }
        transport = tcp
        connectedHost = settings.host
        connectedPort = settings.port
        isConnectEnabled = true
        tcp.start()
        audioSession.setKeepAliveWanted(settings.keepAliveInBackground)
    }

    func disconnect() {
        isConnectEnabled = false
        disconnectTransportOnly()
        renderer.cancelAll()
        audioSession.shutdown()
        connectionState = .idle
        // Dropping the link is what unmutes the PC, so don't keep showing
        // a control for a mute that no longer exists.
        isPCAudioMuted = false
        pcMuteAllowed = false
        // The connect button carries no spoken value, and .idle produces no
        // state event, so the announcement is the only confirmation.
        Announce.post(String(localized: "NVRS disconnected"))
    }

    private func disconnectTransportOnly() {
        transport?.stop()
        transport = nil
        connectedHost = nil
        connectedPort = nil
    }

    /// Drops the current connection and builds a fresh one, even while it
    /// still reads as connected -- the way out of a link that went quiet
    /// without anything reporting it.
    func reconnect() {
        guard isConnectEnabled else { return }
        // Set before the old transport goes, so the new one's "connecting"
        // isn't announced as a lost connection.
        connectionState = .connecting
        Announce.post(String(localized: "Reconnecting"))
        connect()
    }

    private func reconnectAfterForeground() {
        guard isConnectEnabled, connectionState != .connected else { return }
        connect()
    }

    /// Speaks a canned phrase through the exact same renderer/audio path as
    /// mirrored speech — separates audio problems from transport problems.
    func speakTest() {
        audioSession.speechActivity()
        audioError = audioSession.lastError
        #if os(macOS)
        let phrase = "NVRS test. Speech on this Mac is working."
        #else
        let phrase = "NVRS test. Speech on this iPhone is working."
        #endif
        let envelope = SpeechEnvelope(
            seq: 0,
            priority: .now,
            ts: 0,
            items: [.text(phrase)]
        )
        renderer.enqueue(envelope)
    }

    /// Pause-shortening spike: renders the probe phrase with the voice that
    /// mirrored speech would use, through `write(_:toBufferCallback:)`
    /// instead of `speak()`. `play` additionally schedules the result on our
    /// own engine, unmodified — the two halves of the question ("does this
    /// voice render offline" and "can we play what it gives us") stay
    /// separately answerable.
    func runRenderProbe(mode: PauseMode, silent: Bool) {
        guard !isProbing else { return }
        beginProbe(String(localized: "Rendering…"))
        if !silent {
            audioSession.speechActivity()
            audioError = audioSession.lastError
        }
        let voice = effectiveVoiceIdentifier().flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        renderProbe.run(
            voice: voice,
            rate: effectiveRate(),
            pitch: Float(settings.basePitch),
            volume: Float(settings.baseVolume),
            mode: mode,
            factor: settings.pauseFactor,
            silent: silent
        ) { [weak self] report in
            self?.endProbe(report)
        }
    }

    /// Spells a word through the trimmed path and reports the gaps between
    /// letters — the case where the phone used to lag far behind Windows.
    func runSpellProbe(mode: PauseMode) {
        guard !isProbing else { return }
        beginProbe(String(localized: "Spelling…"))
        audioSession.speechActivity()
        audioError = audioSession.lastError
        let voice = effectiveVoiceIdentifier().flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        renderProbe.spell(
            voice: voice,
            rate: effectiveRate(),
            pitch: Float(settings.basePitch),
            volume: Float(settings.baseVolume),
            mode: mode,
            factor: settings.pauseFactor
        ) { [weak self] report in
            self?.endProbe(report)
        }
    }

    /// A probe that never reports back would leave its buttons disabled for
    /// good, so every run carries a deadline.
    private func beginProbe(_ status: String) {
        isProbing = true
        probeReport = [status]
        probeToken += 1
        let token = probeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.isProbing, token == self.probeToken else { return }
            self.isProbing = false
            self.probeReport = [String(localized: "The probe did not report back within 20 seconds.")]
            Announce.post(String(localized: "Probe timed out"))
        }
    }

    private func endProbe(_ report: OfflineRenderProbe.Report) {
        probeToken += 1
        isProbing = false
        probeReport = report.lines
        Announce.post(report.headline)
    }

    /// Magic-tap target: mute/unmute local playback without dropping the link.
    func toggleLocalMute() {
        isLocalSpeechMuted.toggle()
        if isLocalSpeechMuted {
            renderer.cancelAll()
        }
        Announce.post(
            isLocalSpeechMuted
                ? String(localized: "NVRS speech off")
                : String(localized: "NVRS speech on")
        )
    }

    /// Asks the PC to mute or unmute its own speakers. The add-on echoes the
    /// result back, which is what finally sets `isPCAudioMuted`; the
    /// optimistic update here just keeps the toggle from snapping back
    /// during the round trip.
    func setPCAudioMuted(_ muted: Bool) {
        guard pcMuteAllowed else { return }
        isPCAudioMuted = muted
        transport?.send(.setPCMute(muted))
    }

    // MARK: - Event handling

    private func handle(_ event: TransportEvent) {
        switch event {
        case .stateChanged(let state):
            let wasConnected = connectionState == .connected
            connectionState = state
            if state == .connected {
                Announce.post(String(localized: "NVRS connected"))
            } else if case .refused(let reason) = state {
                // Said once, because nothing retries after it. A refusal the
                // add-on explained has already been spoken as a
                // compatibility problem.
                if reason != compatibilityProblem {
                    Announce.post(reason)
                }
            } else if wasConnected {
                Announce.post(String(localized: "NVRS connection lost"))
            }
            if state != .connected {
                isSpeechPaused = false
                // The PC unmutes itself the moment we drop off, so the
                // control must not linger showing a stale mute.
                isPCAudioMuted = false
                pcMuteAllowed = false
            }
        case .message(let message):
            handle(message)
        case .stats(let bytes, let lines, let failures):
            bytesReceived = bytes
            linesParsed = lines
            decodeFailures = failures
        }
    }

    private func handle(_ message: ServerMessage) {
        switch message {
        case .speech(let envelope):
            envelopesReceived += 1
            let text = envelope.plainText
            if !text.isEmpty {
                appendToLog(text)
            }
            if !isLocalSpeechMuted {
                audioSession.speechActivity()
                audioError = audioSession.lastError
                renderer.enqueue(envelope)
            }
        case .cancel:
            isSpeechPaused = false
            renderer.remoteCancel()
        case .pause(let paused):
            // Mirrors NVDA's shift key. Shown in the UI because a phone that
            // has gone quiet on purpose looks exactly like one that has
            // broken.
            isSpeechPaused = paused
            renderer.setPaused(paused)
        case .beep(let hz, let ms, let left, let right):
            if !isLocalSpeechMuted {
                audioSession.speechActivity()
                renderer.playImmediateBeep(hz: hz, ms: ms, pan: Float((right - left) / 100.0))
            }
        case .wave(let name):
            if !isLocalSpeechMuted {
                audioSession.speechActivity()
                soundPlayer.play(name)
            }
        case .pcMute(let muted, let allowed):
            let changed = muted != isPCAudioMuted
            isPCAudioMuted = muted
            pcMuteAllowed = allowed
            if changed {
                // Covers the PC-side shortcut too, so the phone always
                // says which end is talking.
                Announce.post(
                    muted
                        ? String(localized: "PC speech off")
                        : String(localized: "PC speech on")
                )
            }
        case .synthConfig(let config):
            pcConfig = config
            pcSynthDescription = config.voiceName ?? config.synth
            recordPCVoice(config)
            // Re-derive voice/rate in case "follow PC" settings are on.
            applyBaselines()
        case .hello(let peer, let peerMin, _):
            // Compatible when the two supported ranges overlap. An add-on that
            // predates versioning sends no hello at all, so silence is protocol 1
            // and never a fault -- otherwise this app would refuse every add-on
            // already installed.
            if peer < WireProtocol.minimum {
                reportIncompatible(
                    String(
                        localized: "The NVRS add-on on your PC is too old for this app. Update it from github.com/jonathans859/NVRS/releases."
                    )
                )
            } else if peerMin > WireProtocol.version {
                reportIncompatible(
                    String(
                        localized: "This app is too old for the NVRS add-on on your PC. Update the app from TestFlight."
                    )
                )
            }
        case .error(_, let message):
            // The add-on refusing us, with its reason, before it closes.
            reportIncompatible(message)
        case .challenge:
            // Answered inside the transport, which never forwards it up: the
            // handshake is not this layer's business.
            break
        case .unknown:
            break
        }
    }

    /// Says which half is out of date -- aloud, because this is a speech app for
    /// people who cannot read a banner, and a version mismatch is otherwise
    /// indistinguishable from "it just stopped working".
    private func reportIncompatible(_ message: String) {
        compatibilityProblem = message
        Announce.post(message)
        renderer.enqueue(
            SpeechEnvelope(seq: 0, priority: .now, ts: 0, items: [.text(message)])
        )
    }

    private func appendToLog(_ text: String) {
        speechLog.insert(SpokenLine(text: text), at: 0)
        trimSpeechLog()
    }

    /// Also runs when the limit setting changes, so lowering it takes
    /// effect on what is already on screen.
    private func trimSpeechLog() {
        let limit = max(1, settings.speechLogLimit)
        if speechLog.count > limit {
            speechLog.removeLast(speechLog.count - limit)
        }
    }

    private func recordPCVoice(_ config: SynthConfig) {
        let key = Self.pcVoiceKey(for: config)
        guard !settings.pcVoices.contains(where: { $0.key == key }) else { return }
        let label = "\(config.voiceName ?? config.voice ?? "?") (\(config.synth))"
        settings.pcVoices.append(
            PCVoice(key: key, label: label, lang: config.lang, phoneVoiceId: nil)
        )
    }

    // MARK: - Status text

    var statusSentence: String {
        let host = connectedHost ?? settings.host
        switch connectionState {
        case .idle:
            return String(localized: "Not connected.")
        case .connecting:
            return String(localized: "Connecting to \(host)…")
        case .connected:
            if let pcSynthDescription {
                return String(localized: "Connected to \(host). PC voice: \(pcSynthDescription).")
            }
            return String(localized: "Connected to \(host).")
        case .waiting(let reason):
            return String(localized: "Waiting for network: \(reason)")
        case .disconnected(let reason):
            if let reason {
                return String(localized: "Disconnected: \(reason). Retrying automatically.")
            }
            return String(localized: "Disconnected. Retrying automatically.")
        case .refused(let reason):
            return String(localized: "Stopped trying: \(reason)")
        }
    }
}
