import AVFoundation
import Foundation

#if os(macOS)

/// macOS has no AVAudioSession and no app suspension: audio always plays,
/// the process keeps running, and nothing ducks. Same surface as the iOS
/// controller so the view model stays platform-free; every call is a no-op.
@MainActor
final class AudioSessionController {
    private(set) var lastError: String?
    var isRendererIdle: (() -> Bool)?
    var startSilentEngine: (() -> Void)?
    var stopSilentEngine: (() -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onMediaServicesReset: (() -> Void)?

    func setKeepAliveWanted(_ wanted: Bool) {}
    func resumeIfInterrupted() {}
    func speechActivity() {}
    func rendererBecameIdle() {}
    func shutdown() {}
}

#else

/// Manages the playback session across three modes:
///
/// - `speaking`: mirrored speech is flowing — low-latency IO buffer. Mixes
///   with other audio like idle mode does; only the buffer differs.
/// - `idleKeepAlive`: connected but quiet — session stays active and a
///   silent engine keeps rendering so iOS doesn't suspend the app (the
///   pocket use case). No ducking, and a long IO buffer (~10 wakeups/s)
///   keeps the battery cost low.
/// - `inactive`: not connected or keep-alive disabled — session released.
@MainActor
final class AudioSessionController {
    private enum Mode {
        case inactive
        case idleKeepAlive
        case speaking
    }

    /// How long after the last speech before dropping back to idle mode.
    private let idleGraceSeconds: TimeInterval = 120
    /// Every render waits for the next buffer to start, so this is part of the
    /// delay between a key press and hearing its result. The audio is ready
    /// before it is scheduled, so a short buffer has nothing to be late with.
    private let speakingBufferDuration: TimeInterval = 0.005
    private let idleBufferDuration: TimeInterval = 0.1

    private var mode: Mode = .inactive
    private var keepAliveWanted = false
    private var idleWork: DispatchWorkItem?

    /// Last activation failure, for the diagnostics UI. Nil when healthy.
    private(set) var lastError: String?

    /// True while the renderer still has queued work; checked before lapsing.
    var isRendererIdle: (() -> Bool)?

    /// Start/stop the silent rendering engine (the renderer's beep engine
    /// doubles as it); set by the view model.
    var startSilentEngine: (() -> Void)?
    var stopSilentEngine: (() -> Void)?

    /// A call, Siri or an alarm took the session. The system has already
    /// deactivated it and stopped the engine; the owner drops what was
    /// queued, since speech from before a call is stale after it.
    var onInterruptionBegan: (() -> Void)?

    /// The media server restarted and every audio object is dead. The owner
    /// rebuilds its engine; the session is set up again here, after that.
    var onMediaServicesReset: (() -> Void)?

    init() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(raw.flatMap { AVAudioSession.InterruptionType(rawValue: $0) })
            }
        }
        center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        }
    }

    /// Without this, `mode` still said speaking or idle after a call, so
    /// every guard below skipped reactivation: the keep-alive stayed stopped,
    /// iOS suspended the app, and speech stopped arriving until the app was
    /// opened again.
    ///
    /// `.ended` is acted on whether or not it carries `.shouldResume`. That
    /// flag is there to stop an app cutting off audio that took over from
    /// it, and this session mixes with others, so it cuts off nothing. An
    /// interruption that never reports its end is caught by the next speech
    /// or the next return to the foreground, since both reactivate from
    /// `.inactive`.
    private func handleInterruption(_ type: AVAudioSession.InterruptionType?) {
        switch type {
        case .began:
            mode = .inactive
            onInterruptionBegan?()
            // After the callback: dropping the queue reports the renderer
            // idle, which would schedule a lapse into keep-alive mid-call.
            idleWork?.cancel()
            idleWork = nil
        case .ended:
            resumeIfInterrupted()
        default:
            break
        }
    }

    private func handleMediaServicesReset() {
        mode = .inactive
        onMediaServicesReset?()
        idleWork?.cancel()
        idleWork = nil
        resumeIfInterrupted()
    }

    /// Puts the session back the way the app's state says it should be,
    /// after an interruption or anything else that took it away.
    func resumeIfInterrupted() {
        guard mode == .inactive else { return }
        if !(isRendererIdle?() ?? true) {
            enterSpeaking()
            scheduleIdleLapse()
        } else if keepAliveWanted {
            enterIdleKeepAlive()
        }
    }

    /// Keep-alive intent: on while the user wants a connection and the
    /// setting is enabled. Holds the app alive in background to receive
    /// and reconnect.
    func setKeepAliveWanted(_ wanted: Bool) {
        keepAliveWanted = wanted
        if wanted {
            if mode == .inactive {
                enterIdleKeepAlive()
            } else if mode == .speaking {
                startSilentEngine?()
            }
        } else if mode == .idleKeepAlive {
            deactivate()
        }
    }

    func speechActivity() {
        idleWork?.cancel()
        idleWork = nil
        enterSpeaking()
    }

    func rendererBecameIdle() {
        scheduleIdleLapse()
    }

    func shutdown() {
        idleWork?.cancel()
        idleWork = nil
        keepAliveWanted = false
        deactivate()
    }

    // MARK: - Mode transitions

    private func configure(
        options: AVAudioSession.CategoryOptions,
        bufferDuration: TimeInterval
    ) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: options)
            try? session.setPreferredIOBufferDuration(bufferDuration)
            try session.setActive(true)
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func enterSpeaking() {
        guard mode != .speaking else { return }
        // Mix, never duck (field-requested 2026-08-19). Ducking outlived the
        // speech that caused it: the session only lapses back to idle
        // options 120s after the renderer goes quiet, and a working NVDA
        // session refreshes that timer constantly — so the duck was
        // effectively permanent. Fallback ladder: never end up silent on
        // the default session.
        let ok = configure(options: [.mixWithOthers], bufferDuration: speakingBufferDuration)
            || configure(options: [], bufferDuration: speakingBufferDuration)
        if ok {
            mode = .speaking
            if keepAliveWanted {
                startSilentEngine?()
            }
        }
    }

    private func enterIdleKeepAlive() {
        guard keepAliveWanted else {
            deactivate()
            return
        }
        guard mode != .idleKeepAlive else { return }
        // Mix, don't duck: idling must not squash the user's music.
        let ok = configure(options: [.mixWithOthers], bufferDuration: idleBufferDuration)
            || configure(options: [], bufferDuration: idleBufferDuration)
        if ok {
            mode = .idleKeepAlive
            startSilentEngine?()
        }
    }

    private func scheduleIdleLapse() {
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRendererIdle?() ?? true else { return }
            self.enterIdleKeepAlive()
        }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleGraceSeconds, execute: work)
    }

    private func deactivate() {
        stopSilentEngine?()
        guard mode != .inactive else { return }
        mode = .inactive
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

#endif
