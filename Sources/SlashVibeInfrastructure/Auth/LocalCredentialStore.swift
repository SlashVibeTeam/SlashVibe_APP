import Foundation
import Security
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Keeps the token pair in one Keychain item per backend, under the service Composition names for the copy of the app that runs.
/// Without a service the pair stays in memory.
public final class LocalCredentialStore: @unchecked Sendable {
    let defaults: UserDefaults
    /// nil: the pair stays in memory.
    private let item: (service: String, origin: String)?
    private let keychain: SecKeychain?
    private let lock = NSLock()
    private var transient: AuthTokenPair?

    public convenience init(defaults: UserDefaults, origin: String?, keychainService: String?) {
        self.init(defaults: defaults, origin: origin, keychainService: keychainService, keychain: nil)
    }

    init(defaults: UserDefaults, origin: String?, keychainService: String?, keychain: SecKeychain?) {
        self.keychain = keychain
        self.defaults = defaults
        if let origin, let keychainService {
            item = (service: keychainService, origin: origin)
        } else {
            item = nil
        }
        if let origin {
            if defaults.string(forKey: InfrastructureStorageKeys.AuthProfile.origin) != origin {
                defaults.removeObject(forKey: InfrastructureStorageKeys.AuthProfile.username)
                defaults.removeObject(forKey: InfrastructureStorageKeys.AuthProfile.displayName)
                defaults.set(origin, forKey: InfrastructureStorageKeys.AuthProfile.origin)
            }
        }
    }

    /// Where the pair is kept, as auth log lines name it.
    var storeDescription: String {
        item.map { "keychain(\($0.service),\($0.origin))" } ?? "memory"
    }

    private func query(_ item: (service: String, origin: String)) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: item.service,
            kSecAttrAccount as String: item.origin,
        ]
        if let keychain { attributes[kSecMatchSearchList as String] = [keychain] }
        return attributes
    }

    public func load() throws -> AuthTokenPair? {
        guard let item else { return lock.withLock { transient } }
        var attributes = query(item)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw SlashVibeAuthError.invalidResponse }
        return try JSONDecoder().decode(AuthTokenPair.self, from: data)
    }

    public func save(_ pair: AuthTokenPair?) throws {
        guard let item else {
            lock.withLock { transient = pair }
            return
        }
        var attributes = query(item)
        guard let pair else {
            let status = SecItemDelete(attributes as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let data = try JSONEncoder().encode(pair)
        let status = SecItemUpdate(attributes as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            if let keychain {
                attributes.removeValue(forKey: kSecMatchSearchList as String)
                attributes[kSecUseKeychain as String] = keychain
            }
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(attributes as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        SlashVibeLog.log("Session Keychain operation failed (\(status))", category: .auth, level: .error)
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}
