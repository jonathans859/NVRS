import AVFoundation
import Foundation

/// Renders an utterance to PCM instead of playing it, via
/// `AVSpeechSynthesizer.write(_:toBufferCallback:)`.
///
/// Field-measured on Apple's 16 kHz voices: about 20× real time once warm,
/// so a one-second utterance costs ~50 ms before playback can start. The
/// first render after launch costs roughly three times that (engine warm-up).
final class SpeechBufferRenderer: NSObject, AVSpeechSynthesizerDelegate {
    /// How the voice's own "finished" callback lined up with its audio on
    /// one write. That callback is what ends a render now, so this is the
    /// check that it still comes after the last audio, and soon.
    struct VoiceFinish {
        /// Nil when the voice never said it had finished.
        var afterLastAudio: Double?
        /// Audio kept coming after the voice said it had finished, so
        /// finishing on the callback would have cut it off.
        var audioAfterFinish = false
    }

    struct Result {
        /// All buffers concatenated into one, in standard float format.
        /// Nil means the voice gave us nothing usable — the caller must fall
        /// back to ordinary `speak()` rather than drop the speech.
        var buffer: AVAudioPCMBuffer?
        var bufferCount = 0
        var emptyBuffers = 0
        var unreadableBuffers = 0
        var renderSeconds: Double = 0
        /// How long the renderer sat idle before this render was asked for.
        /// Nil for the first one. A render that hangs is suspected to be a
        /// cold re-warm, and it is the quiet before it — not its own
        /// duration — that would show that.
        var idleSeconds: Double?
        var timedOut = false
        /// The first attempt came back empty and we asked again.
        var retried = false
        /// Buffers that arrived after a write had already signalled its end,
        /// counted since the previous result. Anything here means the end
        /// marker came early and the audio after it was never played - a
        /// render that succeeds but says only part of its text.
        var buffersAfterEnd = 0
        /// Buffers left out of the joined audio because their format did not
        /// match the first one's. Also audio the user never hears.
        var mismatchedBuffers = 0
        /// More audio arrived after an end marker, inside the grace period,
        /// and was kept. Each one is a sentence that used to be cut off.
        var resumedAfterEnd = 0
        /// How long the voice went quiet after an early end marker before
        /// its audio came back. What `endGrace` has to cover, and no more.
        var resumeGapTotal: Double = 0
        var longestResumeGap: Double = 0
        /// The voice never said it had finished within `endGrace` of its end
        /// marker, so the backup wait ended the render instead.
        var endedByBackup = false
        /// The voice said it had finished and no end marker had come, so
        /// its finish alone ended the render. iOS 27.3 stopped sending the
        /// zero-length end buffer; before this counted, every render there
        /// waited out the watchdog and was reported as hung.
        var endedWithoutMarker = false
        /// Started while the other synthesizer was still finishing an
        /// abandoned write, instead of waiting for it.
        var overlapped = false
        /// The *previous* render's, since the voice may say it finished
        /// only after that render was handed on.
        var previousVoiceFinish: VoiceFinish?

        var failure: String? {
            if timedOut { return "render timed out" }
            if buffer == nil { return "voice returned no audio" }
            return nil
        }
    }

    /// How long one render may take before the caller gives up on it and
    /// speaks the utterance the ordinary way, scaled by how much text there
    /// is.
    ///
    /// Measured over 1425 field renders: about 30 ms fixed plus 0.3 ms per
    /// character at the worst (92 ms for 309 characters). A flat 3 s was
    /// therefore 33x the slowest healthy render — and since the watchdog only
    /// ever fires on a stall, that number was really deciding how long a
    /// stall is allowed to sound like silence. Three seconds of it, three
    /// times over, is what one bad minute sounded like in the field.
    ///
    /// This is roughly 5x the measured cost at every length: 0.6 s for short
    /// text, 3.3 s at a 2000-character limit. Past 400 characters it is
    /// extrapolation — nothing longer reached the renderer before — so watch
    /// `lastTimeoutCharacters` in the diagnostics for honest renders being
    /// cut off.
    private let timeoutBase: TimeInterval = 0.3
    private let timeoutPerCharacter: TimeInterval = 0.0015
    /// The first render after launch costs about three times a warm one, and
    /// a cold re-warm after a long idle is suspected to do the same. For
    /// short utterances the floor is what covers that.
    private let timeoutFloor: TimeInterval = 0.6

    func timeout(forCharacters characters: Int) -> TimeInterval {
        max(timeoutFloor, timeoutBase + Double(characters) * timeoutPerCharacter)
    }

    /// Back-to-back `write()` calls on one synthesizer return nothing at all
    /// for the second one often enough to matter — measured while spelling,
    /// where utterances are one character and follow each other as fast as
    /// they render. A short breather between writes, and one retry when a
    /// render still comes back empty, is what keeps letters from vanishing.
    private let minimumWriteGap: TimeInterval = 0.03
    private let retryDelay: TimeInterval = 0.08

    /// The render after an aborted write goes to a synthesizer built seconds
    /// ago, so it is cold as well as new; this gives it a moment before the
    /// next write lands on it. Not measured — the retry above remains the
    /// real safety net, and the length-scaled allowance already carries
    /// enough headroom for a cold render (3x a warm one, against a floor of
    /// 5x) that a fresh instance should not time out on arrival.
    private let abortSettleGap: TimeInterval = 0.12

    /// How long to keep listening after an end marker before calling the
    /// render complete. On the Mac, speech was cut short with pause
    /// shortening on and never with it off, while every render reported
    /// success: the likeliest reading is a voice that sends its zero-length
    /// buffer before the last of its audio. Waiting a moment keeps that
    /// audio; `Result.resumedAfterEnd` says whether it happens, and
    /// `buffersAfterEnd` whether the wait is long enough. The iPhone was
    /// spared at first, then showed the same cut-offs, so both wait now.
    ///
    /// Only a backup: a render normally ends as soon as the end marker and
    /// the voice's own "finished" callback are both in. Measured over 2053
    /// iPhone renders, that callback came every time, never before audio
    /// still on its way, and 6 ms after the last audio on average (19 ms at
    /// most) - where waiting out the grace cost the full 50 ms every time.
    /// `Result.endedByBackup` counts the renders it still has to end.
    ///
    /// Raised from 50 ms once the finish callback became what ends a render
    /// with or without a marker (iOS 27.3 sends none). The grace now costs
    /// nothing while that callback comes, and iOS 27.2 sends an end marker
    /// after every ~210-character part of a long utterance, so a short
    /// grace risked cutting one off at a slow part boundary.
    private let endGrace: TimeInterval = 0.3
    private var endGraceWork: DispatchWorkItem?
    private var endMarkerAt: CFAbsoluteTime?

    private struct WriteTiming {
        let token: Int
        let utterance: AVSpeechUtterance
        var lastAudioAt: CFAbsoluteTime?
        var voiceFinishedAt: CFAbsoluteTime?
        var audioAfterVoiceFinished = false

        var summary: VoiceFinish? {
            guard let lastAudioAt else { return nil }
            return VoiceFinish(
                afterLastAudio: voiceFinishedAt.map { $0 - lastAudioAt },
                audioAfterFinish: audioAfterVoiceFinished
            )
        }
    }
    /// The latest write, kept until the next render starts so a late
    /// "finished" is still caught. Private queue only.
    private var timing: WriteTiming?

    private let queue = DispatchQueue(label: "com.jonathan859.nvrs.bufferrender")

    /// One synthesizer, and when it can take its next write.
    private final class Voice {
        /// Replaced outright whenever a write hangs, so it is main-queue-only.
        var synthesizer = AVSpeechSynthesizer()
        // The rest belongs to the private queue.
        var lastWriteEndedAt: CFAbsoluteTime = 0
        /// The last write was aborted rather than finished, so the next one
        /// waits longer before assuming the synthesizer is free.
        var aborted = false
        /// An abandoned write it is still working through.
        var draining: AVSpeechUtterance?
    }

    /// `write()` has no cancel, so speech that was cut off mid-render keeps
    /// its synthesizer busy to the end of its text, and new speech had to
    /// wait for that: up to a tenth of a second for an ordinary sentence,
    /// more for a long one, on exactly the key press that interrupted it.
    /// With a second one standing by, the new speech starts there at once.
    private let voices = [Voice(), Voice()]
    private var active = 0
    /// Renders in a row that came back without audio while overlapping an
    /// abandoned one. If this system can't run two at a time, it shows here,
    /// and after a few we go back to waiting.
    private var overlapFailures = 0
    private let maxOverlapFailures = 3
    /// The render came back empty while the other synthesizer was still
    /// busy. Asking again before that one is done would fail the same way.
    private var retryOnceDrained = false

    private var busy = false
    private var buffers: [AVAudioPCMBuffer] = []
    private var result = Result()
    private var startedAt: CFAbsoluteTime = 0
    private var finishedAt: CFAbsoluteTime = 0
    private var attempt = 0
    private var pendingUtterance: AVSpeechUtterance?
    /// Identifies which `write()` call a buffer belongs to. The callback
    /// itself carries no such marker, so buffers arriving late from a write
    /// we have already given up on would otherwise be collected as part of
    /// the *next* utterance — which is how spelling ended up saying letters
    /// that were never asked for.
    private var writeToken = 0
    /// The write that last signalled its end. Buffers still arriving for it
    /// are counted, not collected; see `Result.buffersAfterEnd`.
    private var endedToken = -1
    private var buffersAfterEnd = 0
    private var watchdog: DispatchWorkItem?
    private var completion: ((Result) -> Void)?

    override init() {
        super.init()
        for voice in voices {
            voice.synthesizer.delegate = self
        }
    }

    /// Gives up on the render in progress and frees the renderer for the
    /// next one, if the other synthesizer is available. If it isn't, the
    /// render runs to its end as if nothing had been asked. Its completion
    /// is delivered either way.
    func abandon() {
        queue.async { [weak self] in
            guard let self, self.busy, let utterance = self.pendingUtterance,
                  self.overlapFailures < self.maxOverlapFailures else { return }
            let current = self.voices[self.active]
            let other = 1 - self.active
            guard self.voices[other].draining == nil else { return }

            self.watchdog?.cancel()
            self.watchdog = nil
            self.endGraceWork?.cancel()
            self.endGraceWork = nil
            self.endMarkerAt = nil
            current.draining = utterance
            // One that never finishes is wedged for good; see `finish`.
            let allowance = self.retryDelay + self.abortSettleGap
                + self.timeout(forCharacters: utterance.speechString.count)
            self.queue.asyncAfter(deadline: .now() + allowance) { [weak self] in
                guard let self, current.draining === utterance else { return }
                self.replaceSynthesizer(of: current)
                self.drained(current)
            }
            self.active = other
            // Whatever the abandoned write still delivers is for no one, and
            // says nothing about how voices end their audio.
            self.writeToken += 1
            self.timing = nil
            self.finishedAt = CFAbsoluteTimeGetCurrent()
            self.buffers = []
            self.pendingUtterance = nil
            self.busy = false
            let completion = self.completion
            self.completion = nil
            DispatchQueue.main.async {
                // Empty: whoever asked has moved on and won't look at it.
                completion?(Result())
            }
        }
    }

    /// Private queue.
    private func drained(_ voice: Voice) {
        voice.draining = nil
        if retryOnceDrained {
            retryOnceDrained = false
            startWrite(after: retryDelay)
        }
    }

    /// Private queue. The write that never came back keeps the old instance
    /// alive until it returns, if it ever does.
    private func replaceSynthesizer(of voice: Voice) {
        voice.aborted = true
        voice.lastWriteEndedAt = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            voice.synthesizer.stopSpeaking(at: .immediate)
            voice.synthesizer = AVSpeechSynthesizer()
            voice.synthesizer.delegate = self
        }
    }

    /// Completion is always delivered on the main queue, exactly once.
    func render(_ utterance: AVSpeechUtterance, completion: @escaping (Result) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.busy else {
                // Reported as a failure, which means the caller speaks it the
                // ordinary way rather than losing it.
                DispatchQueue.main.async { completion(Result()) }
                return
            }
            self.busy = true
            self.buffers = []
            self.result = Result()
            self.completion = completion
            self.attempt = 0
            self.pendingUtterance = utterance
            self.result.previousVoiceFinish = self.timing?.summary
            self.startedAt = CFAbsoluteTimeGetCurrent()
            if self.finishedAt > 0 {
                self.result.idleSeconds = self.startedAt - self.finishedAt
            }
            self.startWrite(after: 0)
        }
    }

    private func startWrite(after extraDelay: TimeInterval) {
        guard let utterance = pendingUtterance else { return }
        writeToken += 1
        let token = writeToken
        timing = WriteTiming(token: token, utterance: utterance)
        let voice = voices[active]
        let sinceLastWrite = CFAbsoluteTimeGetCurrent() - voice.lastWriteEndedAt
        let gap = voice.aborted ? abortSettleGap : minimumWriteGap
        voice.aborted = false
        let delay = max(gap - sinceLastWrite, 0) + extraDelay

        let watchdog = DispatchWorkItem { [weak self] in
            self?.finish(timedOut: true)
        }
        self.watchdog = watchdog
        var allowance = timeout(forCharacters: utterance.speechString.count)
        if let abandoned = voices[1 - active].draining {
            result.overlapped = true
            // The system may still work through the two one after the other.
            allowance += timeout(forCharacters: abandoned.speechString.count)
        }
        queue.asyncAfter(deadline: .now() + delay + allowance, execute: watchdog)

        // Drive the synthesizer from the main thread, like the ordinary
        // speak() path — write-versus-speak should be the only difference.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            voice.synthesizer.write(utterance) { [weak self] buffer in
                // The callback arrives on an internal queue and the buffer
                // may be recycled afterwards, so copy immediately.
                self?.queue.async {
                    self?.accept(buffer, from: token)
                }
            }
        }
    }

    // MARK: - Collection (private queue)

    private func accept(_ buffer: AVAudioBuffer, from token: Int) {
        if token == endedToken, let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 {
            buffersAfterEnd += 1
            noteAudio(from: token)
            return
        }
        // Anything from a superseded write belongs to an utterance we are no
        // longer rendering; collecting it would corrupt this one.
        guard busy, token == writeToken else { return }
        guard let pcm = buffer as? AVAudioPCMBuffer else {
            result.unreadableBuffers += 1
            return
        }
        // A zero-length buffer is the documented end-of-stream signal.
        guard pcm.frameLength > 0 else {
            result.emptyBuffers += 1
            // Nothing collected yet: finish now, so the retry below runs.
            // The voice already said it finished: nothing more is coming.
            if buffers.isEmpty || (timing?.token == token && timing?.voiceFinishedAt != nil) {
                endedToken = token
                finish(timedOut: false)
                return
            }
            endGraceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.busy, token == self.writeToken else { return }
                self.result.endedByBackup = true
                self.endedToken = token
                self.finish(timedOut: false)
            }
            endGraceWork = work
            endMarkerAt = CFAbsoluteTimeGetCurrent()
            queue.asyncAfter(deadline: .now() + endGrace, execute: work)
            return
        }
        if let pendingEnd = endGraceWork {
            pendingEnd.cancel()
            endGraceWork = nil
            result.resumedAfterEnd += 1
            if let marker = endMarkerAt {
                let gap = CFAbsoluteTimeGetCurrent() - marker
                result.resumeGapTotal += gap
                result.longestResumeGap = max(result.longestResumeGap, gap)
            }
        }
        endMarkerAt = nil
        noteAudio(from: token)
        if let converted = Self.floatCopy(of: pcm) {
            buffers.append(converted)
            result.bufferCount += 1
        } else {
            result.unreadableBuffers += 1
        }
    }

    private func finish(timedOut: Bool) {
        guard busy else { return }
        watchdog?.cancel()
        watchdog = nil
        endGraceWork?.cancel()
        endGraceWork = nil
        endMarkerAt = nil
        finishedAt = CFAbsoluteTimeGetCurrent()
        voices[active].lastWriteEndedAt = finishedAt
        // The first attempt decides: a retry that works still came late.
        if result.overlapped, attempt == 0 {
            overlapFailures = buffers.isEmpty || timedOut ? overlapFailures + 1 : 0
        }

        if timedOut {
            // The write that never came back still holds the synthesizer, and
            // a fresh write() issued against a busy one returns nothing at all
            // — which is how a single timeout became a run of failed renders
            // and a stretch of unshortened pauses.
            //
            // stopSpeaking() was the first attempt at letting go of it, and
            // the field says it does not work: build 36 logged a session where
            // the successful-render count froze the moment the first write
            // hung and never moved again, while every later render timed out,
            // including one-character ones. write() has no cancel, and a
            // wedged instance stays wedged for the life of the process —
            // which is why the only cure anyone found was restarting the app.
            //
            // So throw the instance away instead. Late buffers from the dead
            // one are already ignored by `writeToken`, and it is released once
            // its write returns, if it ever does — a synthesizer leaked per
            // hang is a far smaller price than losing shortening until relaunch.
            replaceSynthesizer(of: voices[active])
        }

        // An empty result is usually the synthesizer not being ready yet
        // rather than a voice that cannot render; ask once more before
        // giving up, because giving up costs a spoken letter.
        if buffers.isEmpty, !timedOut, attempt == 0 {
            attempt = 1
            result.retried = true
            // A fresh object, so a late "finished" from the first write can
            // never be matched to the retry and end it early.
            pendingUtterance = pendingUtterance?.renderCopy()
            if voices[1 - active].draining != nil {
                retryOnceDrained = true
            } else {
                startWrite(after: retryDelay)
            }
            return
        }

        busy = false
        pendingUtterance = nil
        result.renderSeconds = CFAbsoluteTimeGetCurrent() - startedAt
        result.timedOut = timedOut
        // A timeout means we may be holding half an utterance; speaking half
        // of something is worse than falling back, so hand back nothing.
        result.buffer = timedOut ? nil : SilenceTrimmer.concatenated(buffers)
        if let first = buffers.first?.format, !timedOut {
            result.mismatchedBuffers = buffers.filter {
                $0.format.sampleRate != first.sampleRate || $0.format.channelCount != first.channelCount
            }.count
        }
        result.buffersAfterEnd = buffersAfterEnd
        buffersAfterEnd = 0
        buffers = []
        let finished = result
        let completion = self.completion
        self.completion = nil
        DispatchQueue.main.async {
            completion?(finished)
        }
    }

    // MARK: - Voice finish

    private func noteAudio(from token: Int) {
        guard timing?.token == token else { return }
        timing?.lastAudioAt = CFAbsoluteTimeGetCurrent()
        if timing?.voiceFinishedAt != nil {
            timing?.audioAfterVoiceFinished = true
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let at = CFAbsoluteTimeGetCurrent()
        queue.async { [weak self] in
            guard let self else { return }
            if let voice = self.voices.first(where: { $0.draining === utterance }) {
                voice.lastWriteEndedAt = at
                self.drained(voice)
                return
            }
            // A retry writes its own copy of the utterance, so a match here
            // is always this write's own "finished".
            guard let timing = self.timing, timing.utterance === utterance,
                  timing.voiceFinishedAt == nil else { return }
            self.timing?.voiceFinishedAt = at
            guard self.busy, timing.token == self.writeToken else { return }
            // Ends the render whether or not the end marker came. iOS 27.3
            // stopped sending it, and waiting for it made every render hang
            // until the watchdog and fall back to plain speech. With no
            // audio at all, this is an empty render: finishing now runs the
            // retry instead of waiting for the watchdog.
            if timing.lastAudioAt != nil, self.endGraceWork == nil {
                self.result.endedWithoutMarker = true
            }
            self.endedToken = timing.token
            self.finish(timedOut: false)
        }
    }

    // MARK: - Format normalisation

    /// Copies any PCM buffer into a standard non-interleaved float buffer.
    /// Apple's TTS hands back int16 for several voices, and
    /// `AVAudioPlayerNode` insists on the format its connection was made
    /// with, so normalising once here removes both problems.
    static func floatCopy(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let source = buffer.format
        let frames = Int(buffer.frameLength)
        let channels = Int(source.channelCount)
        guard frames > 0, channels > 0,
              let target = AVAudioFormat(
                  standardFormatWithSampleRate: source.sampleRate,
                  channels: source.channelCount
              ),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(frames)),
              let destination = output.floatChannelData
        else { return nil }
        output.frameLength = AVAudioFrameCount(frames)
        let step = source.isInterleaved ? channels : 1

        switch source.commonFormat {
        case .pcmFormatFloat32:
            guard let samples = buffer.floatChannelData else { return nil }
            for channel in 0..<channels {
                let base = source.isInterleaved ? samples[0] + channel : samples[channel]
                for frame in 0..<frames {
                    destination[channel][frame] = base[frame * step]
                }
            }
        case .pcmFormatInt16:
            guard let samples = buffer.int16ChannelData else { return nil }
            let scale = Float(1.0 / 32768.0)
            for channel in 0..<channels {
                let base = source.isInterleaved ? samples[0] + channel : samples[channel]
                for frame in 0..<frames {
                    destination[channel][frame] = Float(base[frame * step]) * scale
                }
            }
        case .pcmFormatInt32:
            guard let samples = buffer.int32ChannelData else { return nil }
            let scale = Float(1.0 / 2147483648.0)
            for channel in 0..<channels {
                let base = source.isInterleaved ? samples[0] + channel : samples[channel]
                for frame in 0..<frames {
                    destination[channel][frame] = Float(base[frame * step]) * scale
                }
            }
        default:
            return nil
        }
        return output
    }
}
