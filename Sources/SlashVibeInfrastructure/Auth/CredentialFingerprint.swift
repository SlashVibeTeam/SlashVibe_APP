import CryptoKit
import Foundation

/// A short one-way name for a credential: the first 12 hex digits of its SHA-256. Auth log lines are public and name tokens only this
/// way, so two lines can be matched on the same token without either carrying it.
enum CredentialFingerprint {
    static func of(_ credential: String) -> String {
        SHA256.hash(data: Data(credential.utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
