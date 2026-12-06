import Foundation

/// Short-lived access token issued for a Garmin Connect personal API key.
///
/// Garmin returns the token as a bare JWT. It is valid for 24 hours, or until
/// the API key expires or is deleted, and it cannot be refreshed: a new one is
/// requested with the API key instead.
public struct PersonalAccessToken: Codable, Equatable, Sendable {
    /// The JWT sent as a Bearer token on API requests.
    public let accessToken: String

    /// Unix timestamp when the token expires.
    public let expiresAt: TimeInterval

    /// Lifetime assumed when the JWT carries no readable `exp` claim.
    public static let defaultLifetime: TimeInterval = 24 * 60 * 60

    public init(accessToken: String, expiresAt: TimeInterval) {
        self.accessToken = accessToken
        self.expiresAt = expiresAt
    }

    /// Creates a token from a JWT, reading its expiry from the `exp` claim.
    /// - Parameters:
    ///   - jwt: The JWT returned by the token endpoint.
    ///   - now: The current time, used when the JWT has no `exp` claim.
    public init(jwt: String, now: Date = Date()) {
        let trimmed = jwt.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessToken = trimmed
        self.expiresAt = Self.expiry(ofJWT: trimmed)
            ?? now.timeIntervalSince1970 + Self.defaultLifetime
    }

    /// Whether the token has expired.
    public var isExpired: Bool {
        Date().timeIntervalSince1970 >= expiresAt
    }

    /// Date when the token expires.
    public var expirationDate: Date {
        Date(timeIntervalSince1970: expiresAt)
    }

    /// The Authorization header value.
    public var authorizationHeader: String {
        "Bearer \(accessToken)"
    }

    static func expiry(ofJWT jwt: String) -> TimeInterval? {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else { return nil }

        var payload = segments[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)

        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? NSNumber else {
            return nil
        }
        return exp.doubleValue
    }
}

/// Exchanges a personal API key for an access token.
public protocol PersonalAccessTokenFetcher: Sendable {
    func fetchAccessToken(apiKey: String) async throws -> PersonalAccessToken
}

/// Calls Garmin's personal API token endpoint.
public struct PersonalAPITokenExchanger: PersonalAccessTokenFetcher {
    /// Base URL of the personal Connect API, e.g. `https://personal.connectapi.garmin.com`.
    public let baseURL: URL

    private let session: URLSession
    private let timeout: TimeInterval

    static let tokenPath = "personalapitoken-service/personal-api/personal-api-key/token"

    public init(baseURL: URL, session: URLSession = .shared, timeout: TimeInterval = 10) {
        self.baseURL = baseURL
        self.session = session
        self.timeout = timeout
    }

    public init(domain: String = "garmin.com", session: URLSession = .shared) {
        self.init(baseURL: PersonalAPI.baseURL(domain: domain), session: session)
    }

    public func fetchAccessToken(apiKey: String) async throws -> PersonalAccessToken {
        let url = baseURL.appendingPathComponent(Self.tokenPath)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("ApiKey \(apiKey)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw GarthError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GarthError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                throw GarthError.invalidPersonalAPIKey
            }
            let message = String(data: data, encoding: .utf8)
            throw GarthError.httpError(statusCode: httpResponse.statusCode, message: message)
        }

        guard let jwt = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !jwt.isEmpty else {
            throw GarthError.tokenExchangeFailed("Empty personal API access token")
        }

        return PersonalAccessToken(jwt: jwt)
    }
}

/// Holds a personal API key and keeps a valid access token for it.
///
/// Access tokens are cached in memory and requested again shortly before they
/// expire. Concurrent requests for a new token share one network call.
public actor PersonalAPIAuthenticator {
    private let apiKey: String
    private let fetcher: PersonalAccessTokenFetcher
    private var cachedToken: PersonalAccessToken?
    private var fetchTask: Task<PersonalAccessToken, Error>?

    /// Seconds before expiry at which a new token is requested.
    public var refreshBuffer: TimeInterval = 60

    /// - Parameters:
    ///   - apiKey: The personal API key created in Garmin Connect settings.
    ///   - fetcher: Exchanges the key for access tokens.
    ///   - initialToken: A previously issued token to reuse while it is valid.
    public init(
        apiKey: String,
        fetcher: PersonalAccessTokenFetcher,
        initialToken: PersonalAccessToken? = nil
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fetcher = fetcher
        self.cachedToken = initialToken
    }

    /// The cached token, if any, without contacting the server.
    public var currentToken: PersonalAccessToken? {
        cachedToken
    }

    /// Whether a cached, unexpired token is available.
    public var hasValidToken: Bool {
        guard let token = cachedToken else { return false }
        return !token.isExpired
    }

    /// Returns a valid access token, requesting a new one if needed.
    public func validAccessToken() async throws -> PersonalAccessToken {
        if let token = cachedToken,
           Date().timeIntervalSince1970 < token.expiresAt - refreshBuffer {
            return token
        }
        return try await refreshAccessToken()
    }

    /// Requests a new access token from the server.
    @discardableResult
    public func refreshAccessToken() async throws -> PersonalAccessToken {
        if let existing = fetchTask {
            return try await existing.value
        }

        let apiKey = self.apiKey
        let fetcher = self.fetcher
        let task = Task<PersonalAccessToken, Error> {
            try await fetcher.fetchAccessToken(apiKey: apiKey)
        }
        fetchTask = task

        do {
            let token = try await task.value
            cachedToken = token
            fetchTask = nil
            return token
        } catch {
            fetchTask = nil
            throw error
        }
    }

    /// Drops the cached token, so the next request fetches a new one.
    public func invalidate() {
        cachedToken = nil
    }
}

/// Constants for the Garmin Connect personal API.
public enum PersonalAPI {
    /// The personal Connect API host for a Garmin domain,
    /// e.g. `https://personal.connectapi.garmin.com`.
    public static func baseURL(domain: String = "garmin.com") -> URL {
        URL(string: "https://personal.connectapi.\(domain)")!
    }
}
