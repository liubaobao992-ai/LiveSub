import Foundation
import Network
import Security

/// Binds only after the user chooses Safari mode and authorizes capture.
/// The extension may pull the current pair, never a history or incoming audio.
@MainActor final class SafariCaptions {
    private var listener: NWListener?
    private var connections: [ObjectIdentifier:NWConnection] = [:]
    private var ticket: LocalCaptionAccess?
    private var identifier = ""
    private var first = "", second = ""
    private var revision = 0, revisionStarted = 0.0
    private var scale = 1.0
    private var style = CaptionStyle.standard
    private var lastSuccessfulReply: Double?
    private var published = false
    var onFirstRead: (() -> Void)?
    var onFailure: (() -> Void)?

    /// A successful local send confirms bridge activity, not webpage rendering.
    func isRecentlyConnected(at now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let lastSuccessfulReply else { return false }
        return (0..<3).contains(now - lastSuccessfulReply)
    }

    func start() throws {
        stop()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        params.requiredInterfaceType = .loopback
        let server = try NWListener(using: params)
        listener = server
        identifier = UUID().uuidString
        server.stateUpdateHandler = { [weak self, weak server] state in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    var bytes = [UInt8](repeating: 0, count: 32)
                    guard let port = server.port, SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
                        self.failed(); return
                    }
                    let ticket = LocalCaptionAccess(port: port.rawValue, secret: Data(bytes))
                    #if CAPTION_TEST
                    self.testTicket = ticket
                    #else
                    guard ticket.install() else { self.failed(); return }
                    self.published = true
                    #endif
                    self.ticket = ticket
                case .failed: self.failed()
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] peer in
            MainActor.assumeIsolated {
                guard let self, let server, self.listener === server, self.connections.count < 6,
                      case .hostPort(.ipv4(let ip), _) = peer.endpoint, ip.rawValue == IPv4Address.loopback.rawValue
                else { peer.cancel(); return }
                self.accept(peer)
            }
        }
        server.start(queue: .main)
    }

    #if CAPTION_TEST
    private(set) var testTicket: LocalCaptionAccess?
    var testReply: [String: Any] { currentReply() }
    #endif

    func show(_ primary: String, _ secondary: String?, scale: Double, captionID: Int = 0, style: CaptionStyle = .standard,
              receivedAt: Double? = nil) {
        let line = String(primary.suffix(256))
        let source = String((secondary ?? "").suffix(256))
        // A new utterance may repeat exactly the same text. Periodic UI refreshes
        // and style changes must not make an old caption appear newly spoken.
        guard captionID == 0 || captionID >= revision else { return }
        let changed = !line.isEmpty && (line != first || source != second)
        if captionID > revision || (captionID == 0 && changed) {
            revision = captionID > 0 ? captionID : revision + 1
            revisionStarted = receivedAt ?? ProcessInfo.processInfo.systemUptime
        }
        first = line
        second = source
        self.scale = scale
        self.style = style
    }

    private func currentReply() -> [String: Any] {
        let elapsed = revision == 0 ? 0 : max(0, ProcessInfo.processInfo.systemUptime - revisionStarted)
        return ["active":true, "session":identifier, "primary":first, "secondary":second,
                "scale":scale, "style":style.rawValue, "captionID":revision, "captionAgeMS":Int(elapsed * 1000)]
    }

    private func failed() {
        stop()
        onFailure?()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for peer in connections.values { peer.cancel() }
        connections.removeAll()
        ticket = nil
        identifier = ""; first = ""; second = ""; lastSuccessfulReply = nil
        revision = 0; revisionStarted = 0; scale = 1; style = .standard
        if published { LocalCaptionAccess.remove(); published = false }
        #if CAPTION_TEST
        testTicket = nil
        #endif
    }

    private func discard(_ peer: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(peer))
        peer.cancel()
    }

    private func accept(_ peer: NWConnection) {
        connections[ObjectIdentifier(peer)] = peer
        peer.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now()+1) { [weak self, weak peer] in
            if let peer { self?.discard(peer) }
        }
        peer.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self, weak peer] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self, let peer else { return }
                guard self.connections[ObjectIdentifier(peer)] === peer,
                      let secret = self.ticket?.secret, let data, data == secret else { self.discard(peer); return }
                let response = self.currentReply()
                guard let body = try? JSONSerialization.data(withJSONObject: response), body.count <= 8192
                else { self.discard(peer); return }
                var frame = Data([UInt8(body.count >> 8), UInt8(body.count & 255)])
                frame.append(body)
                peer.send(content: frame, completion: .contentProcessed { [weak self, weak peer] error in
                    MainActor.assumeIsolated {
                        // A timed-out peer or a previous session must not renew the heartbeat.
                        guard let self, let peer, self.connections[ObjectIdentifier(peer)] === peer else { return }
                        self.discard(peer)
                        guard error == nil else { return }
                        let firstRead = self.lastSuccessfulReply == nil
                        self.lastSuccessfulReply = ProcessInfo.processInfo.systemUptime
                        if firstRead { self.onFirstRead?() }
                    }
                })
            }
        }
    }
}
