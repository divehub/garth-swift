import Foundation

/// Main client for interacting with Garmin Connect API.
/// Handles authentication, token management, and API requests with automatic token refresh.
public actor GarthClient {
    /// The Garmin domain (e.g., "garmin.com" or "garmin.cn")
    public let domain: String

    /// Optional base URL override for Connect API requests.
    public let connectAPIBaseURL: URL?

    /// Token manager for handling OAuth token lifecycle.
    /// `nil` when the client authenticates with a personal API key.
    public let tokenManager: TokenManager?

    /// Personal API key authenticator.
    /// `nil` when the client authenticates with OAuth tokens.
    public let personalAPIAuthenticator: PersonalAPIAuthenticator?

    /// Whether the client authenticates with a personal API key.
    public nonisolated var usesPersonalAPIKey: Bool {
        personalAPIAuthenticator != nil
    }

    /// URLSession for network requests
    private let session: URLSession

    /// User-Agent header value (mimics official Garmin app; same value as SSO login)
    private let userAgent = GarminUserAgent.connectMobile

    /// Request timeout in seconds
    public var timeout: TimeInterval = 10

    /// Creates a new GarthClient.
    /// - Parameters:
    ///   - domain: The Garmin domain to use. Defaults to "garmin.com".
    ///   - keychainManager: Keychain manager for token storage. Defaults to shared instance.
    ///   - session: URLSession for network requests. Defaults to shared session.
    ///   - consumerKey: OAuth consumer key for token exchange. Defaults to the embedded consumer.
    ///   - consumerSecret: OAuth consumer secret for token exchange. Defaults to the embedded consumer.
    public init(
        domain: String = "garmin.com",
        keychainManager: KeychainManager = .shared,
        session: URLSession = .shared,
        consumerKey: String = OAuthConsumer.default.key,
        consumerSecret: String = OAuthConsumer.default.secret,
        connectAPIBaseURL: URL? = nil
    ) {
        self.domain = domain
        self.session = session
        self.connectAPIBaseURL = connectAPIBaseURL

        let tokenExchanger = OAuthTokenExchanger(
            domain: domain,
            consumerKey: consumerKey,
            consumerSecret: consumerSecret,
            session: session,
            connectAPIBaseURL: connectAPIBaseURL
        )

        self.tokenManager = TokenManager(
            keychainManager: keychainManager,
            tokenExchanger: tokenExchanger
        )
        self.personalAPIAuthenticator = nil
    }

    /// Creates a GarthClient with an existing TokenManager.
    /// - Parameters:
    ///   - domain: The Garmin domain to use.
    ///   - tokenManager: Pre-configured token manager.
    ///   - session: URLSession for network requests.
    public init(
        domain: String = "garmin.com",
        tokenManager: TokenManager,
        session: URLSession = .shared,
        connectAPIBaseURL: URL? = nil
    ) {
        self.domain = domain
        self.tokenManager = tokenManager
        self.personalAPIAuthenticator = nil
        self.session = session
        self.connectAPIBaseURL = connectAPIBaseURL
    }

    /// Creates a GarthClient that authenticates with a Garmin Connect personal API key.
    ///
    /// The key is exchanged for a 24-hour access token, which is requested again
    /// when it expires. Requests go to the personal Connect API host
    /// (`personal.connectapi.<domain>`), which offers a read-only subset of the
    /// Connect API, including activity lists and original activity file downloads.
    /// - Parameters:
    ///   - personalAPIKey: The key created at Garmin Connect > Settings > Personal API Token.
    ///   - domain: The Garmin domain to use. Defaults to "garmin.com".
    ///   - session: URLSession for network requests.
    ///   - connectAPIBaseURL: Base URL override. Defaults to `https://personal.connectapi.<domain>`.
    ///   - initialToken: A previously issued access token to reuse while it is valid.
    public init(
        personalAPIKey: String,
        domain: String = "garmin.com",
        session: URLSession = .shared,
        connectAPIBaseURL: URL? = nil,
        initialToken: PersonalAccessToken? = nil
    ) {
        let baseURL = connectAPIBaseURL ?? PersonalAPI.baseURL(domain: domain)
        let fetcher = PersonalAPITokenExchanger(baseURL: baseURL, session: session)
        self.init(
            personalAPIAuthenticator: PersonalAPIAuthenticator(
                apiKey: personalAPIKey,
                fetcher: fetcher,
                initialToken: initialToken
            ),
            domain: domain,
            session: session,
            connectAPIBaseURL: baseURL
        )
    }

    /// Creates a GarthClient with an existing personal API authenticator.
    /// - Parameters:
    ///   - personalAPIAuthenticator: Pre-configured authenticator.
    ///   - domain: The Garmin domain to use.
    ///   - session: URLSession for network requests.
    ///   - connectAPIBaseURL: Base URL override. Defaults to `https://personal.connectapi.<domain>`.
    public init(
        personalAPIAuthenticator: PersonalAPIAuthenticator,
        domain: String = "garmin.com",
        session: URLSession = .shared,
        connectAPIBaseURL: URL? = nil
    ) {
        self.domain = domain
        self.tokenManager = nil
        self.personalAPIAuthenticator = personalAPIAuthenticator
        self.session = session
        self.connectAPIBaseURL = connectAPIBaseURL ?? PersonalAPI.baseURL(domain: domain)
    }

    // MARK: - Authentication Status

    /// Checks if the client is authenticated (has valid tokens).
    /// With a personal API key, this reports whether a valid access token is cached.
    public func isAuthenticated() async throws -> Bool {
        if let authenticator = personalAPIAuthenticator {
            return await authenticator.hasValidToken
        }
        return try await oauthTokenManager("Token status").hasValidOAuth2Token()
    }

    /// Returns the current OAuth token status.
    /// - Throws: `GarthError.unsupportedWithPersonalAPIKey` for a personal API key client.
    public func getTokenStatus() async throws -> TokenManager.TokenStatus {
        try await oauthTokenManager("OAuth token status").getTokenStatus()
    }

    // MARK: - Token Management

    /// Saves tokens after successful login.
    /// Call this after completing the SSO login flow to persist tokens.
    public func saveTokens(oauth1Token: OAuth1Token, oauth2Token: OAuth2Token) async throws {
        try await oauthTokenManager("Saving OAuth tokens")
            .saveTokens(oauth1Token: oauth1Token, oauth2Token: oauth2Token)
    }

    /// Clears all stored tokens (logout).
    /// With a personal API key, this drops the cached access token; the key itself
    /// is not stored by the client.
    public func logout() async throws {
        if let authenticator = personalAPIAuthenticator {
            await authenticator.invalidate()
            return
        }
        try await oauthTokenManager("Logout").clearTokens()
    }

    /// Forces a refresh of the OAuth2 token.
    @discardableResult
    public func refreshToken() async throws -> OAuth2Token {
        try await oauthTokenManager("OAuth2 token refresh").refreshOAuth2Token()
    }

    private func oauthTokenManager(_ operation: String) throws -> TokenManager {
        guard let tokenManager else {
            throw GarthError.unsupportedWithPersonalAPIKey(operation)
        }
        return tokenManager
    }

    private func authorizationHeader() async throws -> String {
        if let authenticator = personalAPIAuthenticator {
            return try await authenticator.validAccessToken().authorizationHeader
        }
        return try await oauthTokenManager("API request").getValidOAuth2Token().authorizationHeader
    }

    // MARK: - API Requests

    /// Makes an authenticated request to the Garmin Connect API.
    /// Automatically refreshes the OAuth2 token, or the personal API access token, if expired.
    /// - Parameters:
    ///   - method: HTTP method (GET, POST, PUT, DELETE, etc.)
    ///   - subdomain: API subdomain (e.g., "connectapi", "connect")
    ///   - path: API path (e.g., "/userprofile-service/socialProfile")
    ///   - body: Optional request body data
    ///   - additionalHeaders: Optional additional headers
    /// - Returns: Tuple of (Data, HTTPURLResponse)
    public func request(
        method: String,
        subdomain: String,
        path: String,
        body: Data? = nil,
        additionalHeaders: [String: String]? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await send(
            method: method,
            subdomain: subdomain,
            path: path,
            body: body,
            additionalHeaders: additionalHeaders,
            authorization: try await authorizationHeader()
        )

        // A personal API access token can be revoked before it expires (for
        // example when its key is replaced). Fetch a new one and retry once.
        if response.statusCode == 401, let authenticator = personalAPIAuthenticator {
            await authenticator.invalidate()
            let retried = try await send(
                method: method,
                subdomain: subdomain,
                path: path,
                body: body,
                additionalHeaders: additionalHeaders,
                authorization: try await authenticator.validAccessToken().authorizationHeader
            )
            return try validate(retried)
        }

        return try validate((data, response))
    }

    private func send(
        method: String,
        subdomain: String,
        path: String,
        body: Data?,
        additionalHeaders: [String: String]?,
        authorization: String
    ) async throws -> (Data, HTTPURLResponse) {
        let url: URL
        if subdomain == "connectapi", let baseURL = connectAPIBaseURL {
            url = try resolveConnectAPIURL(baseURL: baseURL, path: path)
        } else {
            let urlString = "https://\(subdomain).\(domain)\(path)"
            guard let resolvedURL = URL(string: urlString) else {
                throw GarthError.tokenExchangeFailed("Invalid URL: \(urlString)")
            }
            url = resolvedURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")

        if let body = body {
            request.httpBody = body
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        if let headers = additionalHeaders {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GarthError.invalidResponse
        }

        return (data, httpResponse)
    }

    private func validate(_ result: (Data, HTTPURLResponse)) throws -> (Data, HTTPURLResponse) {
        let (data, httpResponse) = result
        guard (200...299).contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8)
            throw GarthError.httpError(statusCode: httpResponse.statusCode, message: message)
        }
        return result
    }

    /// Makes a GET request to the Connect API.
    public func connectAPI(_ path: String) async throws -> Data {
        let (data, _) = try await request(method: "GET", subdomain: "connectapi", path: path)
        return data
    }

    /// Makes a GET request and decodes the response as JSON.
    public func connectAPI<T: Decodable>(_ path: String, responseType: T.Type) async throws -> T {
        let data = try await connectAPI(path)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    /// Makes a POST request to the Connect API.
    public func postConnectAPI(_ path: String, body: Data) async throws -> Data {
        let (data, _) = try await request(method: "POST", subdomain: "connectapi", path: path, body: body)
        return data
    }

    /// Makes a PUT request to the Connect API.
    public func putConnectAPI(_ path: String, body: Data) async throws -> Data {
        let (data, _) = try await request(method: "PUT", subdomain: "connectapi", path: path, body: body)
        return data
    }

    /// Makes a DELETE request to the Connect API.
    public func deleteConnectAPI(_ path: String) async throws -> Data {
        let (data, _) = try await request(method: "DELETE", subdomain: "connectapi", path: path)
        return data
    }

    private func resolveConnectAPIURL(baseURL: URL, path: String) throws -> URL {
        let relativePath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let normalizedBaseURL = normalizedBaseURL(baseURL)

        guard let relativeComponents = URLComponents(string: relativePath),
              let relativeURL = URL(string: relativeComponents.path, relativeTo: normalizedBaseURL),
              var components = URLComponents(url: relativeURL, resolvingAgainstBaseURL: true) else {
            throw GarthError.tokenExchangeFailed("Invalid URL: \(baseURL.absoluteString)\(path)")
        }

        components.queryItems = relativeComponents.queryItems

        guard let url = components.url else {
            throw GarthError.tokenExchangeFailed("Invalid URL: \(baseURL.absoluteString)\(path)")
        }

        return url
    }

    private func normalizedBaseURL(_ baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }

        if !components.path.hasSuffix("/") {
            components.path += "/"
        }

        return components.url ?? baseURL
    }
}

// MARK: - Convenience Extensions

extension GarthClient {
    /// Fetches the user's social profile.
    public func getUserProfile() async throws -> Data {
        try await connectAPI("/userprofile-service/socialProfile")
    }

    /// Fetches daily stress statistics for a date range.
    public func getStressStats(from startDate: String, to endDate: String) async throws -> Data {
        try await connectAPI("/usersummary-service/stats/stress/daily/\(startDate)/\(endDate)")
    }
}
