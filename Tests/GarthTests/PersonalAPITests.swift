import Foundation
import Testing
@testable import Garth

// MARK: - Helpers

/// Builds an unsigned JWT with the given claims (signature is irrelevant to the client).
func makeJWT(claims: [String: Any]) -> String {
    func encode(_ object: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return "\(encode(["alg": "RS256"])).\(encode(claims)).signature"
}

final class MockPersonalTokenFetcher: PersonalAccessTokenFetcher, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    private var _receivedKeys: [String] = []
    var delay: UInt64 = 0
    var lifetime: TimeInterval = 86400
    var error: Error?

    var callCount: Int { lock.withLock { _callCount } }
    var receivedKeys: [String] { lock.withLock { _receivedKeys } }

    func fetchAccessToken(apiKey: String) async throws -> PersonalAccessToken {
        let count = lock.withLock {
            _callCount += 1
            _receivedKeys.append(apiKey)
            return _callCount
        }
        if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        if let error { throw error }
        return PersonalAccessToken(
            accessToken: "token-\(count)",
            expiresAt: Date().timeIntervalSince1970 + lifetime
        )
    }
}

/// URLProtocol stub that records requests and answers from a handler.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: Handler?
    nonisolated(unsafe) private static var _requests: [URLRequest] = []

    static func reset(handler: @escaping Handler) {
        lock.withLock {
            _handler = handler
            _requests = []
        }
    }

    static var requests: [URLRequest] { lock.withLock { _requests } }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.lock.withLock { () -> Handler? in
            Self._requests.append(request)
            return Self._handler
        }
        let (status, body) = handler?(request) ?? (500, Data())
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - PersonalAccessToken

@Suite("PersonalAccessToken")
struct PersonalAccessTokenTests {
    @Test("Reads expiry from the JWT exp claim")
    func readsExpClaim() {
        let jwt = makeJWT(claims: ["exp": 1_900_000_000, "iat": 1_899_913_600])
        let token = PersonalAccessToken(jwt: jwt + "\n")
        #expect(token.expiresAt == 1_900_000_000)
        #expect(token.accessToken == jwt)
        #expect(token.authorizationHeader == "Bearer \(jwt)")
    }

    @Test("Falls back to a 24-hour lifetime when exp is unreadable")
    func fallsBackWithoutExp() {
        let now = Date(timeIntervalSince1970: 1_000)
        let token = PersonalAccessToken(jwt: "not-a-jwt", now: now)
        #expect(token.expiresAt == 1_000 + PersonalAccessToken.defaultLifetime)
    }

    @Test("Detects expiry")
    func expiry() {
        #expect(PersonalAccessToken(accessToken: "a", expiresAt: 0).isExpired)
        #expect(!PersonalAccessToken(accessToken: "a", expiresAt: Date().timeIntervalSince1970 + 60).isExpired)
    }
}

// MARK: - PersonalAPIAuthenticator

@Suite("PersonalAPIAuthenticator")
struct PersonalAPIAuthenticatorTests {
    @Test("Caches a valid token and trims the key")
    func cachesToken() async throws {
        let fetcher = MockPersonalTokenFetcher()
        let authenticator = PersonalAPIAuthenticator(apiKey: " key-123\n", fetcher: fetcher)

        let first = try await authenticator.validAccessToken()
        let second = try await authenticator.validAccessToken()

        #expect(first == second)
        #expect(fetcher.callCount == 1)
        #expect(fetcher.receivedKeys == ["key-123"])
    }

    @Test("Requests a new token when the cached one is about to expire")
    func refreshesNearExpiry() async throws {
        let fetcher = MockPersonalTokenFetcher()
        let expiring = PersonalAccessToken(accessToken: "old", expiresAt: Date().timeIntervalSince1970 + 30)
        let authenticator = PersonalAPIAuthenticator(apiKey: "k", fetcher: fetcher, initialToken: expiring)

        let token = try await authenticator.validAccessToken()

        #expect(token.accessToken == "token-1")
        #expect(fetcher.callCount == 1)
    }

    @Test("Reuses a still-valid initial token")
    func reusesInitialToken() async throws {
        let fetcher = MockPersonalTokenFetcher()
        let saved = PersonalAccessToken(accessToken: "saved", expiresAt: Date().timeIntervalSince1970 + 3600)
        let authenticator = PersonalAPIAuthenticator(apiKey: "k", fetcher: fetcher, initialToken: saved)

        #expect(try await authenticator.validAccessToken() == saved)
        #expect(fetcher.callCount == 0)
    }

    @Test("Concurrent requests share one token fetch")
    func coalescesFetches() async throws {
        let fetcher = MockPersonalTokenFetcher()
        fetcher.delay = 50_000_000
        let authenticator = PersonalAPIAuthenticator(apiKey: "k", fetcher: fetcher)

        let tokens = try await withThrowingTaskGroup(of: PersonalAccessToken.self) { group in
            for _ in 0..<10 {
                group.addTask { try await authenticator.validAccessToken() }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        #expect(fetcher.callCount == 1)
        #expect(Set(tokens.map(\.accessToken)) == ["token-1"])
    }

    @Test("invalidate forces a new fetch, and failures are not cached")
    func invalidateAndFailure() async throws {
        let fetcher = MockPersonalTokenFetcher()
        let authenticator = PersonalAPIAuthenticator(apiKey: "k", fetcher: fetcher)

        _ = try await authenticator.validAccessToken()
        await authenticator.invalidate()
        #expect(await authenticator.hasValidToken == false)

        fetcher.error = GarthError.invalidPersonalAPIKey
        await #expect(throws: GarthError.self) {
            try await authenticator.validAccessToken()
        }

        fetcher.error = nil
        #expect(try await authenticator.validAccessToken().accessToken == "token-3")
    }
}

// MARK: - Network behaviour

@Suite("Personal API requests", .serialized)
struct PersonalAPIRequestTests {
    @Test("Token exchange posts the key with the ApiKey scheme")
    func tokenExchangeRequest() async throws {
        let jwt = makeJWT(claims: ["exp": 1_900_000_000])
        StubURLProtocol.reset { _ in (200, Data(jwt.utf8)) }

        let exchanger = PersonalAPITokenExchanger(domain: "garmin.com", session: StubURLProtocol.makeSession())
        let token = try await exchanger.fetchAccessToken(apiKey: "my-key")

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString ==
            "https://personal.connectapi.garmin.com/personalapitoken-service/personal-api/personal-api-key/token")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "ApiKey my-key")
        #expect(token.accessToken == jwt)
        #expect(token.expiresAt == 1_900_000_000)
    }

    @Test("A rejected key maps to invalidPersonalAPIKey")
    func rejectedKey() async throws {
        StubURLProtocol.reset { _ in (401, Data()) }
        let exchanger = PersonalAPITokenExchanger(domain: "garmin.com", session: StubURLProtocol.makeSession())

        do {
            _ = try await exchanger.fetchAccessToken(apiKey: "bad")
            Issue.record("Expected an error")
        } catch GarthError.invalidPersonalAPIKey {
            // expected
        }
    }

    @Test("Client sends Bearer token to the personal host")
    func clientRequest() async throws {
        let jwt = makeJWT(claims: ["exp": Date().timeIntervalSince1970 + 86400])
        StubURLProtocol.reset { request in
            if request.url?.path.hasPrefix("/personalapitoken-service") == true {
                return (200, Data(jwt.utf8))
            }
            return (200, Data("[]".utf8))
        }

        let client = GarthClient(personalAPIKey: "my-key", session: StubURLProtocol.makeSession())
        #expect(client.usesPersonalAPIKey)

        _ = try await client.connectAPI("/activitylist-service/activities/search/activities?start=0&limit=5")
        _ = try await client.connectAPI("/download-service/files/activity/1")

        let requests = StubURLProtocol.requests
        #expect(requests.count == 3, "one token exchange, then two API calls")
        let apiRequest = requests[1]
        #expect(apiRequest.url?.absoluteString ==
            "https://personal.connectapi.garmin.com/activitylist-service/activities/search/activities?start=0&limit=5")
        #expect(apiRequest.value(forHTTPHeaderField: "Authorization") == "Bearer \(jwt)")
    }

    @Test("Client fetches a new token and retries once after a 401")
    func retriesAfter401() async throws {
        let calls = Counter()
        StubURLProtocol.reset { request in
            if request.url?.path.hasPrefix("/personalapitoken-service") == true {
                return (200, Data("jwt-\(calls.next())".utf8))
            }
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            return auth == "Bearer jwt-1" ? (401, Data()) : (200, Data("ok".utf8))
        }

        let client = GarthClient(personalAPIKey: "k", session: StubURLProtocol.makeSession())
        let data = try await client.connectAPI("/activity-service/activity/1")

        #expect(String(decoding: data, as: UTF8.self) == "ok")
        #expect(StubURLProtocol.requests.count == 4)
    }

    @Test("API requests use the same User-Agent as SSO login")
    func apiUserAgent() async throws {
        let jwt = makeJWT(claims: ["exp": Date().timeIntervalSince1970 + 86400])
        StubURLProtocol.reset { request in
            request.url?.path.hasPrefix("/personalapitoken-service") == true
                ? (200, Data(jwt.utf8)) : (200, Data("[]".utf8))
        }

        let client = GarthClient(personalAPIKey: "k", session: StubURLProtocol.makeSession())
        _ = try await client.connectAPI("/activity-service/activity/1")

        let apiRequest = try #require(StubURLProtocol.requests.last)
        #expect(apiRequest.value(forHTTPHeaderField: "User-Agent") == "com.garmin.android.apps.connectmobile")
    }

    @Test("OAuth-only operations throw for a personal API key client")
    func oauthOnlyOperations() async throws {
        let client = GarthClient(personalAPIKey: "k", session: StubURLProtocol.makeSession())
        #expect(await client.tokenManager == nil)

        await #expect(throws: GarthError.self) { try await client.getTokenStatus() }
        await #expect(throws: GarthError.self) { try await client.refreshToken() }
        try await client.logout()
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

// MARK: - OAuth consumer and User-Agent

@Suite("OAuthConsumer")
struct OAuthConsumerTests {
    @Test("Embedded consumer is present")
    func embeddedDefault() {
        #expect(!OAuthConsumer.default.key.isEmpty)
        #expect(!OAuthConsumer.default.secret.isEmpty)
    }

    @Test("Loads oauth_consumer.json from a file URL")
    func loadsFromFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("oauth_consumer-\(UUID().uuidString).json")
        try Data(#"{"consumer_key":"k","consumer_secret":"s"}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(try await OAuthConsumer.load(from: url) == OAuthConsumer(key: "k", secret: "s"))
    }
}
