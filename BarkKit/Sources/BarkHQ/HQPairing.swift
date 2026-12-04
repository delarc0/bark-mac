import CryptoKit
import Foundation
import Security

public enum HQPairingError: Error, Equatable, Sendable {
    case notConfigured
    case randomFailed
    case notACallback
    case noPairingPending
    case expired
    case nonceMismatch
    case baseMismatch
    case invalidCode
    case invalidToken
}

/// Pairing with zero typing: `begin` gives the hq page to open in the browser, hq redirects to
/// `<scheme>://hq-connected?code=&nonce=&base=`, and `complete` checks that callback, then trades the
/// code and its PKCE verifier for the device token. Any app can claim a URL scheme, so a callback is
/// only taken for a pairing this process started, with its nonce, within 10 minutes, once, and its
/// code is worthless without the verifier, which stays in this process's memory.
public final class HQPairing: @unchecked Sendable {
    public static let lifetime: TimeInterval = 600
    public static let callbackHost = "hq-connected"

    private struct Pending {
        let nonce: String
        let verifier: String
        let base: URL
        let startedAt: Date
    }

    /// The scheme hq calls back on: `bark`, or `bark-dev` for a development build.
    public let scheme: String
    private let settings: HQSettings
    private let session: URLSession
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var pending: Pending?
    /// Bumped by cancel, so an exchange already on its way stores nothing.
    private var cancellations = 0

    public init(settings: HQSettings, scheme: String = "bark", session: URLSession = HQUploader.defaultSession(),
                now: @escaping @Sendable () -> Date = { .now }) {
        self.settings = settings
        self.scheme = scheme
        self.session = session
        self.now = now
    }

    public static var defaultDeviceName: String {
        Host.current().localizedName ?? "Mac"
    }

    public var isPending: Bool {
        lock.withLock { pending.map { now().timeIntervalSince($0.startedAt) <= Self.lifetime } ?? false }
    }

    /// Starts a pairing, replacing any pending one, and returns the URL to open in the browser.
    public func begin(deviceName: String = HQPairing.defaultDeviceName) throws -> URL {
        guard let base = settings.baseURL else { throw HQPairingError.notConfigured }
        let nonce = try Self.randomBytes().map { String(format: "%02x", $0) }.joined()
        let verifier = Self.base64URL(try Self.randomBytes())
        lock.withLock { pending = Pending(nonce: nonce, verifier: verifier, base: base, startedAt: now()) }
        var components = URLComponents(url: base.appending(path: "bark/connect"), resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = "device=\(HQEncoding.query(deviceName))&nonce=\(nonce)"
            + "&challenge=\(Self.challenge(verifier))&scheme=\(HQEncoding.query(scheme))"
        return components.url!
    }

    /// Forgets the pending pairing: an approval that arrives after a Disconnect connects nothing.
    public func cancel() {
        lock.withLock {
            pending = nil
            cancellations += 1
        }
    }

    public func isCallback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host()?.lowercased() == Self.callbackHost
    }

    /// Checks a hq-connected callback, exchanges its code and stores the token. A callback carrying the
    /// right nonce consumes the pairing whether or not the rest of it, or the exchange, works out.
    public func complete(_ callback: URL) async throws {
        guard isCallback(callback), let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              ["", "/"].contains(callback.path()) else { throw HQPairingError.notACallback }
        func single(_ name: String) throws -> String {
            let values = items.filter { $0.name == name }
            guard values.count == 1, let value = values[0].value else { throw HQPairingError.notACallback }
            return value
        }
        let code = try single("code"), nonce = try single("nonce"), base = try single("base")

        let claimed = try claim(nonce)
        guard HQSettings.validatedBase(base) == claimed.base, settings.baseURL == claimed.base else { throw HQPairingError.baseMismatch }
        guard Self.isValidToken(code) else { throw HQPairingError.invalidCode }
        let started = lock.withLock { cancellations }
        let token = try await exchange(code, verifier: claimed.verifier, base: claimed.base)
        guard lock.withLock({ cancellations }) == started else { throw HQPairingError.noPairingPending }
        guard Self.isValidToken(token) else { throw HQPairingError.invalidToken }
        guard settings.baseURL == claimed.base else { throw HQPairingError.baseMismatch }
        try settings.storeToken(token, for: claimed.base)
    }

    private func claim(_ nonce: String) throws -> Pending {
        try lock.withLock {
            guard let current = pending else { throw HQPairingError.noPairingPending }
            guard now().timeIntervalSince(current.startedAt) <= Self.lifetime else {
                pending = nil
                throw HQPairingError.expired
            }
            guard Self.constantTimeEqual(nonce, current.nonce) else { throw HQPairingError.nonceMismatch }
            pending = nil
            return current
        }
    }

    /// One try: hq uses a code up on any attempt, so a failure means pairing again.
    private func exchange(_ code: String, verifier: String, base: URL) async throws -> String {
        var request = URLRequest(url: base.appending(path: "api/bark/token"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(HQUploader.apiVersion, forHTTPHeaderField: "Bark-API-Version")
        request.httpBody = try JSONEncoder().encode(["code": code, "verifier": verifier])
        let data: Data, status: Int
        do {
            (data, status) = try await HQUploader.send(request, in: session)
        } catch {
            throw HQError.transport(HQUploader.describe(error))
        }
        guard status == 200 else { throw HQError.server(status) }
        struct Body: Decodable { let token: String }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { throw HQError.invalidResponse("not a token response") }
        return body.token
    }

    /// Visible ASCII only, so it cannot break out of the Authorization header.
    static func isValidToken(_ token: String) -> Bool {
        (1...1024).contains(token.utf8.count) && token.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    /// RFC 7636 S256.
    static func challenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBytes() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw HQPairingError.randomFailed }
        return Data(bytes)
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

enum HQEncoding {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Percent-encodes everything but RFC 3986 unreserved characters, so `+`, `&` and `=` survive.
    static func query(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
