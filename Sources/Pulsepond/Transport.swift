@preconcurrency import Foundation

internal enum TransportResult: Sendable, Equatable {
    case response(status: Int, retryAfter: String?)
    case networkFailure
}

internal protocol PulsepondTransport: Sendable {
    func post(writeKey: String, body: Data) async -> TransportResult
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

internal final class URLSessionTransport: PulsepondTransport, @unchecked Sendable {
    private let endpoint: URL
    private let delegate: NoRedirectDelegate
    private let session: URLSession

    init(endpoint: URL) {
        self.endpoint = endpoint
        delegate = NoRedirectDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func post(writeKey: String, body: Data) async -> TransportResult {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(writeKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkFailure }
            return .response(
                status: http.statusCode,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After")
            )
        } catch {
            return .networkFailure
        }
    }
}

internal protocol PulsepondClock: Sendable {
    func nowMilliseconds() -> Int64
}

internal struct SystemPulsepondClock: PulsepondClock {
    func nowMilliseconds() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }
}

internal protocol RetryJitter: Sendable {
    func delayMilliseconds(attempt: Int) -> Int
}

internal struct SecureRetryJitter: RetryJitter {
    func delayMilliseconds(attempt: Int) -> Int {
        let ceiling = min(1_000 << (attempt - 1), 30_000)
        return Int.random(in: 0...ceiling)
    }
}

internal struct PulsepondRuntime: Sendable {
    let clock: PulsepondClock
    let transport: PulsepondTransport
    let uuid: UUIDGenerating
    let jitter: RetryJitter
}

internal func retryAfterMilliseconds(_ value: String?, nowMilliseconds: Int64) -> Int? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else { return nil }
    if trimmed.allSatisfy({ $0.isNumber }) {
        guard let seconds = Int64(trimmed) else { return 30_000 }
        return seconds >= 30 ? 30_000 : Int(seconds * 1_000)
    }
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: trimmed) else { return nil }
    let target = Int64(date.timeIntervalSince1970 * 1_000)
    return Int(max(0, min(target - nowMilliseconds, 30_000)))
}
