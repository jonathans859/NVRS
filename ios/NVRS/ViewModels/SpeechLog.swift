import Foundation

/// One mirrored line. Carries an identity so the list keeps its place
/// while new speech arrives at the top.
struct SpokenLine: Identifiable {
    let id = UUID()
    let text: String
}

/// Everything mirrored so far, newest first, capped at the user's limit.
/// Its own object for the same reason as `MirrorDiagnostics`: it changes
/// with every utterance, and only the speech log sheet needs to hear it.
@MainActor
final class SpeechLog: ObservableObject {
    @Published private(set) var lines: [SpokenLine] = []

    func append(_ text: String, limit: Int) {
        lines.insert(SpokenLine(text: text), at: 0)
        trim(to: limit)
    }

    /// Also runs when the limit setting changes, so lowering it takes
    /// effect on what is already on screen.
    func trim(to limit: Int) {
        let limit = max(1, limit)
        if lines.count > limit {
            lines.removeLast(lines.count - limit)
        }
    }
}
