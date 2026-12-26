import Foundation
import Network
import Security
import DJukeboxCommon
#if os(iOS)
import UIKit
#endif

// Which server a token belongs to. The server has no stable identity of its own
// yet, so this is its Bonjour service name, or for a typed-in address its origin.
public struct ServerID: Hashable, Sendable {
    let account: String

    static func bonjour(_ name: String) -> ServerID { ServerID(account: "bonjour:\(name)") }

    static func address(_ urlString: String) -> ServerID {
        guard let components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased()
        else { return ServerID(account: "address:\(urlString)") }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        return ServerID(account: "address:\(scheme)://\(host):\(port)")
    }

    // nil unless the endpoint is a Bonjour service
    init?(endpoint: NWEndpoint) {
        guard case .service(let name, _, _, _) = endpoint else { return nil }
        self = .bonjour(name)
    }

    private init(account: String) { self.account = account }
}

// Somewhere secret to keep strings, one per account.
protocol TokenStorage: Sendable {
    func token(account: String) -> String?
    // false if it couldn't be stored
    @discardableResult func setToken(_ token: String, account: String) -> Bool
    func removeToken(account: String)
}

// Generic passwords that stay on this device and can be read once it has been
// unlocked after a boot, so a launch with a locked phone still finds them.
// (The macOS login keychain ignores the accessibility attribute.)
struct KeychainTokenStorage: TokenStorage {
    private let service = "DJukebox.pairing"

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func token(account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound { Log.e("could not read pairing token: \(status)") }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func setToken(_ token: String, account: String) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query(account).merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        if status != errSecSuccess { Log.e("could not save pairing token: \(status)") }
        return status == errSecSuccess
    }

    func removeToken(account: String) {
        let status = SecItemDelete(query(account) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Log.e("could not remove pairing token: \(status)")
        }
    }
}

// This device's bearer tokens, one per server that issued one.
public struct PairingStore: Sendable {
    // the token from the old Pairing.json, which didn't say who issued it
    static let unclaimedAccount = "unclaimed"

    private struct LegacyFile: Codable { let token: String }

    private let storage: any TokenStorage

    // legacyFile is the old Pairing.json; it is moved into storage and deleted
    init(storage: any TokenStorage, legacyFile: URL?) {
        self.storage = storage
        if let legacyFile { migrate(legacyFile) }
    }

    /// The token this server issued, or nil if unpaired with it. A migrated
    /// token goes to the first server asked about, and to no other.
    func token(for server: ServerID) -> String? {
        if let token = storage.token(account: server.account) { return token }
        guard let token = storage.token(account: Self.unclaimedAccount),
              storage.setToken(token, account: server.account)
        else { return nil }
        storage.removeToken(account: Self.unclaimedAccount)
        return token
    }

    func save(_ token: String, for server: ServerID) {
        storage.setToken(token, account: server.account)
    }

    // The file stays for another try if it can't be read or its token stored.
    private func migrate(_ file: URL) {
        guard let data = try? Data(contentsOf: file) else { return }
        if let legacy = try? JSONDecoder().decode(LegacyFile.self, from: data),
           !storage.setToken(legacy.token, account: Self.unclaimedAccount)
        {
            return
        }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            Log.e("could not remove \(file.path): \(error)")
        }
    }

    /// A friendly default name for this device, shown in the pair request.
    @MainActor
    public static var defaultDeviceName: String {
#if os(iOS)
        return UIDevice.current.name
#else
        return Host.current().localizedName ?? "Mac"
#endif
    }
}
