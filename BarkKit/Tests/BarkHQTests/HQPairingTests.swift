@testable import BarkHQ
import Foundation
import Testing

struct HQPairingTests {
    let base = "https://hq.lab37.io"
    let goodCode = "lhc_3q2-7wEAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRo"
    let goodToken = "lhb_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    func callback(scheme: String = "bark", code: String? = nil, nonce: String, base: String) -> URL {
        var components = URLComponents(string: "\(scheme)://hq-connected")!
        components.percentEncodedQuery = "code=\(HQEncoding.query(code ?? goodCode))&nonce=\(nonce)&base=\(HQEncoding.query(base))"
        return components.url!
    }

    func query(_ url: URL, _ name: String) -> String {
        URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == name }!.value!
    }

    /// A pairing against a stub hq that answers the token exchange with the response fixture.
    func paired(scheme: String = "bark", now: @escaping @Sendable () -> Date = { .now }) throws -> (TestSettings, StubServer, HQPairing) {
        let test = TestSettings(), server = StubServer()
        try test.settings.setBaseURL(server.base.absoluteString)
        server.respond(status: 200, json: try Fixture.text("token-response-v1.json"))
        return (test, server, HQPairing(settings: test.settings, scheme: scheme, session: server.session, now: now))
    }

    @Test func connectURLCarriesDeviceNonceChallengeAndScheme() throws {
        let test = TestSettings()
        defer { test.cleanUp() }
        try test.settings.setBaseURL(base + "/")
        let pairing = HQPairing(settings: test.settings)
        let url = try pairing.begin(deviceName: "Erik’s MacBook Pro & co+1")
        #expect(url.absoluteString.hasPrefix("https://hq.lab37.io/bark/connect?device=Erik%E2%80%99s%20MacBook%20Pro%20%26%20co%2B1&nonce="))
        #expect(url.absoluteString.hasSuffix("&scheme=bark"))
        let first = query(url, "nonce")
        #expect(first.count == 64 && first.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        let challenge = query(url, "challenge")
        #expect(challenge.count == 43 && !challenge.contains { "+/=".contains($0) })
        let again = try pairing.begin(deviceName: "Mac")
        #expect(query(again, "nonce") != first && query(again, "challenge") != challenge)
        #expect(pairing.isPending)
        #expect(query(try HQPairing(settings: test.settings, scheme: "bark-dev").begin(deviceName: "Mac"), "scheme") == "bark-dev")
    }

    @Test func challengeIsRFC7636S256() {
        #expect(HQPairing.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func exchangesTheCodeOnceAndStoresTheToken() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        let url = try pairing.begin(deviceName: "Mac")
        let good = callback(nonce: query(url, "nonce"), base: server.base.absoluteString)
        #expect(test.settings.status == .notConnected)

        try await pairing.complete(good)
        #expect(test.tokens.all == [server.base.host()!: goodToken])
        #expect(test.settings.status == .connected)
        #expect(!pairing.isPending)

        let request = try #require(server.requests.first)
        #expect(server.requests.count == 1)
        #expect(request.request.httpMethod == "POST")
        #expect(request.request.url == server.base.appending(path: "api/bark/token"))
        #expect(request.request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.request.value(forHTTPHeaderField: "Bark-API-Version") == "1")
        #expect(request.request.value(forHTTPHeaderField: "Authorization") == nil)
        // The fixture body with this pairing's verifier, which must be the one behind the challenge sent.
        let body = try #require(request.body)
        let verifier = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])["verifier"] ?? ""
        #expect(HQPairing.challenge(verifier) == query(url, "challenge"))
        let expected = try Fixture.text("token-request-v1.json").replacingOccurrences(of: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", with: verifier)
        #expect(try Fixture.json(body) == Fixture.json(Data(expected.utf8)))

        await #expect(throws: HQPairingError.noPairingPending) { try await pairing.complete(good) }
        #expect(server.requests.count == 1)
    }

    @Test func aRefusedExchangeDropsThePairing() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        server.respond(status: 401, json: #"{"error": "unknown code"}"#)
        let good = callback(nonce: query(try pairing.begin(deviceName: "Mac"), "nonce"), base: server.base.absoluteString)
        await #expect(throws: HQError.server(401)) { try await pairing.complete(good) }
        #expect(!pairing.isPending && test.tokens.all.isEmpty && test.settings.status == .notConnected)
        await #expect(throws: HQPairingError.noPairingPending) { try await pairing.complete(good) }
        #expect(server.requests.count == 1)
    }

    @Test func aDisconnectDuringTheExchangeStoresNothing() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        let good = callback(nonce: query(try pairing.begin(deviceName: "Mac"), "nonce"), base: server.base.absoluteString)
        let answer = Data(try Fixture.text("token-response-v1.json").utf8)
        server.respond { _, _ in
            pairing.cancel()
            return (200, answer)
        }
        await #expect(throws: HQPairingError.noPairingPending) { try await pairing.complete(good) }
        #expect(test.tokens.all.isEmpty && test.settings.status == .notConnected)
    }

    @Test func rejectsACallbackWithNoPairingPending() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        await #expect(throws: HQPairingError.noPairingPending) {
            try await pairing.complete(callback(nonce: String(repeating: "0", count: 64), base: server.base.absoluteString))
        }
        #expect(test.tokens.all.isEmpty && server.requests.isEmpty)
    }

    @Test func wrongNonceLeavesThePairingPending() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        let base = server.base.absoluteString
        let right = query(try pairing.begin(deviceName: "Mac"), "nonce")
        await #expect(throws: HQPairingError.nonceMismatch) { try await pairing.complete(callback(code: "lhc_evil", nonce: String(right.reversed()), base: base)) }
        await #expect(throws: HQPairingError.nonceMismatch) { try await pairing.complete(callback(nonce: String(right.dropLast()), base: base)) }
        #expect(test.tokens.all.isEmpty && pairing.isPending && server.requests.isEmpty)
        try await pairing.complete(callback(nonce: right, base: base))
        #expect(test.tokens.all == [server.base.host()!: goodToken])
    }

    @Test func expiresAfterTenMinutes() async throws {
        let clock = TestClock()
        let (test, server, pairing) = try paired(now: { clock.now })
        defer { test.cleanUp() }
        let base = server.base.absoluteString
        let onTime = query(try pairing.begin(deviceName: "Mac"), "nonce")
        clock.advance(600)
        try await pairing.complete(callback(nonce: onTime, base: base))

        let late = query(try pairing.begin(deviceName: "Mac"), "nonce")
        clock.advance(601)
        #expect(!pairing.isPending)
        await #expect(throws: HQPairingError.expired) { try await pairing.complete(callback(nonce: late, base: base)) }
        await #expect(throws: HQPairingError.noPairingPending) { try await pairing.complete(callback(nonce: late, base: base)) }
        #expect(server.requests.count == 1)
    }

    @Test func rejectsAnotherBaseAndConsumesTheNonce() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        let base = server.base.absoluteString
        let value = query(try pairing.begin(deviceName: "Mac"), "nonce")
        await #expect(throws: HQPairingError.baseMismatch) { try await pairing.complete(callback(nonce: value, base: "https://evil.example")) }
        await #expect(throws: HQPairingError.noPairingPending) { try await pairing.complete(callback(nonce: value, base: base)) }

        let renamed = query(try pairing.begin(deviceName: "Mac"), "nonce")
        try test.settings.setBaseURL("https://other.lab37.io")
        await #expect(throws: HQPairingError.baseMismatch) { try await pairing.complete(callback(nonce: renamed, base: base)) }
        #expect(test.tokens.all.isEmpty && server.requests.isEmpty)
    }

    @Test func refusesBadCodesAndTokens() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        let base = server.base.absoluteString
        for code in ["", "lhc with space", "lhc\r\nX-Evil: 1", String(repeating: "a", count: 1025), "löc"] {
            let value = query(try pairing.begin(deviceName: "Mac"), "nonce")
            await #expect(throws: HQPairingError.invalidCode, "\(code.debugDescription)") { try await pairing.complete(callback(code: code, nonce: value, base: base)) }
        }
        #expect(server.requests.isEmpty)
        for token in ["", "lhb with space", "lhb\r\nX-Evil: 1", String(repeating: "a", count: 1025), "löb"] {
            server.respond(status: 200, json: String(data: try JSONEncoder().encode(["token": token]), encoding: .utf8)!)
            let value = query(try pairing.begin(deviceName: "Mac"), "nonce")
            await #expect(throws: HQPairingError.invalidToken, "\(token.debugDescription)") { try await pairing.complete(callback(nonce: value, base: base)) }
        }
        server.respond(status: 200, json: #"{"tok": "x"}"#)
        let value = query(try pairing.begin(deviceName: "Mac"), "nonce")
        await #expect(throws: HQError.invalidResponse("not a token response")) { try await pairing.complete(callback(nonce: value, base: base)) }
        #expect(test.tokens.all.isEmpty && test.settings.status == .notConnected)
    }

    @Test func rejectsMalformedCallbacks() async throws {
        let (test, server, pairing) = try paired()
        defer { test.cleanUp() }
        let value = query(try pairing.begin(deviceName: "Mac"), "nonce")
        let encodedBase = HQEncoding.query(server.base.absoluteString)
        for text in ["bark://other?code=c&nonce=\(value)&base=\(encodedBase)",
                     "barkx://hq-connected?code=c&nonce=\(value)&base=\(encodedBase)",
                     "bark-dev://hq-connected?code=c&nonce=\(value)&base=\(encodedBase)",
                     "bark://hq-connected/extra?code=c&nonce=\(value)&base=\(encodedBase)",
                     "bark://hq-connected?nonce=\(value)&base=\(encodedBase)",
                     "bark://hq-connected?token=t&nonce=\(value)&base=\(encodedBase)",
                     "bark://hq-connected?code=c&code=d&nonce=\(value)&base=\(encodedBase)",
                     "bark://hq-connected?code=c&nonce=\(value)",
                     "bark://hq-connected"] {
            await #expect(throws: HQPairingError.notACallback, "\(text)") { try await pairing.complete(URL(string: text)!) }
        }
        #expect(pairing.isPending && test.tokens.all.isEmpty && server.requests.isEmpty)
    }

    @Test func aDevBuildTakesOnlyItsOwnScheme() async throws {
        let (test, server, pairing) = try paired(scheme: "bark-dev")
        defer { test.cleanUp() }
        let value = query(try pairing.begin(deviceName: "Mac"), "nonce")
        #expect(!pairing.isCallback(callback(nonce: value, base: server.base.absoluteString)))
        try await pairing.complete(callback(scheme: "bark-dev", nonce: value, base: server.base.absoluteString))
        #expect(test.settings.status == .connected)
    }

    @Test func validatesTheBaseURL() throws {
        #expect(HQSettings.validatedBase("https://HQ.Lab37.io/") == URL(string: "https://hq.lab37.io"))
        #expect(HQSettings.validatedBase(" https://hq.lab37.io/team// ") == URL(string: "https://hq.lab37.io/team"))
        #expect(HQSettings.validatedBase("https://hq.lab37.io:8443") == URL(string: "https://hq.lab37.io:8443"))
        #expect(HQSettings.validatedBase("http://localhost:8787") == URL(string: "http://localhost:8787"))
        for bad in ["", "hq.lab37.io", "http://hq.lab37.io", "http://127.0.0.1", "ftp://hq.lab37.io", "https://",
                    "https://user:pw@hq.lab37.io", "https://hq.lab37.io?x=1", "https://hq.lab37.io#f", "bark://hq-connected"] {
            #expect(HQSettings.validatedBase(bad) == nil, "\(bad)")
        }

        let test = TestSettings()
        defer { test.cleanUp() }
        #expect(throws: HQError.invalidBaseURL) { try test.settings.setBaseURL("http://hq.lab37.io") }
        #expect(test.settings.status == .off)
        try test.settings.setBaseURL(base)
        try test.settings.storeToken("tok_device_1", for: test.settings.baseURL!)
        test.settings.deletionsSince = "2026-10-15T12:00:00Z"
        try test.settings.setBaseURL(base + "/")
        #expect(test.settings.status == .connected)
        try test.settings.setBaseURL("")
        #expect(test.settings.status == .off && test.tokens.all.isEmpty && test.settings.deletionsSince == nil)
    }

    /// Writes to the login keychain, so it only runs when asked: BARK_KEYCHAIN_TEST=1 swift test.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BARK_KEYCHAIN_TEST"] == "1"))
    func keychainRoundTrip() throws {
        let keychain = KeychainTokenStore(service: "se.lab37.bark.hq.test")
        let account = "\(UUID().uuidString.lowercased()).hq.test"
        defer { try? keychain.deleteToken(account: account) }
        #expect(try keychain.token(account: account) == nil)
        try keychain.setToken("tok_one", account: account)
        try keychain.setToken("tok_two", account: account)
        #expect(try keychain.token(account: account) == "tok_two")
        try keychain.deleteToken(account: account)
        try keychain.deleteToken(account: account)
        #expect(try keychain.token(account: account) == nil)
    }
}
