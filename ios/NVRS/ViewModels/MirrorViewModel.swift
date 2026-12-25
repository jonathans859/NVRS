import AVFoundation
import Combine
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The connection and what the main screens show. Anything that changes
/// with every packet lives in `diagnostics` or `speechLog` instead, so the
/// views observing this object redraw only when something they show changes.
@MainActor
final class MirrorViewModel: ObservableObject {
    let diagnostics = MirrorDiagnostics()
    let speechLog = SpeechLog()
    @Published private(set) var connectionState: TransportState = .idle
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

    // Problems and probe results the screens show. The counters behind
    // Diagnostics live in `diagnostics`.
    /// Why the add-on refused us, or why we refused it: a protocol mismatch
    /// between the two halves. Distinct from a transport failure, because the
    /// fix is "update one side", not "check the network".
    @Published private(set) var compatibilityProblem: String?
    /// Pause-shortening spike: last offline-render report, newest first line.
    @Published private(set) var probeReport: [String] = []
    @Published private(set) var isProbing = false
    private var probeToken = 0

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
            self.diagnostics.audioInterruptions += 1
            self.renderer.cancelAll()
            self.audioHost.interrupted()
        }
        audioSession.onMediaServicesReset = { [weak self] in
            guard let self else { return }
            self.diagnostics.mediaServicesResets += 1
            self.renderer.cancelAll()
            self.audioHost.recreateEngine()
        }
        renderer.onUtteranceStarted = { [weak self] in
            self?.diagnostics.utterancesStarted += 1
        }
        renderer.onTrimFailure = { [weak self] reason in
            self?.diagnostics.trimFallbacks += 1
            self?.diagnostics.lastTrimFailure = reason
        }
        renderer.onRenderOutcome = { [weak self] outcome in
            self?.diagnostics.record(outcome)
        }
        renderer.onLongUtteranceSpokenPlain = { [weak self] characters in
            guard let self else { return }
            self.diagnostics.longUtterancesSpokenPlain += 1
            self.diagnostics.longestPlainCharacters = max(self.diagnostics.longestPlainCharacters, characters)
        }
        renderer.onAudioReset = { [weak self] in
            self?.diagnostics.audioResets += 1
        }
        renderer.onStalledSynthesizerReset = { [weak self] in
            self?.diagnostics.stalledSynthesizerResets += 1
        }
        renderer.onTypingCancelHeld = { [weak self] in
            self?.diagnostics.typingCancelsHeld += 1
        }
        renderer.onSpeechCutOff = { [weak self] byCancel in
            guard let self else { return }
            if byCancel {
                self.diagnostics.cutOffByCancel += 1
            } else {
                self.diagnostics.cutOffByInterrupt += 1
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
                      self.connectedHost != self.trimmedHost || self.connectedPort != self.settings.port
                else { return }
                self.reconnect()
            }
            .store(in: &cancellables)
        if settings.autoConnect, !trimmedHost.isEmpty {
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
        // A new attempt starts with a clean slate; the add-on says again if
        // it still has a problem with us.
        compatibilityProblem = nil
        // Trimmed the way saved connections already are: a pasted trailing
        // space otherwise fails as a DNS error.
        let host = trimmedHost
        guard !host.isEmpty, settings.port > 0, settings.port <= 65535 else {
            // Nothing retries this, so the status must not say it does.
            connectionState = .refused(String(localized: "Enter the PC's address and port in Settings."))
            return
        }
        let tcp = TCPSpeechTransport(
            host: host,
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
        connectedHost = host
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

    private var trimmedHost: String {
        settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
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
        diagnostics.audioError = audioSession.lastError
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
            diagnostics.audioError = audioSession.lastError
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
        diagnostics.audioError = audioSession.lastError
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

    /// Mutes or unmutes local playback without dropping the link.
    ///
    /// `announce` is for the paths with no focused control to speak the new
    /// state: magic tap, and the Mac menu, which closes as it is used. The
    /// on-screen toggle passes false, because VoiceOver speaks its new value
    /// by itself and an announcement on top clips it.
    func toggleLocalMute(announce: Bool) {
        isLocalSpeechMuted.toggle()
        if isLocalSpeechMuted {
            renderer.cancelAll()
        }
        guard announce else { return }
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
            diagnostics.bytesReceived = bytes
            diagnostics.linesParsed = lines
            diagnostics.decodeFailures = failures
        }
    }

    private func handle(_ message: ServerMessage) {
        switch message {
        case .speech(let envelope):
            diagnostics.envelopesReceived += 1
            let text = envelope.plainText
            if !text.isEmpty {
                appendToLog(text)
            }
            if !isLocalSpeechMuted {
                audioSession.speechActivity()
                diagnostics.audioError = audioSession.lastError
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
        case .unknown, .pong:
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
        speechLog.append(text, limit: settings.speechLogLimit)
    }

    private func trimSpeechLog() {
        speechLog.trim(to: settings.speechLogLimit)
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
        let host = connectedHost ?? trimmedHost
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
            return String(localized: "Not connected: \(reason)")
        }
    }
}
