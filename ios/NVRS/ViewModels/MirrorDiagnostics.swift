import Foundation

/// Every counter behind the Diagnostics sheet, kept apart from the view
/// model on purpose. Most of them change with every packet, and while they
/// lived on the view model each change redrew every view observing it,
/// Settings included. With NVDA talking, an open menu in Settings lost
/// VoiceOver focus to "Dismiss context menu". Only the Diagnostics sheet
/// observes this object.
@MainActor
final class MirrorDiagnostics: ObservableObject {
    @Published var envelopesReceived = 0
    @Published var utterancesStarted = 0
    @Published var audioError: String?
    @Published var bytesReceived = 0
    @Published var linesParsed = 0
    @Published var decodeFailures = 0
    /// Times the audio graph was torn down mid-speech and the speech it was
    /// playing had to be queued again.
    @Published var audioResets = 0
    /// Times a call, Siri or an alarm took the audio session, and times the
    /// media server restarted under us. Each one dropped queued speech.
    @Published var audioInterruptions = 0
    @Published var mediaServicesResets = 0
    /// Times the system synthesizer never said it had finished and the queue
    /// had to be freed by hand.
    @Published var stalledSynthesizerResets = 0
    /// Keystroke cancels held back so fast typing queues instead of
    /// swallowing itself.
    @Published var typingCancelsHeld = 0
    /// Utterances that fell back to plain speak() because the render failed.
    @Published var trimFallbacks = 0
    @Published var lastTrimFailure: String?
    /// The fallbacks split by cause. A hung render is heard as a stall; a
    /// voice returning nothing is not. One timeout used to drag several of
    /// the latter behind it, so the two counts climbing together is the
    /// signature of a cascade rather than of independent failures.
    @Published var trimTimeouts = 0
    @Published var trimEmptyRenders = 0
    /// Renders started on the standby synthesizer while the other was still
    /// busy with speech that had been cut off, and how many of those needed
    /// a second attempt or failed. See `SpeechBufferRenderer.abandon()`.
    @Published var overlappedRenders = 0
    @Published var overlappedRendersInTrouble = 0
    /// What a *healthy* render costs. Failures are excluded on purpose: a
    /// timeout is pinned to the watchdog rather than to the voice, so
    /// leaving it in hides the slowest render that actually succeeded -
    /// which is the number a length-scaled timeout has to be sized against.
    @Published var successfulRenders = 0
    @Published var averageRenderSeconds = 0.0
    @Published var slowestRenderSeconds = 0.0
    /// Length of that slowest successful render, so its cost can be read
    /// against the size of the text instead of guessed at.
    @Published var slowestRenderCharacters = 0
    /// How long the renderer had been quiet before the last render that
    /// hung. A cold re-warm predicts a long gap here; anything else
    /// predicts a short one — which is the whole point of recording it.
    @Published var lastTimeoutIdleSeconds: Double?
    /// Length of the utterance that hung. A long one points at the flat
    /// timeout cutting off honest work; a short one points at a real stall.
    @Published var lastTimeoutCharacters: Int?
    /// Utterances too long to render, spoken the plain way instead. Says
    /// how much text is losing pause shortening to the length limit.
    @Published var longUtterancesSpokenPlain = 0
    @Published var longestPlainCharacters = 0
    /// Where speech that rendered fine can still go missing: stopped by the
    /// PC, cut short by the voice, or dropped on the way to the speaker.
    /// Each one points at a different fix, which is why they are counted
    /// apart.
    @Published var cutOffByCancel = 0
    @Published var cutOffByInterrupt = 0
    @Published var buffersAfterEnd = 0
    @Published var rendersWithBuffersAfterEnd = 0
    /// Renders that kept going after an early end marker, and were kept
    /// whole because the renderer waited for them.
    @Published var rendersResumedAfterEnd = 0
    /// What the end grace has to cover: how long the voice went quiet
    /// after an early end before its audio came back.
    @Published var resumeCount = 0
    @Published var resumeGapTotal = 0.0
    @Published var longestResumeGap = 0.0
    /// Renders the voice never said it had finished, ended by the backup
    /// wait instead. Each one cost the full grace the finish signal saves.
    @Published var rendersEndedByBackup = 0
    /// Renders the voice's finish ended with no end marker in. iOS 27.3
    /// stopped sending the marker; this says the OS in hand is one of those.
    @Published var rendersWithoutEndMarker = 0
    /// Whether the voice's own "finished" callback could end a render
    /// instead of the grace: it has to come every time, and never before
    /// audio that is still on its way.
    @Published var voiceFinishMeasured = 0
    @Published var voiceFinishSeen = 0
    @Published var voiceFinishBeforeAudio = 0
    @Published var voiceFinishDelayTotal = 0.0
    @Published var longestVoiceFinishDelay = 0.0
    @Published var mismatchedBuffers = 0
    @Published var reconnectsWhilePlaying = 0
    /// Rendered audio against the length of the text. A render that says
    /// only part of its text shows up as a thinnest figure far below the
    /// average. Short utterances are left out: a single letter is mostly
    /// silence, so its ratio says nothing about truncation.
    @Published var averageAudioPerCharacter = 0.0
    @Published var thinnestAudioPerCharacter: Double?
    @Published var thinnestAudioCharacters = 0
    @Published var thinnestAudioSeconds = 0.0
    private let audioRatioMinimumCharacters = 20
    /// How loud rendered speech comes out, for matching it to the system
    /// path, which is audibly louder. Peaks say how much a boost could add
    /// before clipping; the speech level says how loud it actually is.
    /// Renders below full volume are counted, because their figures are
    /// lower for that reason alone.
    @Published var levelRenders = 0
    @Published var rendersBelowFullVolume = 0
    @Published var loudestPeakDB = -Double.infinity
    @Published var averagePeakDB = -Double.infinity
    @Published var averageSpeechLevelDB = -Double.infinity
    @Published var lastRenderChannels: UInt32 = 0
    @Published var lastMixerChannels: UInt32 = 0
    @Published var lastRenderSampleRate = 0.0
    private var peakDBTotal = 0.0
    private var speechLevelDBTotal = 0.0
    private var speechLevelRenders = 0
    private var totalAudioSeconds = 0.0
    private var totalAudioCharacters = 0
    private var totalRenderSeconds = 0.0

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
        if stalledSynthesizerResets > 0 {
            lines.append("The system voice never said it had finished \(stalledSynthesizerResets) times; the queue was freed on the next cancel.")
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
        if overlappedRenders > 0 {
            lines.append("Started \(overlappedRenders) renders without waiting for speech that had been cut off; \(overlappedRendersInTrouble) of them failed or needed a second attempt.")
        }
        if levelRenders > 0 {
            let loudest = String(format: "%.1f", loudestPeakDB)
            let peak = String(format: "%.1f", averagePeakDB)
            var line = "Rendered speech peaks at \(loudest) dBFS at the loudest, \(peak) dBFS on average"
            if averageSpeechLevelDB.isFinite {
                line += ", and speaks at \(String(format: "%.1f", averageSpeechLevelDB)) dBFS on average"
            }
            line += ", over \(levelRenders) renders (\(rendersBelowFullVolume) below full volume)."
            lines.append(line)
            if lastMixerChannels > 0 {
                let channels = lastRenderChannels == 1 ? "Mono" : "\(lastRenderChannels)-channel"
                lines.append("\(channels) \(Int(lastRenderSampleRate)) Hz speech into a \(lastMixerChannels)-channel mixer.")
            }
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
        if rendersWithoutEndMarker > 0 {
            lines.append("In \(rendersWithoutEndMarker) renders the voice said it had finished with no end marker in; that ended them.")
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

    /// Folds one render's statistics into the running figures.
    func record(_ outcome: TrimmedUtterancePlayer.Outcome) {
        // Late buffers arrive after their own render has been reported,
        // so they ride on the next outcome, whatever became of it.
        if outcome.buffersAfterEnd > 0 {
            buffersAfterEnd += outcome.buffersAfterEnd
            rendersWithBuffersAfterEnd += 1
        }
        mismatchedBuffers += outcome.mismatchedBuffers
        if outcome.resumedAfterEnd > 0 {
            rendersResumedAfterEnd += 1
            resumeCount += outcome.resumedAfterEnd
            resumeGapTotal += outcome.resumeGapTotal
            longestResumeGap = max(longestResumeGap, outcome.longestResumeGap)
        }
        if outcome.endedByBackup {
            rendersEndedByBackup += 1
        }
        if outcome.endedWithoutMarker {
            rendersWithoutEndMarker += 1
        }
        if let finish = outcome.previousVoiceFinish {
            voiceFinishMeasured += 1
            if let delay = finish.afterLastAudio {
                voiceFinishSeen += 1
                if finish.audioAfterFinish {
                    voiceFinishBeforeAudio += 1
                } else {
                    voiceFinishDelayTotal += delay
                    longestVoiceFinishDelay = max(longestVoiceFinishDelay, delay)
                }
            }
        }
        if outcome.reconnectedWhilePlaying {
            reconnectsWhilePlaying += 1
        }
        if outcome.overlapped {
            overlappedRenders += 1
            if outcome.retried || outcome.failure != nil {
                overlappedRendersInTrouble += 1
            }
        }
        if outcome.timedOut {
            trimTimeouts += 1
            lastTimeoutIdleSeconds = outcome.idleSeconds
            lastTimeoutCharacters = outcome.characterCount
            return
        }
        if outcome.failure != nil {
            trimEmptyRenders += 1
            return
        }
        successfulRenders += 1
        totalRenderSeconds += outcome.renderSeconds
        averageRenderSeconds = totalRenderSeconds / Double(successfulRenders)
        if outcome.renderSeconds > slowestRenderSeconds {
            slowestRenderSeconds = outcome.renderSeconds
            slowestRenderCharacters = outcome.characterCount
        }
        recordLevel(outcome)
        if outcome.characterCount >= audioRatioMinimumCharacters {
            totalAudioSeconds += outcome.originalSeconds
            totalAudioCharacters += outcome.characterCount
            averageAudioPerCharacter = totalAudioSeconds / Double(totalAudioCharacters)
            let ratio = outcome.originalSeconds / Double(outcome.characterCount)
            if ratio < thinnestAudioPerCharacter ?? .infinity {
                thinnestAudioPerCharacter = ratio
                thinnestAudioCharacters = outcome.characterCount
                thinnestAudioSeconds = outcome.originalSeconds
            }
        }
    }

    private func recordLevel(_ outcome: TrimmedUtterancePlayer.Outcome) {
        let analysis = outcome.analysis
        guard analysis.peakDB.isFinite else { return }
        levelRenders += 1
        if outcome.volume < 0.995 {
            rendersBelowFullVolume += 1
        }
        loudestPeakDB = max(loudestPeakDB, analysis.peakDB)
        peakDBTotal += analysis.peakDB
        averagePeakDB = peakDBTotal / Double(levelRenders)
        if analysis.speechLevelDB.isFinite {
            speechLevelRenders += 1
            speechLevelDBTotal += analysis.speechLevelDB
            averageSpeechLevelDB = speechLevelDBTotal / Double(speechLevelRenders)
        }
        lastRenderChannels = outcome.channels
        lastRenderSampleRate = outcome.sampleRate
        if outcome.mixerChannels > 0 {
            lastMixerChannels = outcome.mixerChannels
        }
    }
}
