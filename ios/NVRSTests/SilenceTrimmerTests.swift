import AVFoundation
import XCTest
@testable import NVRS

final class SilenceTrimmerTests: XCTestCase {
    private let sampleRate = 16_000.0

    /// Tone, silence, tone: one interior pause and nothing at either end.
    private func speechWithPause(tone: Double = 0.2, gap: Double = 0.2) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let toneFrames = Int(tone * sampleRate)
        let gapFrames = Int(gap * sampleRate)
        let total = toneFrames * 2 + gapFrames
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))!
        buffer.frameLength = AVAudioFrameCount(total)
        let samples = buffer.floatChannelData![0]
        for frame in 0..<total {
            let inGap = frame >= toneFrames && frame < toneFrames + gapFrames
            samples[frame] = inGap ? 0 : Float(0.5 * sin(2 * .pi * 440 * Double(frame) / sampleRate))
        }
        return buffer
    }

    private func seconds(_ buffer: AVAudioPCMBuffer) -> Double {
        Double(buffer.frameLength) / sampleRate
    }

    func testFindsTheInteriorPause() {
        let analysis = SilenceTrimmer().analyze(speechWithPause())
        XCTAssertEqual(analysis.totalSeconds, 0.6, accuracy: 0.001)
        XCTAssertEqual(analysis.pauses.count, 1)
        XCTAssertEqual(analysis.interiorSeconds, 0.2, accuracy: 0.01)
        XCTAssertEqual(analysis.leadingSeconds, 0)
        XCTAssertEqual(analysis.trailingSeconds, 0)
    }

    /// A 0.5 sine peaks at -6 dBFS and has an RMS of -9 dBFS. The level
    /// must come from the tone alone: counting the pause would drag it down.
    func testMeasuresPeakAndSpeechLevelWithoutThePause() {
        let analysis = SilenceTrimmer().analyze(speechWithPause())
        XCTAssertEqual(analysis.peakDB, -6.02, accuracy: 0.1)
        XCTAssertEqual(analysis.speechLevelDB, -9.03, accuracy: 0.1)
    }

    func testAllModeShortensThePauseByTheFactor() {
        let trimmed = SilenceTrimmer().trimmed(speechWithPause(), mode: .all, factor: 0.5)
        // 0.4 s of tone survives whole; the 0.2 s pause keeps half.
        XCTAssertEqual(seconds(trimmed), 0.5, accuracy: 0.01)
    }

    func testFloorKeepsShortPausesAudible() {
        let trimmer = SilenceTrimmer()
        let trimmed = trimmer.trimmed(speechWithPause(), mode: .all, factor: 0)
        XCTAssertEqual(seconds(trimmed), 0.4 + trimmer.floorSeconds, accuracy: 0.01)
    }

    func testEndsModeLeavesInteriorPausesAlone() {
        let source = speechWithPause()
        let trimmed = SilenceTrimmer().trimmed(source, mode: .ends, factor: 0.3)
        XCTAssertEqual(trimmed.frameLength, source.frameLength)
    }

    func testOffReturnsTheSameBuffer() {
        let source = speechWithPause()
        XCTAssertTrue(SilenceTrimmer().trimmed(source, mode: .off, factor: 0.3) === source)
    }
}
