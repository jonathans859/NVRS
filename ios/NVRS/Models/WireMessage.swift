import Foundation

/// Wire format: see PROTOCOL.md at the repo root. One JSON object per line.

enum SpeechPriorityLevel: String, Decodable {
    case normal
    case next
    case now
}

struct SpeechEnvelope: Decodable {
    let seq: Int
    let priority: SpeechPriorityLevel
    let ts: Double
    let items: [WireItem]

    /// Plain text of the envelope, for the speech log.
    var plainText: String {
        var parts: [String] = []
        for item in items {
            switch item {
            case .text(let value):
                parts.append(value)
            case .phoneme(_, let fallback):
                if let fallback { parts.append(fallback) }
            default:
                break
            }
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct SynthConfig: Decodable {
    let synth: String
    let voice: String?
    let voiceName: String?
    let lang: String?
    let rate: Int?
    let pitch: Int?
    let volume: Int?
}

enum WireItem: Decodable {
    case text(String)
    case pitch(offset: Int, multiplier: Double?)
    case rate(offset: Int, multiplier: Double?)
    case volume(offset: Int, multiplier: Double?)
    case lang(String?)
    case characterMode(Bool)
    case pause(ms: Int)
    case phoneme(ipa: String, fallback: String?)
    case index(Int)
    case endUtterance
    case beep(hz: Double, ms: Double, left: Double, right: Double)
    /// Forward compatibility: unknown item types are ignored, not fatal.
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type, value, offset, multiplier, lang, on, ms, ipa, text, index, hz, left, right
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "text":
            self = .text(try c.decode(String.self, forKey: .value))
        case "pitch":
            self = .pitch(
                offset: try c.decodeIfPresent(Int.self, forKey: .offset) ?? 0,
                multiplier: try c.decodeIfPresent(Double.self, forKey: .multiplier)
            )
        case "rate":
            self = .rate(
                offset: try c.decodeIfPresent(Int.self, forKey: .offset) ?? 0,
                multiplier: try c.decodeIfPresent(Double.self, forKey: .multiplier)
            )
        case "volume":
            self = .volume(
                offset: try c.decodeIfPresent(Int.self, forKey: .offset) ?? 0,
                multiplier: try c.decodeIfPresent(Double.self, forKey: .multiplier)
            )
        case "lang":
            self = .lang(try c.decodeIfPresent(String.self, forKey: .lang))
        case "characterMode":
            self = .characterMode(try c.decodeIfPresent(Bool.self, forKey: .on) ?? false)
        case "break":
            self = .pause(ms: try c.decodeIfPresent(Int.self, forKey: .ms) ?? 0)
        case "phoneme":
            self = .phoneme(
                ipa: try c.decodeIfPresent(String.self, forKey: .ipa) ?? "",
                fallback: try c.decodeIfPresent(String.self, forKey: .text)
            )
        case "index":
            self = .index(try c.decodeIfPresent(Int.self, forKey: .index) ?? 0)
        case "endUtterance":
            self = .endUtterance
        case "beep":
            self = .beep(
                hz: try c.decodeIfPresent(Double.self, forKey: .hz) ?? 440,
                ms: try c.decodeIfPresent(Double.self, forKey: .ms) ?? 40,
                left: try c.decodeIfPresent(Double.self, forKey: .left) ?? 50,
                right: try c.decodeIfPresent(Double.self, forKey: .right) ?? 50
            )
        default:
            self = .unknown
        }
    }
}

/// The wire contract, versioned independently of either half's marketing
/// version. The add-on ships its own version and the app ships its own; what has
/// to agree is this number.
///
/// Bumped ONLY for breaking changes -- a removed or redefined field, or a change
/// to the framing. Additive changes (a new field, a new control message "type")
/// must NOT bump it, because both ends ignore what they do not recognise, and
/// that rule is what keeps this number stable enough to be worth checking.
enum WireProtocol {
    static let version = 1
    /// Oldest add-on protocol this app still speaks.
    static let minimum = 1
    /// How we answer the add-on's challenge: hex HMAC-SHA256 over the nonce,
    /// keyed with the shared secret.
    static let authScheme = "hmac-sha256"
}

enum ServerMessage {
    case speech(SpeechEnvelope)
    case cancel
    case synthConfig(SynthConfig)
    /// Whether the PC's own speakers are currently muted by the add-on,
    /// and whether the user has allowed that at all on the PC side.
    /// Sent at connect and on every change, so the app never guesses.
    case pcMute(muted: Bool, allowed: Bool)
    /// A standalone beep (progress bars, add-on sounds) outside any
    /// speech sequence; played immediately, not queued behind speech.
    case beep(hz: Double, ms: Double, left: Double, right: Double)
    /// A named earcon (browseMode, focusMode, error, …); the app plays
    /// its bundled copy if it has one.
    case wave(name: String)
    /// NVDA's shift-key pause/resume. It reaches the PC's synth driver
    /// rather than the speech sequence, so it travels as its own message.
    case pause(Bool)
    /// Sent by the add-on immediately after a successful handshake, before any
    /// speech. An add-on that predates protocol versioning sends nothing here --
    /// absence therefore means protocol 1, and must never be treated as a fault.
    case hello(protocol: Int, minProtocol: Int, server: String?)
    /// The add-on's opening line, before we have said anything: a fresh random
    /// nonce to answer instead of sending the secret itself. A nil `scheme`
    /// means the only scheme there was when the field was added. An add-on
    /// that predates the challenge sends none, and the app then refuses to
    /// connect rather than send the secret in the clear.
    case challenge(nonce: String, scheme: String?)
    /// The add-on refusing us, with a reason, before it closes the socket. A
    /// silent close would be indistinguishable from a wrong shared secret, a
    /// firewall, or Tailscale being down.
    case error(code: String, message: String)
    /// The add-on's answer to our ping; see `LinkHeartbeat`.
    case pong
    case unknown
}

/// The only thing the app sends after the handshake.
enum ClientMessage {
    /// `muted: nil` asks the PC to toggle whatever it has right now.
    case setPCMute(Bool?)
    /// "Still here, and what you sent arrived." See `LinkHeartbeat`.
    case ping

    var jsonObject: [String: Any] {
        switch self {
        case .setPCMute(let muted):
            var object: [String: Any] = ["type": "setPCMute"]
            if let muted { object["muted"] = muted }
            return object
        case .ping:
            return ["type": "ping"]
        }
    }
}

private struct WaveMessage: Decodable {
    let name: String?
}

private struct PauseMessage: Decodable {
    let paused: Bool?
}

private struct PCMuteMessage: Decodable {
    let muted: Bool?
    let allowed: Bool?
}

private struct BeepMessage: Decodable {
    let hz: Double?
    let ms: Double?
    let left: Double?
    let right: Double?
}

private struct HelloMessage: Decodable {
    let protocolVersion: Int?
    let minProtocol: Int?
    let server: String?

    private enum CodingKeys: String, CodingKey {
        // "protocol" is a Swift keyword in this position; map it explicitly
        // rather than back-ticking it everywhere it is used.
        case protocolVersion = "protocol"
        case minProtocol
        case server
    }
}

private struct ChallengeMessage: Decodable {
    let nonce: String?
    let scheme: String?
}

private struct ErrorMessage: Decodable {
    let code: String?
    let message: String?
}

enum WireParser {
    private struct Probe: Decodable {
        let type: String?
    }

    private static let decoder = JSONDecoder()

    /// Parses one NDJSON line. Envelopes have no top-level "type";
    /// control messages do.
    static func parse(_ data: Data) -> ServerMessage? {
        guard let probe = try? decoder.decode(Probe.self, from: data) else { return nil }
        switch probe.type {
        case nil:
            return (try? decoder.decode(SpeechEnvelope.self, from: data)).map { .speech($0) }
        case "cancel":
            return .cancel
        case "pong":
            return .pong
        case "synthConfig":
            return (try? decoder.decode(SynthConfig.self, from: data)).map { .synthConfig($0) }
        case "beep":
            return (try? decoder.decode(BeepMessage.self, from: data)).map {
                .beep(hz: $0.hz ?? 440, ms: $0.ms ?? 40, left: $0.left ?? 50, right: $0.right ?? 50)
            }
        case "wave":
            guard let name = (try? decoder.decode(WaveMessage.self, from: data))?.name else {
                return .unknown
            }
            return .wave(name: name)
        case "pause":
            return .pause((try? decoder.decode(PauseMessage.self, from: data))?.paused ?? true)
        case "hello":
            guard let hello = try? decoder.decode(HelloMessage.self, from: data) else { return .unknown }
            return .hello(
                protocol: hello.protocolVersion ?? 1,
                minProtocol: hello.minProtocol ?? hello.protocolVersion ?? 1,
                server: hello.server
            )
        case "challenge":
            guard let challenge = try? decoder.decode(ChallengeMessage.self, from: data),
                  let nonce = challenge.nonce
            else {
                return .unknown
            }
            // The scheme goes up unchecked: one we cannot compute has to end
            // the handshake, and that is the transport's decision to make.
            return .challenge(nonce: nonce, scheme: challenge.scheme)
        case "error":
            guard let err = try? decoder.decode(ErrorMessage.self, from: data) else { return .unknown }
            return .error(code: err.code ?? "unknown", message: err.message ?? "")
        case "pcMute":
            return (try? decoder.decode(PCMuteMessage.self, from: data)).map {
                .pcMute(muted: $0.muted ?? false, allowed: $0.allowed ?? false)
            }
        default:
            return .unknown
        }
    }
}
