import Foundation
import os

final class GroqClient: @unchecked Sendable {
    private let session: URLSession
    private let apiKeyProvider: @Sendable () -> String?
    private let maxRetries = 2
    private let backoffIntervals: [TimeInterval] = [1.0, 3.0]

    init(keychainManager: KeychainManager) {
        self.session = Self.makeSession()
        self.apiKeyProvider = { keychainManager.getAPIKey() }
    }

    /// Uses an in-memory credential without reading or writing Keychain. This is
    /// intentionally used by "Test Connection" so testing an edited/invalid key
    /// can never replace the user's last known-good saved credential.
    init(apiKey: String) {
        let normalizedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = Self.makeSession()
        self.apiKeyProvider = { normalizedKey.isEmpty ? nil : normalizedKey }
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        // Bounds the whole request, upload included. A 5-minute dictation is
        // ~9.6 MB of WAV, which needs ~80s on a 1 Mbps uplink.
        config.timeoutIntervalForResource = 180
        // Fail at once when the Mac is offline. Waiting for a connection held
        // every request for the whole resource timeout, three attempts in a
        // row: a dictation sat on "Refining" for about nine minutes before
        // the raw transcript was inserted, and Whisper took as long to say
        // there is no internet.
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    /// Errors that say the Mac has no route to the internet at all. A retry a
    /// second or three later only delays the fallback, so these are not
    /// retried. Other network errors (a dropped connection, a timeout) are.
    private static func isOffline(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    /// When the last answer came in.
    private let lastUsed = OSAllocatedUnfairLock(initialState: Date.distantPast)
    /// After this long without a request, the connection may have been closed.
    private static let connectionLifetime: TimeInterval = 45

    /// Opens the connection to Groq when the last one has gone, so that the
    /// next request does not wait for it. Call it as a recording starts.
    /// Carries no key and no user data; Groq answers with an error, which is
    /// all that is needed.
    func warmUp() async {
        guard let url = URL(string: Constants.API.modelsEndpoint),
              Date().timeIntervalSince(lastUsed.withLock { $0 }) > Self.connectionLifetime else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        let start = Date()
        guard (try? await session.data(for: request)) != nil else { return }
        lastUsed.withLock { $0 = Date() }
        Log.api.notice("Connection to Groq opened in \(Int(Date().timeIntervalSince(start) * 1000), privacy: .public)ms")
    }

    /// `URLSession.data(for:)` honours `Task.isCancelled`, so wrapping callers
    /// in a `Task` + calling `task.cancel()` cleanly aborts the request.
    func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty else {
            throw APIError.noAPIKey
        }

        var mutableRequest = request
        mutableRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        // Non-sensitive request identity for logging: method + endpoint path only.
        // Never log the Authorization header, request body, or response payload.
        let method = request.httpMethod ?? "POST"
        let path = request.url?.path ?? "?"

        var lastError: Error = APIError.invalidResponse

        for attempt in 0...maxRetries {
            try Task.checkCancellation()
            let start = Date()
            do {
                let (data, response) = try await session.data(for: mutableRequest)

                guard let httpResponse = response as? HTTPURLResponse else {
                    throw APIError.invalidResponse
                }

                lastUsed.withLock { $0 = Date() }
                let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                switch httpResponse.statusCode {
                case 200...299:
                    Log.api.notice("\(method, privacy: .public) \(path, privacy: .public) → \(httpResponse.statusCode, privacy: .public) in \(elapsedMs, privacy: .public)ms (attempt \(attempt + 1, privacy: .public))")
                    // Groq reports its quota in response headers. A slow 200 (as
                    // opposed to a 429) is how an account near its audio-seconds
                    // allowance behaves, so the numbers below are the difference
                    // between "the service is throttling us" and "we are slow".
                    let quotaHeaders = [
                        "x-ratelimit-limit-audio-seconds", "x-ratelimit-remaining-audio-seconds",
                        "x-ratelimit-reset-audio-seconds", "x-ratelimit-limit-requests",
                        "x-ratelimit-remaining-requests", "x-ratelimit-reset-requests",
                        "retry-after", "x-groq-region",
                    ]
                    let quota = quotaHeaders.compactMap { name -> String? in
                        guard let value = httpResponse.value(forHTTPHeaderField: name) else { return nil }
                        return "\(name.replacingOccurrences(of: "x-ratelimit-", with: ""))=\(value)"
                    }
                    if !quota.isEmpty {
                        Log.api.notice("\(path, privacy: .public) quota: \(quota.joined(separator: " "), privacy: .public)")
                    }
                    return (data, httpResponse)
                case 401:
                    Log.api.error("\(method, privacy: .public) \(path, privacy: .public) → 401 unauthorized (check API key)")
                    throw APIError.unauthorized
                case 429:
                    let retryAfter = Self.parseRetryAfter(httpResponse.value(forHTTPHeaderField: "Retry-After"))
                    if attempt < maxRetries {
                        let delay = retryAfter ?? backoffIntervals[min(attempt, backoffIntervals.count - 1)]
                        Log.api.notice("\(path, privacy: .public) → 429 rate limited; retrying in \(delay, privacy: .public)s")
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        continue
                    }
                    Log.api.error("\(path, privacy: .public) → 429 rate limited; retries exhausted")
                    throw APIError.rateLimited(retryAfter: retryAfter)
                case 500, 502, 503:
                    if attempt < maxRetries {
                        let delay = backoffIntervals[min(attempt, backoffIntervals.count - 1)]
                        Log.api.notice("\(path, privacy: .public) → \(httpResponse.statusCode, privacy: .public); retrying in \(delay, privacy: .public)s")
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        continue
                    }
                    Log.api.error("\(path, privacy: .public) → \(httpResponse.statusCode, privacy: .public); retries exhausted")
                    throw APIError.serverError(statusCode: httpResponse.statusCode)
                default:
                    Log.api.error("\(method, privacy: .public) \(path, privacy: .public) → \(httpResponse.statusCode, privacy: .public)")
                    throw APIError.serverError(statusCode: httpResponse.statusCode)
                }
            } catch is CancellationError {
                throw APIError.cancelled
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw APIError.cancelled
            } catch let error as APIError {
                throw error
            } catch {
                if Self.isOffline(error) {
                    Log.api.error("\(path, privacy: .public) offline: \(error.localizedDescription, privacy: .public); not retried")
                    throw APIError.networkError(error)
                }
                if attempt < maxRetries {
                    let delay = backoffIntervals[min(attempt, backoffIntervals.count - 1)]
                    Log.api.notice("\(path, privacy: .public) network error: \(error.localizedDescription, privacy: .public); retrying in \(delay, privacy: .public)s")
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    lastError = error
                    continue
                }
                Log.api.error("\(path, privacy: .public) network error: \(error.localizedDescription, privacy: .public); retries exhausted")
                throw APIError.networkError(error)
            }
        }

        throw APIError.networkError(lastError)
    }

    /// Parses the `Retry-After` header. Supports both numeric-seconds form and
    /// the RFC 7231 HTTP-date form. Result clamped to [0, 60] seconds.
    static func parseRetryAfter(_ header: String?) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !header.isEmpty else { return nil }

        if let seconds = TimeInterval(header) {
            return max(0, min(60, seconds))
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        // RFC 7231 IMF-fixdate format
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for fmt in formats {
            formatter.dateFormat = fmt
            if let date = formatter.date(from: header) {
                let delta = date.timeIntervalSinceNow
                return max(0, min(60, delta))
            }
        }
        return nil
    }
}
