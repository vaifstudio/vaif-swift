import Foundation

// MARK: - Magic links (same device, PKCE S256)

extension AuthClient {
    /// Emails a sign-in link that only this app, on this device, can finish.
    ///
    /// A new PKCE verifier (32 bytes from the system's secure random source)
    /// is saved in the client's `MagicLinkStore` before the request, under a
    /// new flow id, for `MagicLink.lifetime` (15 minutes); only its S256
    /// challenge is sent. If the request fails, the verifier is deleted. At
    /// most `MagicLink.maxPending` links are kept per project, and expired
    /// ones are deleted.
    ///
    /// The API answers the same whether or not the address has an account.
    ///
    /// - Parameter redirectURL: The link the app opens on, exactly as listed
    ///   under the project's Redirect URLs: a universal link
    ///   (`https://app.example.com/auth/magic`) or the app's reverse-DNS
    ///   scheme (`com.example.app://auth/magic`). The scheme, and an https
    ///   host, are sent in lowercase. Anything else (`http`, a scheme such as
    ///   `myapp://`, user information, a fragment or a `vaif_` query
    ///   parameter) throws `INVALID_REDIRECT_URL` before any request.
    /// - Returns: The flow id and how long the link works. Finish with
    ///   `exchangeMagicLink(_:)`, or `verifyMagicLinkCode(_:flowId:)` with the
    ///   6-digit code from the same email.
    /// - Throws: `STORAGE_UNAVAILABLE` (`MagicLink.storageUnavailableMessage`,
    ///   kind `.storage`) before any request when the store cannot save the
    ///   verifier, such as a Keychain that is locked or not entitled.
    public func sendMagicLink(email: String, redirectURL: String) async throws -> MagicLinkStart {
        try await sendMagicLink(email: email, redirectURL: redirectURL, codeVerifier: nil, flowId: nil)
    }

    /// `sendMagicLink` with a chosen verifier and flow id (tests only).
    func sendMagicLink(email: String, redirectURL: String, codeVerifier: String?, flowId: String?) async throws -> MagicLinkStart {
        let store = try magicStore()
        guard !email.trimmingCharacters(in: .whitespaces).isEmpty else { throw VaifError.invalidArgument("email must not be empty") }
        let redirect = try MagicRedirect(redirectURL)
        let verifier = codeVerifier ?? Self.randomURLSafe(byteCount: 32)
        try Self.validateVerifier(verifier)
        let flow = flowId ?? Self.randomURLSafe(byteCount: 16)
        guard MagicLink.isFlowId(flow) else { throw VaifError.invalidArgument("flowId must be 22 base64url characters") }

        try savePending(flow, verifier: verifier, redirect: redirect.normalized, in: store)
        let body: [String: String] = [
            "email": email,
            "redirectUrl": redirect.normalized,
            "codeChallenge": Self.s256Challenge(verifier),
            "codeChallengeMethod": "S256",
            "flowId": flow,
        ]
        do {
            let response = try await transport.send(try .json("POST", path("magic/send"), body))
            struct Payload: Decodable { let expiresIn: Int? }
            let expiresIn = (try? response.decode(Payload.self))?.expiresIn ?? Int(MagicLink.lifetime)
            return MagicLinkStart(flowId: flow, expiresIn: expiresIn)
        } catch {
            try? store.remove(flowId: flow)
            throw error
        }
    }

    /// Finishes a magic link the app was opened with (a universal link or the
    /// app's own scheme).
    ///
    /// Only the URL's FRAGMENT is read (`#vaif_magic_code=...&vaif_flow=...`).
    /// The URL's scheme, host, port and path must equal the `redirectURL` this
    /// app sent, character for character; the code is then exchanged with the
    /// stored verifier at `POST /projects/:projectId/auth/magic/token`, and the
    /// verifier is deleted when the API accepts or refuses the code. After a
    /// network failure, a 429 or a 5xx it is kept, so the same link can be
    /// opened again. One link delivered twice at once makes one request.
    ///
    /// - Returns: nil for a URL that is not a VAIF magic link, including one
    ///   with `vaif_` parameters in its query, which are never read.
    /// - Throws: `MAGIC_LINK_OTHER_DEVICE` (`MagicLink.otherDeviceMessage`)
    ///   when this app holds no live verifier for the link: it was asked for
    ///   on another device, it expired, it was already used, or the URL differs
    ///   from the `redirectURL`. `MAGIC_LINK_TOKEN_IN_URL` for a URL that
    ///   carries an access, refresh or ID token or an MFA challenge: no VAIF
    ///   link does, so someone else made it. `MAGIC_LINK_INVALID` for an
    ///   incomplete link. `STORAGE_UNAVAILABLE` for a console link whose new
    ///   verifier cannot be saved. None of these makes a request or changes
    ///   the current session, and no error repeats a value from the URL.
    public func exchangeMagicLink(_ url: URL) async throws -> MagicLinkResult? {
        let store = try magicStore()
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let query = magicURLParameters(components.percentEncodedQuery)
        let fragment = magicURLParameters(components.percentEncodedFragment)
        if (query + fragment).contains(where: { MagicLink.tokenParameters.contains($0.name.lowercased()) }) {
            throw MagicLink.tokenInURL()
        }
        let ours = fragment.filter { [MagicLink.codeParameter, MagicLink.flowParameter, MagicLink.confirmParameter].contains($0.name) }
        if ours.isEmpty { return nil }
        let values = { (name: String) in ours.filter { $0.name == name }.map(\.value) }
        let codes = values(MagicLink.codeParameter), flows = values(MagicLink.flowParameter), confirm = values(MagicLink.confirmParameter)

        if codes.isEmpty, flows.isEmpty, confirm == ["confirm"] {
            return try beginMagicConfirm(components, store: store)
        }
        guard codes.count == 1, flows.count == 1, confirm.isEmpty, MagicLink.isCode(codes[0]), MagicLink.isFlowId(flows[0]) else {
            throw MagicLink.invalidLink()
        }
        let code = codes[0], flow = flows[0]
        let target = MagicRedirect.target(of: components)
        // The link is checked before it can share an exchange: a link this
        // app did not send, or one opened on another target, never waits
        // for, joins or starts one. The check and the lookup run in one turn
        // of this actor, and an exchange deletes the verifier and leaves
        // `magicExchanges` in one turn too, so a listed exchange is always
        // still running.
        purgeExpired(store)
        guard let pending = livePending(flow, in: store),
              let sent = URLComponents(string: pending.redirectURL),
              MagicRedirect.target(of: sent) == target
        else { throw MagicLink.otherDevice() }
        let key = "\(flow)\n\(code)\n\(target)"
        if let running = magicExchanges[key] { return try await running.value }
        let task = Task<MagicLinkResult, Error> {
            defer { self.magicExchanges[key] = nil }
            return try await self.performMagicExchange(code: code, flow: flow, verifier: pending.codeVerifier, store: store)
        }
        magicExchanges[key] = task
        return try await task.value
    }

    /// Signs in with the 6-digit code from the magic-link email, typed into
    /// the app that asked for the link (for a link opened on another device
    /// or in a mail app's own browser). No URL is involved.
    ///
    /// The code is sent with the verifier of this app's newest live link, or
    /// of `flowId`. Spaces and hyphens are ignored. A wrong code keeps the
    /// verifier, so the person can type the code again; the API retires the
    /// code after 5 wrong tries.
    ///
    /// - Throws: `MAGIC_LINK_OTHER_DEVICE` (`MagicLink.codeOtherDeviceMessage`)
    ///   without a request when this app holds no live link, and
    ///   `invalidArgument` for anything but 6 digits.
    public func verifyMagicLinkCode(_ code: String, flowId: String? = nil) async throws -> SignInResult {
        let store = try magicStore()
        let digits = code.filter { $0 != " " && $0 != "-" }
        guard digits.utf8.count == 6, digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw VaifError.invalidArgument("code must be the 6-digit code from the email")
        }
        purgeExpired(store)
        let pending: PendingMagicLink?
        if let flowId {
            pending = livePending(flowId, in: store)
        } else {
            pending = ((try? store.flowIds()) ?? []).compactMap { livePending($0, in: store) }.max(by: sentBefore)
        }
        guard let pending else { throw MagicLink.otherDevice(MagicLink.codeOtherDeviceMessage) }
        do {
            let result = try await exchangeMagic(["otp": digits, "flowId": pending.flowId, "codeVerifier": pending.codeVerifier],
                                                 consuming: pending.flowId, store: store)
            switch result {
            case .session(let session): return .session(session)
            case .mfaRequired(let challengeToken): return .mfaRequired(challengeToken: challengeToken)
            case .continueInBrowser: throw VaifError(kind: .badResponse, message: "unexpected exchange result")
            }
        } catch let error as VaifError where !Self.keepsVerifier(error) && error.code != "INVALID_GRANT" {
            try? store.remove(flowId: pending.flowId)
            throw error
        }
    }

    // MARK: - Internal

    private func magicStore() throws -> any MagicLinkStore {
        guard projectId != nil, let magicLinkStore else { throw VaifError.projectIdRequired("Magic-link sign-in") }
        return magicLinkStore
    }

    /// Exchanges a link's code with the verifier `exchangeMagicLink` found
    /// for its flow after checking the link.
    private func performMagicExchange(code: String, flow: String, verifier: String, store: any MagicLinkStore) async throws -> MagicLinkResult {
        do {
            return try await exchangeMagic(["code": code, "codeVerifier": verifier], consuming: flow, store: store)
        } catch let error as VaifError where !Self.keepsVerifier(error) {
            try? store.remove(flowId: flow)
            throw error
        }
    }

    /// POST /projects/:projectId/auth/magic/token: the only place a magic link
    /// becomes a session. The verifier is deleted once the API has used it.
    private func exchangeMagic(_ body: [String: String], consuming flow: String, store: any MagicLinkStore) async throws -> MagicLinkResult {
        let response = try await transport.send(try .json("POST", path("magic/token"), body))
        try? store.remove(flowId: flow)
        let payload = try response.decode(TokenPayload.self)
        if payload.mfaRequired == true {
            return .mfaRequired(challengeToken: payload.challengeToken ?? "")
        }
        let session = try payload.session(refreshToken: refreshToken(from: response, payload: payload), status: response.status)
        try signedIn(session)
        return .session(session)
    }

    /// A link sent from the console (`#vaif_magic=confirm`, no code): start a
    /// new flow and hand back the "Continue as <email>?" page's URL.
    private func beginMagicConfirm(_ components: URLComponents, store: any MagicLinkStore) throws -> MagicLinkResult {
        // Console links return to the app's web link only.
        guard components.scheme == "https", components.percentEncodedHost?.isEmpty == false else { throw MagicLink.invalidLink() }
        var target = components
        target.percentEncodedQuery = nil
        target.percentEncodedFragment = nil
        guard let redirect = target.string else { throw MagicLink.invalidLink() }
        let verifier = Self.randomURLSafe(byteCount: 32)
        let flow = Self.randomURLSafe(byteCount: 16)
        try savePending(flow, verifier: verifier, redirect: redirect, in: store)
        guard var page = URLComponents(url: transport.baseURL, resolvingAgainstBaseURL: false) else { throw MagicLink.invalidLink() }
        page.percentEncodedPath = transport.baseURL.path + path("magic/continue")
        page.queryItems = [URLQueryItem(name: "code_challenge", value: Self.s256Challenge(verifier)),
                           URLQueryItem(name: "flow", value: flow)]
        guard let url = page.url else { throw MagicLink.invalidLink() }
        return .continueInBrowser(url)
    }

    /// Saves a new pending link, then keeps only the newest `MagicLink.maxPending`.
    private func savePending(_ flow: String, verifier: String, redirect: String, in store: any MagicLinkStore) throws {
        purgeExpired(store)
        // The current time in whole milliseconds (what a store keeps), so the
        // link lives exactly `MagicLink.lifetime` from now.
        let createdAt = Date(timeIntervalSince1970: (magicClock().timeIntervalSince1970 * 1000).rounded(.down) / 1000)
        let link = PendingMagicLink(flowId: flow, codeVerifier: verifier, redirectURL: redirect,
                                    createdAt: createdAt, expiresAt: createdAt.addingTimeInterval(MagicLink.lifetime))
        do {
            try store.save(link)
        } catch {
            // Remove what a failed save wrote, when the store allows it. An
            // entry that stays is listed, so a later send or callback deletes
            // it once it has expired; no email was sent for it.
            try? store.remove(flowId: flow)
            throw MagicLink.storageUnavailable(error)
        }
        magicLinkCount += 1
        magicLinkOrder[flow] = magicLinkCount
        let others = ((try? store.flowIds()) ?? []).filter { $0 != flow }.compactMap { livePending($0, in: store) }
        let kept = others.sorted(by: sentBefore).suffix(MagicLink.maxPending - 1)
        for old in others where !kept.contains(where: { $0.flowId == old.flowId }) {
            try? store.remove(flowId: old.flowId)
        }
        let live = Set(kept.map(\.flowId) + [flow])
        magicLinkOrder = magicLinkOrder.filter { live.contains($0.key) }
    }

    /// Whether `a` was sent before `b`. Links this client sent are ordered as
    /// sent, and are newer than any link it did not send (one from an earlier
    /// launch); those are ordered by date, then flow id.
    private func sentBefore(_ a: PendingMagicLink, _ b: PendingMagicLink) -> Bool {
        switch (magicLinkOrder[a.flowId], magicLinkOrder[b.flowId]) {
        case let (x?, y?): return x < y
        case (nil, .some): return true
        case (.some, nil): return false
        case (nil, nil): return a.createdAt != b.createdAt ? a.createdAt < b.createdAt : a.flowId < b.flowId
        }
    }

    /// The live entry for `flow`, or nil; an expired or malformed one is deleted.
    private func livePending(_ flow: String, in store: any MagicLinkStore) -> PendingMagicLink? {
        guard MagicLink.isFlowId(flow), let entry = try? store.load(flowId: flow) else { return nil }
        guard entry.flowId == flow, entry.isLive(at: magicClock()) else {
            try? store.remove(flowId: flow)
            return nil
        }
        return entry
    }

    /// Deletes every expired or malformed entry. Never throws.
    private func purgeExpired(_ store: any MagicLinkStore) {
        for flow in (try? store.flowIds()) ?? [] { _ = livePending(flow, in: store) }
    }

    /// A network failure, a timeout, 429 or 5xx: the API may not have seen the
    /// code, so the verifier stays for another try.
    static func keepsVerifier(_ error: VaifError) -> Bool {
        [.network, .timeout, .rateLimited, .server].contains(error.kind)
    }
}
