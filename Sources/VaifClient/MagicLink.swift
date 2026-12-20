import Foundation
import Security

// Same-device magic links (PKCE S256). `sendMagicLink` keeps a one-time key
// (the PKCE verifier) on this device and sends only its SHA-256 challenge.
// The emailed link opens the app with a one-time code in the URL FRAGMENT,
// and `exchangeMagicLink` exchanges that code together with the key. A link
// opened on any other device signs no one in, and no VAIF link ever carries
// an access or refresh token.

/// Copy, limits and error codes of magic-link sign-in.
public enum MagicLink {
    /// A link, and the verifier kept for it, works for 15 minutes.
    public static let lifetime: TimeInterval = 900
    /// Links kept in progress per project; the oldest goes first.
    public static let maxPending = 5

    /// The message of `MAGIC_LINK_OTHER_DEVICE` for a link: this app holds
    /// no live verifier for it. It names no address and no account. Show it
    /// as the heading of the other-device screen, with `otherDeviceBody`
    /// below it and an `otherDeviceAction` button.
    public static let otherDeviceMessage = "Open this link on the device where you asked for it"
    /// The text of the other-device screen, below `otherDeviceMessage`.
    public static let otherDeviceBody =
        "This sign-in link only works in the browser where you asked for it. Open the email there and select the link again, or ask for a new link in this browser. If you did not ask for a link, close this page: no one was signed in."
    /// The other-device screen's button, which sends a new link.
    public static let otherDeviceAction = "Ask for a new link"
    /// The message of `MAGIC_LINK_OTHER_DEVICE` for a 6-digit code.
    public static let codeOtherDeviceMessage = "Enter this code in the app where you asked for the link"
    /// The message of `MAGIC_LINK_INVALID`.
    public static let invalidLinkMessage = "This sign-in link is incomplete. Ask for a new link."
    /// The message of `MAGIC_LINK_TOKEN_IN_URL`. The token is never repeated.
    public static let tokenInURLMessage =
        "This link carries a sign-in token. VAIF links never do, so it was ignored and no one was signed in."
    /// The message of `STORAGE_UNAVAILABLE`, whatever the store.
    public static let storageUnavailableMessage =
        "The sign-in link's key could not be saved on this device, so nothing was sent."

    /// No live verifier for the link or code on this device: it was asked for
    /// elsewhere, it expired, or it was already used.
    public static let otherDeviceCode = "MAGIC_LINK_OTHER_DEVICE"
    /// The link's fragment is not a complete VAIF magic link.
    public static let invalidLinkCode = "MAGIC_LINK_INVALID"
    /// The URL carries an access, refresh or ID token, or an MFA challenge.
    public static let tokenInURLCode = "MAGIC_LINK_TOKEN_IN_URL"
    /// `sendMagicLink`'s `redirectURL` cannot bring the link back to this app.
    public static let invalidRedirectCode = "INVALID_REDIRECT_URL"
    /// The client's `MagicLinkStore` could not save a new link's verifier, so
    /// no request was made (kind `.storage`). `details["storeCode"]` holds
    /// the store's own code when it threw a `VaifError` with one, such as
    /// `KEYCHAIN_-25308` from the Keychain while the device is locked.
    public static let storageUnavailableCode = "STORAGE_UNAVAILABLE"

    /// Fragment parameters the API writes. They are never read from the query.
    static let codeParameter = "vaif_magic_code"
    static let flowParameter = "vaif_flow"
    static let confirmParameter = "vaif_magic"

    /// URL parameters that carry a credential (compared without case).
    static let tokenParameters: Set<String> = [
        "access_token", "refresh_token", "id_token", "provider_token", "mfa_challenge", "accesstoken", "refreshtoken",
    ]

    static func otherDevice(_ message: String = otherDeviceMessage) -> VaifError {
        VaifError(kind: .auth, message: message, code: otherDeviceCode)
    }

    static func invalidLink() -> VaifError {
        VaifError(kind: .auth, message: invalidLinkMessage, code: invalidLinkCode)
    }

    static func tokenInURL() -> VaifError {
        VaifError(kind: .auth, message: tokenInURLMessage, code: tokenInURLCode)
    }

    static func invalidRedirect(_ problem: String) -> VaifError {
        VaifError(kind: .invalidArgument, message: "redirectURL \(problem)", code: invalidRedirectCode)
    }

    /// `STORAGE_UNAVAILABLE` for a store's save failure. Only the store's
    /// code is kept, never its message, which a custom store may fill with
    /// what it was saving.
    static func storageUnavailable(_ cause: Error) -> VaifError {
        let storeCode = (cause as? VaifError)?.code
        return VaifError(kind: .storage, message: storageUnavailableMessage, code: storageUnavailableCode,
                         details: storeCode.map { ["storeCode": .string($0)] })
    }

    static func isFlowId(_ text: String) -> Bool { text.utf8.count == 22 && isBase64URL(text) }
    static func isCode(_ text: String) -> Bool { text.utf8.count == 43 && isBase64URL(text) }

    private static func isBase64URL(_ text: String) -> Bool {
        text.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2D || byte == 0x5F
        }
    }
}

extension VaifError {
    /// True for `MAGIC_LINK_OTHER_DEVICE`: this app holds no live verifier for
    /// the link or code. For a link, show `MagicLink.otherDeviceMessage`,
    /// `MagicLink.otherDeviceBody` and a `MagicLink.otherDeviceAction` button
    /// that sends a new link.
    public var isMagicLinkOtherDevice: Bool { code == MagicLink.otherDeviceCode }
}

/// What `sendMagicLink` started. The verifier stays in the client's
/// `MagicLinkStore` and is not part of this value.
public struct MagicLinkStart: Sendable, Equatable {
    /// Indexes the stored verifier. Not a secret.
    public let flowId: String
    /// Seconds the link works.
    public let expiresIn: Int
}

/// What `exchangeMagicLink` did with a link.
public enum MagicLinkResult: Sendable, Equatable {
    /// Signed in; the session is now the client's session.
    case session(Session)
    /// The user has MFA enrolled: finish with `verifyMFA(challengeToken:code:)`.
    case mfaRequired(challengeToken: String)
    /// A link sent from the VAIF console. Open this URL (the "Continue as
    /// <email>?" page) in the system browser, which holds the cookie the
    /// email's link set: `UIApplication.shared.open(_:)`, or an
    /// `ASWebAuthenticationSession` with `prefersEphemeralWebBrowserSession`
    /// false. After the person confirms, the browser returns to your link with
    /// a new code; pass that link to `exchangeMagicLink` again.
    case continueInBrowser(URL)
}

/// A magic link in progress: the PKCE verifier and where the link returns.
///
/// Its descriptions and its mirror (`dump`, `Mirror(reflecting:)`) never
/// include the verifier.
public struct PendingMagicLink: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public let flowId: String
    /// The PKCE verifier. A secret: do not log it or send it anywhere.
    public let codeVerifier: String
    /// The `redirectURL` the link was sent with, as sent to the API.
    public let redirectURL: String
    public let createdAt: Date
    public let expiresAt: Date

    init(flowId: String, codeVerifier: String, redirectURL: String, createdAt: Date, expiresAt: Date) {
        self.flowId = flowId
        self.codeVerifier = codeVerifier
        self.redirectURL = redirectURL
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public var description: String { "PendingMagicLink(flowId: \(flowId), expiresAt: \(expiresAt))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["flowId": flowId, "redirectURL": redirectURL, "createdAt": createdAt, "expiresAt": expiresAt],
               displayStyle: .struct)
    }

    /// Well formed, not expired, and not dated after `now` plus a lifetime
    /// (an entry written under a clock that was later moved back).
    func isLive(at now: Date) -> Bool {
        MagicLink.isFlowId(flowId) && AuthClient.isVerifier(codeVerifier)
            && expiresAt > now && createdAt <= now.addingTimeInterval(MagicLink.lifetime)
            && expiresAt.timeIntervalSince(createdAt) <= MagicLink.lifetime + 0.001
    }

    static func encode(_ link: PendingMagicLink) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(link)
    }

    static func decode(_ data: Data) throws -> PendingMagicLink {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(PendingMagicLink.self, from: data)
    }
}

/// Where a magic link's PKCE verifier waits until the link opens the app.
///
/// `VaifClient` uses `KeychainMagicLinkStore(projectId:baseURL:)` unless you
/// pass another store. The client checks expiry itself; a store only keeps
/// what it is given. Calls are synchronous and made from the `AuthClient`
/// actor.
public protocol MagicLinkStore: Sendable {
    /// The entry saved for `flowId`, or nil.
    func load(flowId: String) throws -> PendingMagicLink?
    /// Saves `link`, replacing any entry for its flow.
    func save(_ link: PendingMagicLink) throws
    /// Removes the entry for `flowId`. Succeeds when there is none.
    func remove(flowId: String) throws
    /// The flows with a saved entry, in any order.
    func flowIds() throws -> [String]
}

/// A magic-link store in process memory: a link sent before the app is
/// stopped cannot be finished after it restarts.
public final class MemoryMagicLinkStore: MagicLinkStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: PendingMagicLink] = [:]

    public init() {}

    public func load(flowId: String) throws -> PendingMagicLink? {
        lock.lock(); defer { lock.unlock() }
        return entries[flowId]
    }

    public func save(_ link: PendingMagicLink) throws {
        lock.lock(); entries[link.flowId] = link; lock.unlock()
    }

    public func remove(flowId: String) throws {
        lock.lock(); entries[flowId] = nil; lock.unlock()
    }

    public func flowIds() throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(entries.keys)
    }
}

/// Keeps each magic link's verifier as a generic-password item in the
/// Keychain, readable only while the device is unlocked, never synchronized
/// to iCloud Keychain and never restored to another device
/// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
///
/// The service is `studio.vaif.client.magic.<API origin>.<projectId>`, for
/// example `studio.vaif.client.magic.https://api.vaif.studio.YOUR_PROJECT_ID`,
/// and the account is the flow id.
///
/// On macOS the item is in the login keychain unless
/// `useDataProtectionKeychain` is true, as for `KeychainSessionStore`; the
/// accessibility attribute applies only to the data protection keychain. A
/// login-keychain item is not synchronized, but a backup or Migration
/// Assistant copy of the keychain carries it to another Mac. Without the
/// entitlement the data protection keychain needs, every save fails, and
/// `sendMagicLink` throws `STORAGE_UNAVAILABLE`.
public struct KeychainMagicLinkStore: MagicLinkStore {
    public let service: String
    public let accessGroup: String?
    /// macOS only: use the data protection keychain (as iOS always does). It
    /// requires a signed app with a keychain-access-groups entitlement.
    public let useDataProtectionKeychain: Bool
    let owner: SessionOwner

    /// `VaifClient` refuses a store made for an origin or project other than
    /// its own, so pass the client's `baseURL` here.
    public init(projectId: String, baseURL: URL = VaifClient.defaultBaseURL,
                accessGroup: String? = nil, useDataProtectionKeychain: Bool = false) {
        let owner = SessionOwner(baseURL: baseURL, projectId: projectId)
        self.owner = owner
        self.service = "studio.vaif.client.magic.\(owner.origin).\(projectId)"
        self.accessGroup = accessGroup
        self.useDataProtectionKeychain = useDataProtectionKeychain
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        if useDataProtectionKeychain { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    /// The query for one flow's item.
    func itemQuery(account: String) -> [String: Any] {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        return query
    }

    /// The attributes every write sets.
    func writeAttributes(_ data: Data) -> [String: Any] {
        [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func load(flowId: String) throws -> PendingMagicLink? {
        var request = itemQuery(account: flowId)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainSessionStore.failure(status, "read") }
        guard let link = try? PendingMagicLink.decode(data), link.flowId == flowId else {
            try remove(flowId: flowId)
            return nil
        }
        return link
    }

    public func save(_ link: PendingMagicLink) throws {
        let attributes = writeAttributes(try PendingMagicLink.encode(link))
        let query = itemQuery(account: link.flowId)
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainSessionStore.failure(status, "write") }
    }

    public func remove(flowId: String) throws {
        let status = SecItemDelete(itemQuery(account: flowId) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainSessionStore.failure(status, "delete") }
    }

    public func flowIds() throws -> [String] {
        var request = baseQuery()
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw KeychainSessionStore.failure(status, "read") }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}

/// A `redirectURL` checked for a magic link, and the part of it a returning
/// link must match exactly.
struct MagicRedirect {
    /// Sent to the API and stored: the scheme in lowercase, and for https the
    /// host in lowercase without the default port, as the API stores it.
    let normalized: String

    /// Refuses what the API refuses for a magic link, and what could never
    /// bring the link back to this app: anything but https with a host or a
    /// reverse-DNS custom scheme (`com.example.app://...`), user information,
    /// a fragment (the API puts the code there), or a `vaif_` query parameter.
    init(_ raw: String) throws {
        guard !raw.isEmpty, raw.utf8.count <= 2048 else { throw MagicLink.invalidRedirect("must be an absolute URL of at most 2048 bytes") }
        guard var components = URLComponents(string: raw), let scheme = components.scheme?.lowercased() else {
            throw MagicLink.invalidRedirect("must be an absolute URL")
        }
        if components.percentEncodedUser != nil || components.percentEncodedPassword != nil {
            throw MagicLink.invalidRedirect("must not carry a user name or password")
        }
        if components.percentEncodedFragment != nil {
            throw MagicLink.invalidRedirect("must not have a fragment: the link's code goes there")
        }
        if components.percentEncodedQueryItems?.contains(where: { $0.name.lowercased().hasPrefix("vaif_") }) == true {
            throw MagicLink.invalidRedirect("must not carry a vaif_ query parameter")
        }
        components.scheme = scheme
        if scheme == "https" {
            guard let host = components.percentEncodedHost, !host.isEmpty else {
                throw MagicLink.invalidRedirect("must name a host")
            }
            components.percentEncodedHost = host.lowercased()
            if components.port == 443 { components.port = nil }
        } else if !Self.isReverseDNSScheme(scheme) {
            throw MagicLink.invalidRedirect(
                "must be the app's universal link (https) or its reverse-DNS scheme, such as com.example.app://auth/magic")
        }
        guard let normalized = components.string else { throw MagicLink.invalidRedirect("must be an absolute URL") }
        self.normalized = normalized
    }

    /// `com.example.app`: two or more labels; not `myapp`, which any app can claim.
    static func isReverseDNSScheme(_ scheme: String) -> Bool {
        let labels = scheme.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for (index, label) in labels.enumerated() {
            guard let first = label.utf8.first else { return false }
            let isLetter = first >= 0x61 && first <= 0x7A
            let isDigit = first >= 0x30 && first <= 0x39
            guard isLetter || (index > 0 && isDigit) else { return false }
            guard label.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }) else { return false }
        }
        return true
    }

    /// `scheme:[//host[:port]]path` of a URL, exactly as written: no case
    /// folding, no default port removed, no trailing slash added or removed.
    /// The query and fragment are not part of it.
    static func target(of components: URLComponents) -> String {
        var text = (components.scheme ?? "") + ":"
        if let host = components.percentEncodedHost {
            text += "//" + host
            if let port = components.port { text += ":\(port)" }
        }
        return text + components.percentEncodedPath
    }
}

/// The parameters of a URL's query or fragment, percent-decoded. A
/// parameter that appears twice is kept twice.
func magicURLParameters(_ encoded: String?) -> [(name: String, value: String)] {
    guard let encoded, !encoded.isEmpty else { return [] }
    return encoded.split(separator: "&", omittingEmptySubsequences: true).map { pair in
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let decode = { (text: Substring) in String(text).removingPercentEncoding ?? String(text) }
        return (decode(parts[0]), parts.count > 1 ? decode(parts[1]) : "")
    }
}
