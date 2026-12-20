import Foundation
import Security
import Testing
@testable import VaifClient

// Same-device magic links (PKCE S256, protocol v2 section 12). Every literal
// below is the value on the wire or the SDK's own copy, not a value derived
// from the code under test.

/// RFC 7636 appendix B.
private let rfcVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
private let rfcChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
private let flowF = "FFFFFFFFFFFFFFFFFFFFFF"
private let flowG = "GGGGGGGGGGGGGGGGGGGGGG"
private let codeC = String(repeating: "C", count: 43)
private let appLink = "https://app.example.com/auth/magic"
private let appScheme = "com.example.app://auth/magic"

private let sendOK: Reply = .json(200, ["ok": true, "expiresIn": 900])

/// A client on `stub` whose verifiers go to `store`.
private func magicClient(_ stub: Stub, _ store: MemoryMagicLinkStore, retry: RetryPolicy = .none) throws -> VaifClient {
    try VaifClient(projectId: testProject, apiKey: testKey, baseURL: stub.baseURL, retry: retry,
                   sessionStore: MemorySessionStore(), magicLinkStore: store, urlSession: MockURLProtocol.session)
}

/// A stub that accepts sends and answers every exchange with `token`.
private func magicStub(token: @escaping @Sendable (Recorded) -> Reply = { _ in loginReply("at_magic", "rt_magic") }) -> Stub {
    Stub { request, _ in request.path.hasSuffix("/magic/send") ? sendOK : token(request) }
}

private func link(_ base: String, code: String = codeC, flow: String = flowF) -> URL {
    URL(string: "\(base)#vaif_magic_code=\(code)&vaif_flow=\(flow)")!
}

private func tokenRequests(_ stub: Stub) -> [Recorded] {
    stub.requests.filter { $0.path == "/projects/proj_123/auth/magic/token" }
}

/// A store whose saves fail, as a locked, full or unentitled Keychain does.
/// With `writesFirst`, a save keeps the entry and then fails; with
/// `removeFails`, removing an entry fails too. `recover()` ends both.
private final class FailingMagicLinkStore: MagicLinkStore, @unchecked Sendable {
    private let entries = MemoryMagicLinkStore()
    private let failure: Error
    private let writesFirst: Bool
    private let lock = NSLock()
    private var removeFails: Bool
    private var failing = true

    init(_ failure: Error, writesFirst: Bool = false, removeFails: Bool = false) {
        self.failure = failure
        self.writesFirst = writesFirst
        self.removeFails = removeFails
    }

    func recover() { lock.lock(); failing = false; removeFails = false; lock.unlock() }
    private var state: (failing: Bool, removeFails: Bool) { lock.lock(); defer { lock.unlock() }; return (failing, removeFails) }

    func load(flowId: String) throws -> PendingMagicLink? { try entries.load(flowId: flowId) }
    func save(_ link: PendingMagicLink) throws {
        guard state.failing else { return try entries.save(link) }
        if writesFirst { try entries.save(link) }
        throw failure
    }
    func remove(flowId: String) throws {
        if state.removeFails { throw CocoaError(.fileWriteNoPermission) }
        try entries.remove(flowId: flowId)
    }
    func flowIds() throws -> [String] { try entries.flowIds() }
}

#if os(macOS)
enum DataProtectionProbe {
    /// Whether this process is refused the data protection keychain for want
    /// of a keychain-access-groups or application-identifier entitlement.
    static let unentitled: Bool = {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "studio.vaif.client.probe.\(UUID().uuidString)",
            kSecAttrAccount as String: "probe",
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemAdd(query.merging([kSecValueData as String: Data("probe".utf8)]) { _, new in new } as CFDictionary, nil)
        if status == errSecSuccess { SecItemDelete(query as CFDictionary) }
        return status == errSecMissingEntitlement
    }()
}
#endif

/// Holds a stub's first reply on its loading thread until the test opens it.
private final class ReplyGate: @unchecked Sendable {
    private let arrived = DispatchSemaphore(value: 0)
    private let opened = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var holding = true
    private var isOpen = false

    /// Called by the stub: the first call reports the request and waits for `open()`.
    func hold() {
        lock.lock()
        let first = holding
        holding = false
        lock.unlock()
        guard first else { return }
        arrived.signal()
        opened.wait()
    }

    /// Returns once a request is held, waiting off the cooperative thread pool.
    func reached() async {
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { self.arrived.wait(); resume.resume() }
        }
    }

    /// Lets the held request go. Later calls do nothing.
    func open() {
        lock.lock()
        defer { lock.unlock() }
        guard !isOpen else { return }
        isOpen = true
        opened.signal()
    }
}

@Suite struct MagicLinkPKCETests {
    @Test func theChallengeIsS256OfTheVerifier() {
        #expect(AuthClient.s256Challenge(rfcVerifier) == rfcChallenge)
        // The vector every VAIF SDK and the API's own tests share.
        #expect(AuthClient.s256Challenge(String(repeating: "A", count: 43)) == "DwBzhbb51LfusnSGBa_hqYSgo7-j8BTQnip4TOnlzRo")
    }

    @Test func sendPostsTheChallengeAndKeepsTheVerifier() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let start = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink,
                                                        codeVerifier: rfcVerifier, flowId: flowF)
        #expect(start.flowId == flowF)
        #expect(start.expiresIn == 900)
        #expect(stub.count == 1)
        #expect(stub.last.method == "POST")
        #expect(stub.last.path == "/projects/proj_123/auth/magic/send")
        #expect(stub.last.json == ["email": "ada@example.com", "redirectUrl": "https://app.example.com/auth/magic",
                                   "codeChallenge": .string(rfcChallenge), "codeChallengeMethod": "S256",
                                   "flowId": .string(flowF)])
        #expect(!String(decoding: stub.last.body, as: UTF8.self).contains(rfcVerifier))
        #expect(stub.last.header("Authorization") == nil)

        let pending = try #require(try store.load(flowId: flowF))
        #expect(pending.codeVerifier == rfcVerifier)
        #expect(pending.redirectURL == "https://app.example.com/auth/magic")
        #expect(Int((pending.expiresAt.timeIntervalSince(pending.createdAt) * 1000).rounded()) == 900_000)
        #expect(abs(pending.createdAt.timeIntervalSinceNow) < 5)
        #expect(!"\(pending)".contains(rfcVerifier))
        #expect(!String(reflecting: pending).contains(rfcVerifier))
    }

    @Test func dumpAndMirrorLeaveOutTheVerifier() {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let pending = PendingMagicLink(flowId: flowF, codeVerifier: rfcVerifier, redirectURL: appLink,
                                       createdAt: created, expiresAt: created.addingTimeInterval(900))
        var dumped = ""
        dump(pending, to: &dumped)
        #expect(!dumped.contains(rfcVerifier))
        #expect(dumped.contains(flowF))
        let labels = Mirror(reflecting: pending).children.compactMap(\.label)
        #expect(labels == ["flowId", "redirectURL", "createdAt", "expiresAt"])
    }

    @Test func aGeneratedVerifierIsNeverSent() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let start = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appScheme)
        let pending = try #require(try store.load(flowId: start.flowId))
        let base64url = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(pending.codeVerifier.count == 43)
        #expect(pending.codeVerifier.unicodeScalars.allSatisfy(base64url.contains))
        #expect(start.flowId.count == 22)
        #expect(start.flowId.unicodeScalars.allSatisfy(base64url.contains))
        #expect(stub.last.json?["codeChallenge"]?.stringValue == AuthClient.s256Challenge(pending.codeVerifier))
        #expect(stub.last.json?["redirectUrl"] == "com.example.app://auth/magic")
        #expect(!String(decoding: stub.last.body, as: UTF8.self).contains(pending.codeVerifier))

        let again = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appScheme)
        #expect(again.flowId != start.flowId)
        #expect(try store.load(flowId: again.flowId)?.codeVerifier != pending.codeVerifier)
    }

    @Test func aFailedSendRemovesTheVerifier() async throws {
        let store = MemoryMagicLinkStore()
        let stub = Stub { _, _ in .json(429, ["error": "RATE_LIMITED", "message": "Too many requests"]) }
        let client = try magicClient(stub, store)
        let error = await vaifError {
            _ = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        }
        #expect(error?.code == "RATE_LIMITED")
        #expect(try store.load(flowId: flowF) == nil)
        #expect(try store.flowIds() == [])
    }

    @Test func aStoreThatCannotSaveRefusesTheSendBeforeAnyRequest() async throws {
        // Protocol v2 section 12: send refuses before any request when the
        // verifier cannot be written. The code and message are the same for
        // every store; the Keychain's own code is kept in details.
        let failures: [(Error, JSONValue?)] = [
            (VaifError(kind: .storage, message: "Keychain write failed: User interaction is not allowed.", code: "KEYCHAIN_-25308"),
             ["storeCode": "KEYCHAIN_-25308"]),
            (CocoaError(.fileWriteOutOfSpace), nil),
        ]
        for (failure, details) in failures {
            for writesFirst in [false, true] {
                let store = FailingMagicLinkStore(failure, writesFirst: writesFirst)
                let stub = magicStub()
                let client = try VaifClient(projectId: testProject, apiKey: testKey, baseURL: stub.baseURL, retry: .none,
                                            sessionStore: MemorySessionStore(), magicLinkStore: store,
                                            urlSession: MockURLProtocol.session)
                let error = await vaifError {
                    _ = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink)
                }
                #expect(error?.code == "STORAGE_UNAVAILABLE", "\(failure)")
                #expect(error?.kind == .storage, "\(failure)")
                #expect(error?.message == "The sign-in link's key could not be saved on this device, so nothing was sent.", "\(failure)")
                #expect(error?.details == details, "\(failure)")
                #expect(stub.count == 0, "\(failure)")
                // A save that wrote part of the entry before failing leaves nothing behind.
                #expect(try store.flowIds() == [], "\(failure) writesFirst: \(writesFirst)")
            }
        }
    }

    @Test func anEntryWrittenBeforeAFailedSaveThatCannotBeRemovedStaysListedUntilItExpires() async throws {
        // The store wrote the entry, threw, and then could not delete it. The
        // send still throws STORAGE_UNAVAILABLE before any request, and the
        // entry stays where the store lists it, so a later send deletes it
        // once it has expired.
        let store = FailingMagicLinkStore(CocoaError(.fileWriteOutOfSpace), writesFirst: true, removeFails: true)
        let stub = magicStub()
        let failing = try VaifClient(projectId: testProject, apiKey: testKey, baseURL: stub.baseURL, retry: .none,
                                     sessionStore: MemorySessionStore(), magicLinkStore: store,
                                     urlSession: MockURLProtocol.session)
        let clock = SetClock()
        await failing.auth.useMagicClock(clock.now)
        let error = await vaifError {
            _ = try await failing.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink, codeVerifier: verifierA, flowId: flowF)
        }
        #expect(error?.code == "STORAGE_UNAVAILABLE")
        #expect(error?.kind == .storage)
        #expect(error?.message == "The sign-in link's key could not be saved on this device, so nothing was sent.")
        #expect(stub.count == 0)
        #expect(try store.flowIds() == [flowF])
        #expect(try store.load(flowId: flowF)?.expiresAt == Date(timeIntervalSince1970: 1_800_000_900))

        // The store works again; 15 minutes and one second later, the next send deletes the expired entry.
        store.recover()
        clock.set(1_800_000_901)
        _ = try await failing.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink, codeVerifier: verifierA, flowId: flowG)
        #expect(stub.count == 1)
        #expect(try store.flowIds() == [flowG])
    }

    @Test func redirectsThatCannotComeBackToThisAppAreRefusedBeforeAnyRequest() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        for bad in ["myapp://auth/magic", "http://app.example.com/auth/magic", "https://user:pw@app.example.com/auth/magic",
                    "https://app.example.com/auth/magic#next", "https://app.example.com/auth/magic?vaif_flow=x",
                    "https://app.example.com/auth/magic?VAIF_MAGIC_CODE=x", "https:///auth/magic", "/auth/magic", "", "not a url",
                    "https://app.example.com/" + String(repeating: "a", count: 2048)] {
            let error = await vaifError { _ = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: bad) }
            #expect(error?.code == "INVALID_REDIRECT_URL", "\(bad)")
            #expect(error?.kind == .invalidArgument, "\(bad)")
        }
        #expect(stub.count == 0)
        #expect(try store.flowIds() == [])
    }

    @Test func theSchemeAndWebHostAreSentInLowercase() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: "HTTPS://App.Example.COM:443/Auth/Magic?next=%2Fhome",
                                                codeVerifier: rfcVerifier, flowId: flowF)
        #expect(stub.last.json?["redirectUrl"] == "https://app.example.com/Auth/Magic?next=%2Fhome")
        #expect(try store.load(flowId: flowF)?.redirectURL == "https://app.example.com/Auth/Magic?next=%2Fhome")
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: "Com.Example.App://Auth/magic",
                                                codeVerifier: rfcVerifier, flowId: flowG)
        // A custom scheme's host is not case-folded by the API (WHATWG URL), so neither is it here.
        #expect(stub.last.json?["redirectUrl"] == "com.example.app://Auth/magic")
    }

    @Test func atMostFivePendingLinksAreKeptAndTheOldestGoes() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        var flows: [String] = []
        for _ in 0..<6 {
            flows.append(try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink).flowId)
        }
        #expect(Set(try store.flowIds()) == Set(flows.dropFirst()))
        #expect(try store.load(flowId: flows[0]) == nil)
    }

    @Test func expiredEntriesArePurgedOnSend() async throws {
        let store = MemoryMagicLinkStore()
        let now = Date()
        try store.save(PendingMagicLink(flowId: flowG, codeVerifier: rfcVerifier, redirectURL: appLink,
                                        createdAt: now.addingTimeInterval(-901), expiresAt: now.addingTimeInterval(-1)))
        let client = try magicClient(magicStub(), store)
        let start = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink)
        #expect(try store.flowIds() == [start.flowId])
    }
}

@Suite struct MagicLinkExchangeTests {
    @Test func theLinkIsExchangedWithTheStoredVerifierOnceAndTheVerifierIsDeleted() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        let changes = await client.auth.sessionChanges()

        let result = try await client.auth.exchangeMagicLink(link(appLink))
        guard case .session(let session)? = result else { Issue.record("expected a session, got \(String(describing: result))"); return }
        #expect(session.accessToken == "at_magic")
        #expect(session.refreshToken == "rt_magic")
        #expect(await client.auth.session?.accessToken == "at_magic")
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next()?.event == .signedIn)

        let exchanges = tokenRequests(stub)
        #expect(exchanges.count == 1)
        #expect(exchanges[0].method == "POST")
        #expect(exchanges[0].json == ["code": .string(codeC), "codeVerifier": .string(rfcVerifier)])
        #expect(exchanges[0].header("Authorization") == nil)
        #expect(try store.load(flowId: flowF) == nil)
        #expect(try store.flowIds() == [])

        // Single use: the same link again has no verifier here.
        let again = await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }
        #expect(again?.code == "MAGIC_LINK_OTHER_DEVICE")
        #expect(again?.message == "Open this link on the device where you asked for it")
        #expect(tokenRequests(stub).count == 1)
    }

    @Test func aCustomSchemeLinkIsExchanged() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appScheme, codeVerifier: rfcVerifier, flowId: flowF)
        let result = try await client.auth.exchangeMagicLink(link(appScheme))
        guard case .session(let session)? = result else { Issue.record("expected a session"); return }
        #expect(session.accessToken == "at_magic")
        #expect(await client.auth.session?.accessToken == "at_magic")
        #expect(tokenRequests(stub).count == 1)
    }

    @Test func aMissingOrExpiredVerifierIsRefusedWithoutARequestAndKeepsTheSession() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        try await client.auth.setSession(accessToken: "at_mine", refreshToken: "rt_mine")

        let missing = await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }
        #expect(missing?.code == "MAGIC_LINK_OTHER_DEVICE")
        #expect(missing?.message == "Open this link on the device where you asked for it")
        #expect(missing?.isMagicLinkOtherDevice == true)

        let now = Date()
        try store.save(PendingMagicLink(flowId: flowF, codeVerifier: rfcVerifier, redirectURL: appLink,
                                        createdAt: now.addingTimeInterval(-901), expiresAt: now.addingTimeInterval(-1)))
        let expired = await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }
        #expect(expired?.code == "MAGIC_LINK_OTHER_DEVICE")
        #expect(expired?.message == "Open this link on the device where you asked for it")
        #expect(try store.load(flowId: flowF) == nil) // purged

        // An entry dated in the future (a changed clock) is not trusted either.
        try store.save(PendingMagicLink(flowId: flowF, codeVerifier: rfcVerifier, redirectURL: appLink,
                                        createdAt: now.addingTimeInterval(3600), expiresAt: now.addingTimeInterval(4500)))
        #expect(await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }?.code == "MAGIC_LINK_OTHER_DEVICE")

        #expect(stub.count == 0)
        #expect(await client.auth.session?.accessToken == "at_mine")
    }

    @Test func theOtherDevicePageCopyIsExportedWordForWord() {
        // Protocol v2 section 13: the heading, the body and the button of the
        // page an app shows for MAGIC_LINK_OTHER_DEVICE. No address, no account.
        #expect(MagicLink.otherDeviceMessage == "Open this link on the device where you asked for it")
        #expect(MagicLink.otherDeviceBody
            == "This sign-in link only works in the browser where you asked for it. Open the email there and select the link again, or ask for a new link in this browser. If you did not ask for a link, close this page: no one was signed in.")
        #expect(MagicLink.otherDeviceAction == "Ask for a new link")
    }

    @Test func invalidGrantDeletesTheVerifierButANetworkFailureOrServerErrorKeepsIt() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub { request in
            switch request.header("X-Test") {
            case "network": return .fail(.networkConnectionLost)
            case "server": return .json(503, ["error": "UNAVAILABLE", "message": "try later"])
            case "rate": return .json(429, ["error": "RATE_LIMITED", "message": "Too many sign-in attempts. Try again later."])
            default:
                return .json(400, ["error": "INVALID_GRANT",
                                   "message": "This sign-in link expired, was already used, or was opened in a different browser. Ask for a new link."])
            }
        }
        for mode in ["network", "server", "rate"] {
            let client = try VaifClient(projectId: testProject, apiKey: testKey, baseURL: stub.baseURL, retry: .none,
                                        headers: ["X-Test": mode], sessionStore: MemorySessionStore(),
                                        magicLinkStore: store, urlSession: MockURLProtocol.session)
            _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
            let error = await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }
            #expect(error != nil, "\(mode)")
            #expect(try store.load(flowId: flowF)?.codeVerifier == rfcVerifier, "\(mode)")
        }
        let client = try magicClient(stub, store)
        let refused = await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }
        #expect(refused?.code == "INVALID_GRANT")
        #expect(refused?.status == 400)
        #expect(try store.load(flowId: flowF) == nil)
        #expect(await client.auth.session == nil)
    }

    @Test func aBannedOrLockedAccountAlsoDeletesTheVerifier() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub { _ in .json(423, ["error": "ACCOUNT_LOCKED", "message": "Account is locked."]) }
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        #expect(await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }?.code == "ACCOUNT_LOCKED")
        #expect(try store.load(flowId: flowF) == nil)
    }

    @Test func mfaReturnsTheChallengeAndSignsNoOneIn() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub { _ in .json(200, ["ok": true, "mfaRequired": true, "challengeToken": "ch_1"]) }
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        #expect(try await client.auth.exchangeMagicLink(link(appLink)) == .mfaRequired(challengeToken: "ch_1"))
        #expect(await client.auth.session == nil)
        #expect(try store.load(flowId: flowF) == nil)
    }

    @Test func aURLCarryingATokenIsRefusedWithoutEchoingItAndSignsNoOneIn() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appScheme, codeVerifier: rfcVerifier, flowId: flowF)
        try await client.auth.setSession(accessToken: "at_mine", refreshToken: "rt_mine")
        let sends = stub.count
        for url in ["com.example.app://auth/magic#access_token=evil_at_1&refresh_token=evil_rt_1&expires_in=900",
                    "com.example.app://auth/magic?access_token=evil_at_1",
                    "com.example.app://auth/magic#vaif_magic_code=\(codeC)&vaif_flow=\(flowF)&access_token=evil_at_1",
                    "com.example.app://auth/magic?refresh_token=evil_rt_1#vaif_magic_code=\(codeC)&vaif_flow=\(flowF)",
                    "com.example.app://auth/magic#mfa_challenge=evil_ch_1",
                    "com.example.app://auth/magic#Access_Token=evil_at_1",
                    "https://app.example.com/auth/magic#id_token=evil_id_1"] {
            let error = await vaifError { _ = try await client.auth.exchangeMagicLink(URL(string: url)!) }
            #expect(error?.code == "MAGIC_LINK_TOKEN_IN_URL", "\(url)")
            #expect(error?.message == "This link carries a sign-in token. VAIF links never do, so it was ignored and no one was signed in.", "\(url)")
            #expect(!"\(String(describing: error))".contains("evil"), "\(url)")
            #expect(!(error?.message.contains("evil") ?? true), "\(url)")
        }
        #expect(stub.count == sends)
        #expect(await client.auth.session?.accessToken == "at_mine")
        // The verifier for the real link is untouched.
        #expect(try store.load(flowId: flowF)?.codeVerifier == rfcVerifier)
    }

    @Test func parametersInTheQueryAreNeverRead() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        let result = try await client.auth.exchangeMagicLink(URL(string: "\(appLink)?vaif_magic_code=\(codeC)&vaif_flow=\(flowF)")!)
        #expect(result == nil)
        #expect(try await client.auth.exchangeMagicLink(URL(string: appLink)!) == nil)
        #expect(try await client.auth.exchangeMagicLink(URL(string: "\(appLink)#section-2")!) == nil)
        #expect(tokenRequests(stub).count == 0)
        #expect(try store.load(flowId: flowF) != nil)
    }

    @Test func theLinkMustMatchTheRedirectExactly() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appScheme, codeVerifier: rfcVerifier, flowId: flowF)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowG)
        let schemeVariants = ["com.example.app://auth/magic/", "com.example.app://auth/magicx", "com.example.app://auth/magic/next",
                              "com.example.app://auth/Magic", "COM.EXAMPLE.APP://auth/magic", "com.example.app://AUTH/magic",
                              "com.example.app.evil://auth/magic", "com.example://auth/magic", "com.example.app:/auth/magic",
                              "com.example.app://auth:1/magic", "https://auth/magic"]
        for variant in schemeVariants {
            let error = await vaifError { _ = try await client.auth.exchangeMagicLink(link(variant, flow: flowF)) }
            #expect(error?.code == "MAGIC_LINK_OTHER_DEVICE", "\(variant)")
        }
        let webVariants = ["https://app.example.com/auth/magic/", "https://app.example.com/auth/magicx", "https://app.example.com/auth",
                           "https://App.example.com/auth/magic", "HTTPS://app.example.com/auth/magic", "http://app.example.com/auth/magic",
                           "https://app.example.com.evil.test/auth/magic", "https://evil.test/app.example.com/auth/magic",
                           "https://app.example.com:8443/auth/magic", "https://app.example.com/AUTH/magic"]
        for variant in webVariants {
            let error = await vaifError { _ = try await client.auth.exchangeMagicLink(link(variant, flow: flowG)) }
            #expect(error?.code == "MAGIC_LINK_OTHER_DEVICE", "\(variant)")
        }
        #expect(tokenRequests(stub).count == 0)
        #expect(try store.load(flowId: flowF) != nil && store.load(flowId: flowG) != nil)

        // The exact link works; the query the API leaves in place does not matter.
        #expect(try await client.auth.exchangeMagicLink(link(appScheme, flow: flowF)) != nil)
        #expect(try await client.auth.exchangeMagicLink(link("\(appLink)?from=email", flow: flowG)) != nil)
        #expect(tokenRequests(stub).count == 2)
    }

    @Test func anIncompleteOrMalformedFragmentIsRefused() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        for fragment in ["vaif_magic_code=short&vaif_flow=\(flowF)", "vaif_magic_code=\(codeC)", "vaif_flow=\(flowF)",
                         "vaif_magic_code=\(codeC)&vaif_flow=\(flowF)&vaif_magic=confirm",
                         "vaif_magic_code=\(codeC)&vaif_magic_code=\(codeC)&vaif_flow=\(flowF)", "vaif_magic=other"] {
            let error = await vaifError { _ = try await client.auth.exchangeMagicLink(URL(string: "\(appLink)#\(fragment)")!) }
            #expect(error?.code == "MAGIC_LINK_INVALID", "\(fragment)")
            #expect(error?.message == "This sign-in link is incomplete. Ask for a new link.", "\(fragment)")
        }
        #expect(tokenRequests(stub).count == 0)
    }

    @Test func oneLinkDeliveredTwiceAtOnceIsExchangedOnce() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub { _ in
            var reply = loginReply("at_once", "rt_once")
            reply.delay = 0.05
            return reply
        }
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        async let first = client.auth.exchangeMagicLink(link(appLink))
        async let second = client.auth.exchangeMagicLink(link(appLink))
        let results = try await [first, second]
        #expect(tokenRequests(stub).count == 1)
        #expect(results[0] == results[1])
        #expect(results[0] != nil)
    }

    @Test func aLinkOnAnotherTargetNeverJoinsTheSentLinksExchange() async throws {
        let store = MemoryMagicLinkStore()
        let gate = ReplyGate()
        let stub = magicStub { _ in gate.hold(); return loginReply("at_sent", "rt_sent") }
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        let sent = Task { try await client.auth.exchangeMagicLink(link(appLink)) }
        await gate.reached()
        // The sent link's request is held, so its exchange is listed. The same
        // flow and code on another target is refused without waiting for it.
        // The fallback opening only ends a run in which the other link joined
        // that exchange; the result checked does not depend on when it fires.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { gate.open() }
        let error = await vaifError { _ = try await client.auth.exchangeMagicLink(link("\(appLink)/")) }
        gate.open()
        #expect(error?.code == "MAGIC_LINK_OTHER_DEVICE")
        #expect(error?.message == "Open this link on the device where you asked for it")
        guard case .session(let session)? = try await sent.value else {
            Issue.record("the sent link did not sign in")
            return
        }
        #expect(session.accessToken == "at_sent")
        #expect(tokenRequests(stub).count == 1)
    }

    @Test func aConsoleLinkReturnsTheContinuePageWithANewFlowAndNoCode() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let result = try await client.auth.exchangeMagicLink(URL(string: "\(appLink)#vaif_magic=confirm")!)
        guard case .continueInBrowser(let url)? = result else { Issue.record("expected a continue URL"); return }
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == stub.host)
        #expect(components.path == "/projects/proj_123/auth/magic/continue")
        #expect(components.queryItems?.map(\.name) == ["code_challenge", "flow"])
        let flow = try #require(components.queryItems?.first { $0.name == "flow" }?.value)
        let pending = try #require(try store.load(flowId: flow))
        #expect(components.queryItems?.first { $0.name == "code_challenge" }?.value == AuthClient.s256Challenge(pending.codeVerifier))
        #expect(pending.redirectURL == "https://app.example.com/auth/magic")
        #expect(!url.absoluteString.contains(pending.codeVerifier))
        #expect(stub.count == 0)

        // Console links return to the app's web link only.
        let custom = await vaifError { _ = try await client.auth.exchangeMagicLink(URL(string: "\(appScheme)#vaif_magic=confirm")!) }
        #expect(custom?.code == "MAGIC_LINK_INVALID")
    }

    @Test func aConsoleLinkWhoseVerifierCannotBeSavedGetsNoContinuePage() async throws {
        let store = FailingMagicLinkStore(VaifError(kind: .storage, message: "Keychain write failed", code: "KEYCHAIN_-34018"),
                                          writesFirst: true)
        let stub = magicStub()
        let client = try VaifClient(projectId: testProject, apiKey: testKey, baseURL: stub.baseURL, retry: .none,
                                    sessionStore: MemorySessionStore(), magicLinkStore: store, urlSession: MockURLProtocol.session)
        let error = await vaifError { _ = try await client.auth.exchangeMagicLink(URL(string: "\(appLink)#vaif_magic=confirm")!) }
        #expect(error?.code == "STORAGE_UNAVAILABLE")
        #expect(error?.kind == .storage)
        #expect(error?.message == "The sign-in link's key could not be saved on this device, so nothing was sent.")
        #expect(error?.details == ["storeCode": "KEYCHAIN_-34018"])
        #expect(stub.count == 0)
        #expect(try store.flowIds() == [])
    }

    @Test func aPlatformClientHasNoMagicLinks() async throws {
        let stub = magicStub()
        let client = try VaifClient(apiKey: testKey, baseURL: stub.baseURL, sessionStore: MemorySessionStore(),
                                    urlSession: MockURLProtocol.session)
        #expect(await vaifError { _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink) }?.code == "PROJECT_ID_REQUIRED")
        #expect(await vaifError { _ = try await client.auth.exchangeMagicLink(link(appLink)) }?.code == "PROJECT_ID_REQUIRED")
        #expect(await vaifError { _ = try await client.auth.verifyMagicLinkCode("123456") }?.code == "PROJECT_ID_REQUIRED")
        #expect(stub.count == 0)
    }
}

/// A wall clock a test sets; starts at 01/15/2027 08:00:00 UTC.
private final class SetClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: @Sendable () -> Date { { [self] in lock.lock(); defer { lock.unlock() }; return current } }
    func set(_ seconds: TimeInterval) { lock.lock(); current = Date(timeIntervalSince1970: seconds); lock.unlock() }
}

private let verifierA = String(repeating: "A", count: 43)

@Suite struct MagicLinkClockTests {
    @Test func aLinkSentAfterTheClockMovesBackAnHourIsKeptAndOpens() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let clock = SetClock()
        await client.auth.useMagicClock(clock.now)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: verifierA, flowId: flowG)
        clock.set(1_799_996_400) // one hour back
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)

        let pending = try #require(try store.load(flowId: flowF))
        #expect(pending.createdAt == Date(timeIntervalSince1970: 1_799_996_400))
        #expect(pending.expiresAt == Date(timeIntervalSince1970: 1_799_997_300))
        _ = try await client.auth.exchangeMagicLink(link(appLink))
        #expect(tokenRequests(stub).last?.json == ["code": .string(codeC), "codeVerifier": .string(rfcVerifier)])
    }

    @Test func aLinkSentAfterTheClockMovesBackTenMinutesLivesFifteenMinutesAndIsTheNewest() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let clock = SetClock()
        await client.auth.useMagicClock(clock.now)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: verifierA, flowId: flowG)
        clock.set(1_799_999_400) // ten minutes back
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)

        let pending = try #require(try store.load(flowId: flowF))
        #expect(pending.createdAt == Date(timeIntervalSince1970: 1_799_999_400))
        #expect(pending.expiresAt == Date(timeIntervalSince1970: 1_800_000_300))
        // The code goes with the link sent last, not the one with the later date.
        _ = try await client.auth.verifyMagicLinkCode("123456")
        #expect(tokenRequests(stub).last?.json == ["otp": "123456", "flowId": .string(flowF), "codeVerifier": .string(rfcVerifier)])
    }

    @Test func theCapDropsTheOldestSentLinkAfterTheClockMovesBack() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let clock = SetClock()
        await client.auth.useMagicClock(clock.now)
        let flows = ["AAAAAAAAAAAAAAAAAAAAAA", "BBBBBBBBBBBBBBBBBBBBBB", "CCCCCCCCCCCCCCCCCCCCCC",
                     "DDDDDDDDDDDDDDDDDDDDDD", "EEEEEEEEEEEEEEEEEEEEEE"]
        for flow in flows {
            _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: verifierA, flowId: flow)
        }
        clock.set(1_799_999_400) // ten minutes back
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        #expect(Set(try store.flowIds()) == ["BBBBBBBBBBBBBBBBBBBBBB", "CCCCCCCCCCCCCCCCCCCCCC", "DDDDDDDDDDDDDDDDDDDDDD",
                                            "EEEEEEEEEEEEEEEEEEEEEE", flowF])
    }
}

@Suite struct MagicLinkCodeTests {
    @Test func theSixDigitCodeSignsInWithoutAURL() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub { request in
            request.json?["otp"] == "123456" ? loginReply("at_otp", "rt_otp")
                : .json(400, ["error": "INVALID_GRANT", "message": "This sign-in link expired, was already used, or was opened in a different browser. Ask for a new link."])
        }
        let client = try magicClient(stub, store)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: String(repeating: "A", count: 43), flowId: flowG)
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await client.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)

        // A wrong code keeps the flow, so the person can type it again.
        let wrong = await vaifError { _ = try await client.auth.verifyMagicLinkCode("654321") }
        #expect(wrong?.code == "INVALID_GRANT")
        #expect(try store.load(flowId: flowF) != nil)

        // The newest flow is used; spaces and a hyphen are allowed.
        let result = try await client.auth.verifyMagicLinkCode("123 - 456")
        guard case .session(let session) = result else { Issue.record("expected a session"); return }
        #expect(session.accessToken == "at_otp")
        let exchanges = tokenRequests(stub)
        #expect(exchanges.count == 2)
        #expect(exchanges[1].json == ["otp": "123456", "flowId": .string(flowF), "codeVerifier": .string(rfcVerifier)])
        #expect(try store.load(flowId: flowF) == nil)

        // An explicit flow.
        _ = try await client.auth.verifyMagicLinkCode("123456", flowId: flowG)
        #expect(tokenRequests(stub).last?.json == ["otp": "123456", "flowId": .string(flowG),
                                                   "codeVerifier": .string(String(repeating: "A", count: 43))])
        #expect(try store.flowIds() == [])
    }

    @Test func aCodeWithoutAPendingLinkOrInTheWrongShapeIsRefusedWithoutARequest() async throws {
        let store = MemoryMagicLinkStore()
        let stub = magicStub()
        let client = try magicClient(stub, store)
        let missing = await vaifError { _ = try await client.auth.verifyMagicLinkCode("123456") }
        #expect(missing?.code == "MAGIC_LINK_OTHER_DEVICE")
        #expect(missing?.message == "Enter this code in the app where you asked for the link")
        for bad in ["12345", "1234567", "12345a", "", "１２３４５６"] {
            #expect(await vaifError { _ = try await client.auth.verifyMagicLinkCode(bad) }?.kind == .invalidArgument, "\(bad)")
        }
        #expect(stub.count == 0)
    }
}

@Suite struct MagicLinkStoreTests {
    @Test func theDefaultStoreIsTheKeychainScopedToTheOriginAndProject() throws {
        let client = try VaifClient(projectId: testProject, apiKey: testKey, sessionStore: MemorySessionStore())
        let store = try #require(client.auth.magicLinkStore as? KeychainMagicLinkStore)
        #expect(store.service == "studio.vaif.client.magic.https://api.vaif.studio.proj_123")
        let staging = KeychainMagicLinkStore(projectId: testProject, baseURL: URL(string: "https://Staging.Example.com:8443/")!)
        #expect(staging.service == "studio.vaif.client.magic.https://staging.example.com:8443.proj_123")
        let platform = try VaifClient(apiKey: testKey, sessionStore: MemorySessionStore())
        #expect(platform.auth.magicLinkStore == nil)
    }

    @Test func keychainItemsAreThisDeviceOnlyAndNotSynchronized() {
        let store = KeychainMagicLinkStore(projectId: testProject)
        let item = store.itemQuery(account: flowF)
        #expect(item[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(item[kSecAttrService as String] as? String == "studio.vaif.client.magic.https://api.vaif.studio.proj_123")
        #expect(item[kSecAttrAccount as String] as? String == flowF)
        let attributes = store.writeAttributes(Data("x".utf8))
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        #expect(attributes[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(attributes[kSecValueData as String] as? Data == Data("x".utf8))
    }

    @Test func aClientRefusesAKeychainStoreForAnotherOriginOrProject() throws {
        for store in [KeychainMagicLinkStore(projectId: "proj_other"),
                      KeychainMagicLinkStore(projectId: testProject, baseURL: URL(string: "https://staging.example.com")!)] {
            #expect(throws: VaifError.self) {
                _ = try VaifClient(projectId: testProject, apiKey: testKey, sessionStore: MemorySessionStore(), magicLinkStore: store)
            }
        }
    }

    @Test(.enabled(if: KeychainProbe.available, "Keychain not writable here"))
    func theKeychainStoreSavesListsLoadsAndRemoves() throws {
        let store = KeychainMagicLinkStore(projectId: "proj_\(UUID().uuidString)")
        defer { for flow in (try? store.flowIds()) ?? [] { try? store.remove(flowId: flow) } }
        #expect(try store.flowIds() == [])
        #expect(try store.load(flowId: flowF) == nil)
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let first = PendingMagicLink(flowId: flowF, codeVerifier: rfcVerifier, redirectURL: appLink,
                                     createdAt: created, expiresAt: created.addingTimeInterval(900))
        try store.save(first)
        try store.save(PendingMagicLink(flowId: flowG, codeVerifier: rfcVerifier, redirectURL: appScheme,
                                        createdAt: created, expiresAt: created.addingTimeInterval(900)))
        #expect(try store.load(flowId: flowF) == first)
        #expect(Set(try store.flowIds()) == [flowF, flowG])
        try store.remove(flowId: flowF)
        try store.remove(flowId: flowF) // removing nothing is fine
        #expect(try store.load(flowId: flowF) == nil)
        #expect(try store.flowIds() == [flowG])
    }

    @Test(.enabled(if: KeychainProbe.available, "Keychain not writable here"))
    func anUndecodableKeychainItemIsDeletedAndReadsAsMissing() throws {
        let store = KeychainMagicLinkStore(projectId: "proj_\(UUID().uuidString)")
        defer { try? store.remove(flowId: flowF) }
        var add = store.itemQuery(account: flowF)
        add[kSecValueData as String] = Data("not json".utf8)
        #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
        #expect(try store.load(flowId: flowF) == nil)
        #expect(SecItemCopyMatching(store.itemQuery(account: flowF) as CFDictionary, nil) == errSecItemNotFound)
    }

    @Test(.enabled(if: KeychainProbe.available, "Keychain not writable here"))
    func aLinkSentByOneClientIsFinishedByTheNextLaunch() async throws {
        let projectId = "proj_\(UUID().uuidString)"
        let stub = Stub { request, _ in request.path.hasSuffix("/magic/send") ? sendOK : loginReply("at_k", "rt_k") }
        let store = KeychainMagicLinkStore(projectId: projectId, baseURL: stub.baseURL)
        defer { for flow in (try? store.flowIds()) ?? [] { try? store.remove(flowId: flow) } }
        let first = try VaifClient(projectId: projectId, apiKey: testKey, baseURL: stub.baseURL,
                                   sessionStore: MemorySessionStore(), urlSession: MockURLProtocol.session)
        _ = try await first.auth.sendMagicLink(email: "a@b.c", redirectURL: appLink, codeVerifier: rfcVerifier, flowId: flowF)
        #expect(try store.load(flowId: flowF)?.codeVerifier == rfcVerifier)

        let relaunched = try VaifClient(projectId: projectId, apiKey: testKey, baseURL: stub.baseURL,
                                        sessionStore: MemorySessionStore(), urlSession: MockURLProtocol.session)
        _ = try await relaunched.auth.exchangeMagicLink(link(appLink))
        #expect(stub.last.json == ["code": .string(codeC), "codeVerifier": .string(rfcVerifier)])
        #expect(try store.load(flowId: flowF) == nil)
    }

    #if os(macOS)
    /// A real Keychain refusal: the data protection keychain without the
    /// entitlement (an unsigned `swift test` run) answers errSecMissingEntitlement.
    @Test(.enabled(if: DataProtectionProbe.unentitled, "this process may use the data protection keychain"))
    func aKeychainThatRefusesTheWriteGivesStorageUnavailable() async throws {
        let stub = magicStub()
        let store = KeychainMagicLinkStore(projectId: testProject, baseURL: stub.baseURL, useDataProtectionKeychain: true)
        let client = try VaifClient(projectId: testProject, apiKey: testKey, baseURL: stub.baseURL, retry: .none,
                                    sessionStore: MemorySessionStore(), magicLinkStore: store, urlSession: MockURLProtocol.session)
        let error = await vaifError { _ = try await client.auth.sendMagicLink(email: "ada@example.com", redirectURL: appLink) }
        #expect(error?.code == "STORAGE_UNAVAILABLE")
        #expect(error?.kind == .storage)
        #expect(error?.message == "The sign-in link's key could not be saved on this device, so nothing was sent.")
        #expect(error?.details == ["storeCode": "KEYCHAIN_-34018"])
        #expect(stub.count == 0)
    }
    #endif

    @Test func theGeneratedLayerHasTheExchangeAndNotTheRetiredConsume() {
        #expect(OperationsClient.all["postProjectsByProjectIdAuthMagicToken"]?.path == "/projects/{projectId}/auth/magic/token")
        #expect(OperationsClient.all.values.contains { $0.path == "/projects/{projectId}/auth/magic/consume" } == false)
    }
}
