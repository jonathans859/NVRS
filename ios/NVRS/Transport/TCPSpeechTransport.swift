import CryptoKit
import Foundation
import Network

/// Direct TCP connection to the NVDA add-on's listener on the tailnet,
/// speaking NDJSON. Auto-reconnects with exponential backoff until `stop()`,
/// and rebuilds a connection that has been waiting for a route too long.
final class TCPSpeechTransport: SpeechTransport {
    var onEvent: ((TransportEvent) -> Void)?

    private let host: String
    private let port: UInt16
    private let secret: String
    private let queue = DispatchQueue(label: "com.jonathan859.nvrs.transport")
    private var connection: NWConnection?
    private var buffer = Data()
    private var stopped = true
    private var attempt = 0
    private var bytesReceived = 0
    private var linesParsed = 0
    private var decodeFailures = 0
    /// Whether the challenge has been answered. Guards against answering twice,
    /// and tells the challenge timeout that it has nothing left to do.
    private var authSent = false
    /// The add-on accepted us: its hello arrived. Only from here on is the
    /// connection "connected". TCP being up proves nothing about the secret,
    /// and the add-on closes silently on a wrong one.
    private var authenticated = false
    /// The add-on's stated reason for refusing us, which it sends just before
    /// it closes. Retrying would get the same answer.
    private var refusal: String?
    private var heartbeat = LinkHeartbeat()
    private var heartbeatTimer: DispatchSourceTimer?

    /// How long to wait for the add-on's challenge. It sends one before reading
    /// anything, so on a healthy link this never elapses. When it does, the
    /// peer is an add-on too old to challenge, or not NVRS at all, and we give
    /// up. We do not fall back to sending the secret in the clear: on a
    /// foreign network the "PC" at that address could be anyone.
    private static let challengeTimeoutSeconds = 5.0

    /// How long a connection may sit in `.waiting` before it is replaced by a
    /// fresh one. Network.framework only retries a waiting connection when it
    /// sees the path change, and over Tailscale the tunnel interface stays up
    /// while the mobile signal drops and returns underneath it -- so a
    /// connection started in a dead spot can wait long after the signal is back.
    private static let waitingRebuildSeconds = 10.0

    /// Ceiling for the gap between automatic retries. Kept short: on a moving
    /// phone the network comes back at any moment, and a retry is cheap.
    private static let maxReconnectDelay = 15.0

    init(host: String, port: UInt16, secret: String) {
        self.host = host
        self.port = port
        self.secret = secret
    }

    func start() {
        queue.async {
            self.stopped = false
            self.attempt = 0
            self.openConnection()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.stopHeartbeat()
            self.connection?.cancel()
            self.connection = nil
            self.emit(.stateChanged(.idle))
        }
    }

    func send(_ message: ClientMessage) {
        queue.async {
            guard let conn = self.connection, case .ready = conn.state else { return }
            self.sendLine(message.jsonObject, on: conn)
        }
    }

    // MARK: - Connection lifecycle (all on `queue`)

    private func emit(_ event: TransportEvent) {
        onEvent?(event)
    }

    private func openConnection() {
        guard !stopped else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            emit(.stateChanged(.disconnected("Invalid port")))
            return
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 10
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        // Left at the system defaults, a link that silently stops carrying
        // packets (a tunnel, a dead spot) takes around ten minutes to be
        // declared dead. This makes it about half a minute.
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3
        // Same, for when our own data is queued and never acknowledged.
        tcpOptions.connectionDropTime = 10
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn
        buffer.removeAll()
        authSent = false
        authenticated = false
        refusal = nil
        stopHeartbeat()
        emit(.stateChanged(.connecting))
        conn.stateUpdateHandler = { [weak self] state in
            self?.handleState(state, of: conn)
        }
        conn.start(queue: queue)
    }

    private func handleState(_ state: NWConnection.State, of conn: NWConnection) {
        guard conn === connection else { return }
        switch state {
        case .ready:
            // Still "connecting" until the hello: see `authenticated`. The
            // backoff is reset there too, so a wrong secret backs off
            // instead of reconnecting every two seconds.
            //
            // Listen first: the add-on speaks before we do now, and its
            // challenge decides which handshake we send.
            receiveLoop(on: conn)
            queue.asyncAfter(deadline: .now() + Self.challengeTimeoutSeconds) { [weak self] in
                guard let self, conn === self.connection, !self.authSent else { return }
                self.refuse(
                    String(localized: "The PC did not ask for the shared secret, so it was not sent. Update the NVRS add-on on the PC."),
                    on: conn
                )
            }
        case .waiting(let error):
            // No route yet (e.g. Tailscale down). Network.framework retries
            // by itself when it sees connectivity change; if it hasn't got
            // anywhere after a while, start over on a fresh connection.
            emit(.stateChanged(.waiting(error.localizedDescription)))
            queue.asyncAfter(deadline: .now() + Self.waitingRebuildSeconds) { [weak self] in
                guard let self, !self.stopped, conn === self.connection,
                      case .waiting = conn.state else { return }
                // Replace first, so the cancelled connection's trailing
                // state updates no longer match and are dropped.
                self.openConnection()
                conn.cancel()
            }
        case .failed(let error):
            connection = nil
            emit(.stateChanged(.disconnected(error.localizedDescription)))
            scheduleReconnect()
        case .cancelled:
            if !stopped {
                // Cancelled by us after a server-side close; reconnect.
                connection = nil
                scheduleReconnect()
            }
        default:
            break
        }
    }

    // MARK: - Heartbeat (on `queue`)

    /// A phone that loses its signal gets no error for half a minute, and an
    /// add-on in that state looks exactly like NVDA having nothing to say.
    private func startHeartbeat(on conn: NWConnection) {
        ping(on: conn)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + LinkHeartbeat.tick,
            repeating: LinkHeartbeat.tick,
            leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
            guard let self, conn === self.connection else { return }
            switch self.heartbeat.check(at: ProcessInfo.processInfo.systemUptime) {
            case .fine:
                break
            case .ping:
                self.ping(on: conn)
            case .dead:
                self.emit(.stateChanged(.disconnected(String(localized: "The PC stopped answering"))))
                // Replace first, as in `.waiting`. No backoff: this was a
                // working connection a moment ago.
                self.openConnection()
                conn.cancel()
            }
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        heartbeat = LinkHeartbeat()
    }

    private func ping(on conn: NWConnection) {
        heartbeat.pingSent(at: ProcessInfo.processInfo.systemUptime)
        sendLine(ClientMessage.ping.jsonObject, on: conn)
    }

    private func scheduleReconnect() {
        guard !stopped else { return }
        attempt += 1
        let delay = min(Self.maxReconnectDelay, pow(2.0, Double(min(attempt, 6)))) + Double.random(in: 0...1)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.connection == nil else { return }
            self.openConnection()
        }
    }

    /// Answer the add-on's challenge, so the secret itself never leaves the
    /// phone. `authScheme` is what tells the add-on which of the two this is.
    private func sendChallengeResponse(nonce: String, on conn: NWConnection) {
        guard !authSent else { return }
        authSent = true
        sendLine([
            "auth": Self.authResponse(secret: secret, nonce: nonce),
            "authScheme": WireProtocol.authScheme,
            "protocol": WireProtocol.version,
            "minProtocol": WireProtocol.minimum,
            "client": "NVRS app",
        ], on: conn)
    }

    /// Stops for good on a failure that a retry would only repeat, and says
    /// why. The transport stays stopped until the view model builds a new one.
    private func refuse(_ reason: String, on conn: NWConnection) {
        stopped = true
        stopHeartbeat()
        connection = nil
        conn.cancel()
        emit(.stateChanged(.refused(reason)))
    }

    /// Lowercase hex HMAC-SHA256 over the nonce's own characters, keyed with the
    /// secret. Hashing the nonce as sent rather than its decoded bytes keeps the
    /// two ends from having to agree on a hex-decoding step -- a classic way for
    /// peers to quietly derive different keys.
    static func authResponse(secret: String, nonce: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    /// One NDJSON line up the same socket the add-on streams down.
    private func sendLine(_ object: [String: Any], on conn: NWConnection) {
        guard var payload = try? JSONSerialization.data(withJSONObject: object) else { return }
        payload.append(UInt8(ascii: "\n"))
        conn.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, conn === self.connection else { return }
            if let data, !data.isEmpty {
                self.bytesReceived += data.count
                self.buffer.append(data)
                self.heartbeat.received()
                self.drainLines(on: conn)
                self.emit(.stats(
                    bytesReceived: self.bytesReceived,
                    linesParsed: self.linesParsed,
                    decodeFailures: self.decodeFailures
                ))
                // A line in there may have ended the handshake for good.
                guard conn === self.connection else { return }
                // Straight away rather than from the timer, which the system
                // may delay while the app is in the background.
                if self.heartbeat.owesConfirmation {
                    self.ping(on: conn)
                }
            }
            if isComplete || error != nil {
                if let refusal = self.refusal {
                    // The add-on said why before closing: a version mismatch,
                    // which no retry will fix.
                    self.refuse(refusal, on: conn)
                    return
                }
                // Server closed (bad auth, NVDA exiting) or the link died.
                self.emit(.stateChanged(.disconnected(self.closeReason(error))))
                conn.cancel()
            } else {
                self.receiveLoop(on: conn)
            }
        }
    }

    /// Why the connection ended, in words that point at the likely fix. The
    /// add-on closes without a word on a wrong secret, so a close straight
    /// after our answer and before its hello almost always means that.
    private func closeReason(_ error: NWError?) -> String {
        if let error {
            return error.localizedDescription
        }
        if authSent, !authenticated {
            return String(localized: "The PC closed the connection after checking the shared secret. Check that it matches the one in NVDA's NVRS settings")
        }
        return String(localized: "Connection closed by PC")
    }

    private func drainLines(on conn: NWConnection) {
        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            guard !lineData.isEmpty else { continue }
            linesParsed += 1
            if let message = WireParser.parse(lineData) {
                if case .challenge(let nonce, let scheme) = message {
                    // Handshake business, not something the UI has any use for.
                    guard scheme == nil || scheme == WireProtocol.authScheme else {
                        refuse(
                            String(localized: "The PC asked for a kind of sign-in this app does not know. Update the app."),
                            on: conn
                        )
                        return
                    }
                    sendChallengeResponse(nonce: nonce, on: conn)
                    continue
                }
                if case .pong = message {
                    heartbeat.pongReceived()
                    continue
                }
                heartbeat.messageReceived()
                switch message {
                case .hello where !authenticated:
                    // The add-on sends its hello only after accepting the
                    // secret, and every add-on that challenges sends one.
                    authenticated = true
                    attempt = 0
                    emit(.stateChanged(.connected))
                    startHeartbeat(on: conn)
                case .error(_, let text):
                    refusal = text.isEmpty ? String(localized: "The PC refused the connection.") : text
                default:
                    break
                }
                emit(.message(message))
            } else {
                decodeFailures += 1
            }
        }
    }
}
