import Foundation
import Security
import Network

/// The only shared persistent item is a random connection capability. No
/// subtitle or audio bytes enter the keychain, pasteboard or shared files.
struct LocalCaptionAccess: Codable {
    let port: UInt16
    let secret: Data

    private static var query: [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "LiveSubAccessGroup") as? String,
              !group.isEmpty, !group.contains("$") else { return nil }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.livesub.local.caption-access",
                kSecAttrAccount as String: "current", kSecAttrAccessGroup as String: group,
                kSecAttrSynchronizable as String: false]
    }

    static func remove() {
        if let query { SecItemDelete(query as CFDictionary) }
    }

    func install() -> Bool {
        guard var query = Self.query, let value = try? JSONEncoder().encode(self) else { return false }
        Self.remove()
        query[kSecValueData as String] = value
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> Self? {
        guard var query else { return nil }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let ticket = try? JSONDecoder().decode(Self.self, from: data),
              ticket.port != 0, ticket.secret.count == 32 else { return nil }
        return ticket
    }
}

/// Single-use binary client for the native extension. The token never reaches JS.
final class CaptionQuery {
    private let connection: NWConnection
    private let secret: Data
    private var result: (([String:Any]?) -> Void)?
    private let queue = DispatchQueue(label: "LiveSub.caption.query")

    init?(_ ticket: LocalCaptionAccess) {
        guard let port = NWEndpoint.Port(rawValue: ticket.port), ticket.secret.count == 32 else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        connection = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
        secret = ticket.secret
    }

    func request(_ action: @escaping ([String:Any]?) -> Void) {
        result = action
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.send()
            case .failed, .cancelled: self.finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now()+1) { self.finish(nil) }
    }

    private func send() {
        connection.send(content: secret, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { self?.finish(nil); return }
            self.connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { [weak self] data,_,_,_ in
                guard let self, let data, data.count == 2 else { self?.finish(nil); return }
                let n = data.reduce(0) { ($0 << 8) + Int($1) }
                guard (2...8192).contains(n) else { self.finish(nil); return }
                self.connection.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] bytes,_,_,_ in
                    guard let bytes, bytes.count == n,
                          let payload = try? JSONSerialization.jsonObject(with: bytes) as? [String:Any],
                          payload["active"] as? Bool == true else { self?.finish(nil); return }
                    self?.finish(payload)
                }
            }
        })
    }

    private func finish(_ value: [String:Any]?) {
        guard let action = result else { return }
        result = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        action(value)
    }
}
