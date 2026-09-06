import Foundation
import LegacyKeychainShim
import Security

/// Read-only keychain access with every permission dialog suppressed by default.
public enum Keychain {
    public static func query(service: String, account: String? = NSUserName()) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    /// The item's data, trying the current user's account attribute first. Some
    /// installs store the item without an account attribute, so a genuine miss is
    /// worth one more look. Only a miss: retrying after a refused read put a second
    /// prompt on screen for the very same token.
    public static func value(service: String, interactive: Bool) -> Result<Data, CredentialFailure> {
        let first = read(query(service: service), interactive: interactive)
        guard case .failure(.notSignedIn) = first else { return first }
        return read(query(service: service, account: nil), interactive: interactive)
    }

    public static func read(_ query: [String: Any], interactive: Bool) -> Result<Data, CredentialFailure> {
        guard interactive else {
            return withoutInteraction { read(markedSilent(query), interactive: true) }
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .failure(.notSignedIn) }
            return .success(data)
        case errSecItemNotFound:
            return .failure(.notSignedIn)
        default:
            // errSecAuthFailed, errSecUserCanceled and errSecInteractionNotAllowed all
            // mean the read was refused. That is not the same as having no token, and
            // it must not be retried on the ordinary refresh clock.
            return .failure(.denied)
        }
    }

    /// Runs a keychain operation with every permission dialog suppressed, so a
    /// refused read returns an error instead of interrupting the user. The calls
    /// behind this are deprecated and used on purpose; see LegacyKeychainShim.
    public static func withoutInteraction<T>(_ body: () -> T) -> T {
        let previous = agentnotch_keychain_set_interaction_allowed(false)
        defer { _ = agentnotch_keychain_set_interaction_allowed(previous) }
        return body()
    }

    /// A query that fails instead of prompting when an item needs user approval.
    static func markedSilent(_ query: [String: Any]) -> [String: Any] {
        var silent = query
        silent[agentnotch_kSecUseAuthenticationUI() as String] = agentnotch_kSecUseAuthenticationUIFail()
        return silent
    }

    /// When another application last wrote an item, without reading what is inside.
    ///
    /// The access list on an item guards its data, not its attributes: a query that
    /// asks for attributes alone is answered from the item's metadata and never
    /// raises the access dialog, where one asking for data may. So this can be asked
    /// on every refresh, and the read that could interrupt someone happens only when
    /// this says the item has actually changed. Nil when there is no such item, or
    /// the keychain would not say.
    public static func modificationDate(service: String) -> Date? {
        withoutInteraction {
            for account in [NSUserName(), nil] {
                var query = markedSilent([
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecReturnAttributes as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne
                ])
                if let account { query[kSecAttrAccount as String] = account }
                var item: CFTypeRef?
                guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                      let attributes = item as? [String: Any] else { continue }
                return attributes[kSecAttrModificationDate as String] as? Date
            }
            return nil
        }
    }

    /// An item this app wrote: its data and the note it was filed with.
    public struct OwnItem: Sendable {
        public let data: Data
        /// Free text this app stored beside the data; it records which version of
        /// the source item the copy was taken from.
        public let comment: String?
    }

    /// Reads an item this app owns, silently. An app reads its own items without a
    /// dialog, which is the point of keeping the copy.
    public static func readOwnItem(service: String) -> OwnItem? {
        withoutInteraction {
            var query = markedSilent(self.query(service: service))
            query[kSecReturnAttributes as String] = true
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let attributes = item as? [String: Any],
                  let data = attributes[kSecValueData as String] as? Data else { return nil }
            return OwnItem(data: data, comment: attributes[kSecAttrComment as String] as? String)
        }
    }

    /// Replaces an item this app owns, silently. Removed and recreated rather than
    /// updated: an item created by this binary lists this binary in its partition
    /// list, whereas updating one made by an earlier build would need the very
    /// dialog the copy exists to avoid. If the keychain refuses, nothing is written.
    public static func replaceOwnItem(service: String, label: String, data: Data, comment: String? = nil) {
        withoutInteraction {
            let identity = markedSilent([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: NSUserName()
            ])
            SecItemDelete(identity as CFDictionary)
            var insert = identity
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            insert[kSecAttrLabel as String] = label
            if let comment { insert[kSecAttrComment as String] = comment }
            SecItemAdd(insert as CFDictionary, nil)
        }
    }

    public static func deleteOwnItem(service: String) {
        SecItemDelete(query(service: service) as CFDictionary)
    }

    /// One read through `/usr/bin/security`, the same path a CLI writes and reads its
    /// items through. Its access rides the item's own ACL, which always lists the
    /// tool, so it needs no per-app grant at all. The value travels only through this
    /// process's pipe; nothing is logged or shown.
    public static func securityToolRead(service: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { return nil }
        var trimmed = data
        while trimmed.last == 0x0A { trimmed.removeLast() }
        return trimmed
    }

    /// The claims of a JWT, readable without verifying the signature. Nothing here
    /// is authorised by them; they only label and date a token another tool issued.
    public static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// The `exp` claim of a JWT.
    public static func jwtExpiry(_ token: String) -> Date? {
        guard let exp = JSON.number(jwtClaims(token)?["exp"]) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// The `sub` claim of a JWT: whose token it is.
    public static func jwtSubject(_ token: String) -> String? {
        JSON.string(jwtClaims(token)?["sub"])
    }
}
