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
    /// prompt on screen for the very same token. `wanted` is asked before that second
    /// look, which can raise a dialog of its own: the first may have waited on one,
    /// and what the read was for may have been turned off in that time.
    public static func value(service: String, interactive: Bool, while wanted: () -> Bool = { true }) -> Result<Data, CredentialFailure> {
        let first = read(query(service: service), interactive: interactive)
        guard case .failure(.notSignedIn) = first, wanted() else { return first }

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
        guard case .modified(let date) = itemStamp(service: service) else { return nil }
        return date
    }

    /// What the keychain says about an item without reading its data.
    public enum ItemStamp: Sendable, Equatable {
        case modified(Date)
        /// No such item: the login signed out, or never signed in here.
        case missing
        /// The keychain would not say, as when it is locked.
        case unknown
    }

    /// The same question as `modificationDate`, keeping apart an item that is gone
    /// from one the keychain would not answer for. A copy of a token whose source
    /// item is gone must not pass for current, while a locked keychain says nothing.
    public static func itemStamp(service: String) -> ItemStamp {
        withoutInteraction {
            var allMissing = true
            for account in [NSUserName(), nil] {
                var query = markedSilent([
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecReturnAttributes as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne
                ])
                if let account { query[kSecAttrAccount as String] = account }
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecSuccess, let attributes = item as? [String: Any] {
                    guard let date = attributes[kSecAttrModificationDate as String] as? Date else { return .unknown }
                    return .modified(date)
                }
                if status != errSecItemNotFound { allMissing = false }
            }
            return allMissing ? .missing : .unknown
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
            let identity = markedSilent(ownItemIdentity(service: service))
            guard isDeleted(SecItemDelete(identity as CFDictionary), service: service) else { return }
            var insert = identity
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            insert[kSecAttrLabel as String] = label
            if let comment { insert[kSecAttrComment as String] = comment }
            let status = SecItemAdd(insert as CFDictionary, nil)
            if status != errSecSuccess {
                Log.sessions.error("could not store the token copy \(service, privacy: .public): \(status, privacy: .public)")
            }
        }
    }

    /// Removes an item this app owns. True when it is gone, or was never there.
    @discardableResult
    public static func deleteOwnItem(service: String) -> Bool {
        withoutInteraction {
            isDeleted(SecItemDelete(markedSilent(ownItemIdentity(service: service)) as CFDictionary), service: service)
        }
    }

    /// The services of this app's items stored under `label` whose name starts with
    /// `prefix`. Only names are asked for, never the data, so no dialog can come up.
    /// Nil when the keychain would not say.
    public static func ownItemServices(label: String, prefix: String) -> [String]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrLabel as String: label,
            kSecAttrAccount as String: NSUserName(),
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]

        var found: CFTypeRef?
        let status = withoutInteraction { SecItemCopyMatching(markedSilent(query) as CFDictionary, &found) }
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = found as? [[String: Any]] else {
            Log.sessions.error("could not list the token copies: \(status, privacy: .public)")
            return nil
        }

        return items
            .compactMap { $0[kSecAttrService as String] as? String }
            .filter { $0.hasPrefix(prefix) }
    }

    /// Removes every item of this app's stored under `label` whose name starts with
    /// `prefix`. True when none is left; false when the keychain would not list them
    /// or one could not be removed.
    @discardableResult
    public static func deleteOwnItems(label: String, servicePrefix: String) -> Bool {
        guard let services = ownItemServices(label: label, prefix: servicePrefix) else { return false }
        let removed = services.map { deleteOwnItem(service: $0) }

        return !removed.contains(false)
    }

    /// The keys that name one of this app's items and nothing else. A delete given
    /// the read keys as well, a result type and a match limit, is refused outright,
    /// which is how the copy of a rejected token used to stay in the keychain.
    public static func ownItemIdentity(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: NSUserName()
        ]
    }

    private static func isDeleted(_ status: OSStatus, service: String) -> Bool {
        guard status != errSecSuccess, status != errSecItemNotFound else { return true }
        Log.sessions.error("could not remove the token copy \(service, privacy: .public): \(status, privacy: .public)")
        return false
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
