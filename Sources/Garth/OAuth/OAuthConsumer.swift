import Foundation

/// OAuth 1.0a consumer credentials of the Garmin Connect mobile app.
///
/// The SSO login and the OAuth1 to OAuth2 exchange are signed with these
/// credentials. Python garth published them at
/// `https://thegarth.s3.amazonaws.com/oauth_consumer.json`; garth is deprecated,
/// so a copy is embedded here and no network fetch is needed. Pass your own
/// consumer, or load one with ``load(from:session:)``, if Garmin rotates them.
public struct OAuthConsumer: Codable, Equatable, Sendable {
    public let key: String
    public let secret: String

    public init(key: String, secret: String) {
        self.key = key
        self.secret = secret
    }

    /// The embedded Garmin Connect mobile app consumer
    /// (copied from garth's `oauth_consumer.json`).
    public static let `default` = OAuthConsumer(
        key: "fc3e99d2-118c-44b8-8ae3-03370dde24c0",
        secret: "E08WAR897WEy2knn7aFBrvegVAf0AFdWBBF"
    )

    /// Loads consumer credentials from an `oauth_consumer.json`-style document
    /// (`{"consumer_key": ..., "consumer_secret": ...}`) at a remote or file URL.
    public static func load(from url: URL, session: URLSession = .shared) async throws -> OAuthConsumer {
        let data: Data
        if url.isFileURL {
            data = try Data(contentsOf: url)
        } else {
            let (remoteData, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw GarthError.httpError(
                    statusCode: http.statusCode,
                    message: String(data: remoteData, encoding: .utf8)
                )
            }
            data = remoteData
        }

        do {
            return try JSONDecoder().decode(OAuthConsumer.self, from: data)
        } catch {
            throw GarthError.parsingError(error)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case key = "consumer_key"
        case secret = "consumer_secret"
    }
}

/// User-Agent sent to Garmin, matching the Connect mobile app.
///
/// Garmin's Cloudflare setup blocks garth's former iOS value (`GCM-iOS-5.7.2.1`)
/// on SSO; every request uses this one value.
enum GarminUserAgent {
    static let connectMobile = "com.garmin.android.apps.connectmobile"
}
