import Foundation
import MemtermRemoteApp
import MemtermRemoteKit
import Security

/// Where paired Macs live on the phone: one Keychain item per host, keyed by
/// `hostId`, value the JSON-encoded `PairedHost`.
///
/// Built by the iOS app target only, so `swift test` never exercises it:
/// its proof is the app building and running, plus the device checklist.
///
/// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and never synchronizable —
/// the same choice `SecureEnclaveIdentity` makes and for a related reason:
/// a paired host's public key is what every handshake verifies against (see
/// `PairedHost`'s doc comment), so it must not silently reappear on another
/// one of the person's devices via iCloud Keychain, paired with a Mac that
/// device never went through the QR flow for.
public final class KeychainHostStore: PairedHostStoring {
    private static let service = "com.memterm.remote.hosts"

    public init() {}

    public func load() -> [PairedHost] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let rows = items as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let id = row[kSecAttrAccount as String] as? String,
                  let data = try? DeviceKeychain.read(service: Self.service, account: id) else { return nil }
            return try? JSONDecoder().decode(PairedHost.self, from: data)
        }
    }

    public func add(_ host: PairedHost) throws {
        try DeviceKeychain.save(JSONEncoder().encode(host), service: Self.service, account: host.id)
    }

    public func remove(id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id,
        ]
        SecItemDelete(query as CFDictionary)
    }
}


enum DeviceKeychain {
    struct Failure: Error { let status: OSStatus }

    static func read(service: String, account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
        return data
    }

    static func save(_ data: Data, service: String, account: String) throws {
        let key: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        var insert = key
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(insert as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
