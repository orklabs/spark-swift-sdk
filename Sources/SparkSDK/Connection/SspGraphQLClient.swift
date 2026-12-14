import Foundation

/// `Sendable` wrapper around an unstructured GraphQL JSON response.
///
/// `[String: Any]` is not `Sendable` because `Any` cannot be checked for thread safety
/// at compile time. The underlying value here is produced by `JSONSerialization` from
/// an immutable `Data` buffer, so it is effectively safe to share across actors —
/// hence `@unchecked Sendable`.
struct GraphQLResponse: @unchecked Sendable {
    let data: [String: Any]

    subscript(key: String) -> Any? { data[key] }
}

final class SspGraphQLClient: Sendable {
    private let session: URLSession
    private let sspURL: String
    private let allowsPlaintext: Bool
    private let getToken: @Sendable () async throws -> String
    private let invalidateToken: @Sendable (_ token: String) async -> Void

    init(
        session: URLSession,
        sspURL: String,
        allowsPlaintext: Bool = false,
        getToken: @escaping @Sendable () async throws -> String,
        invalidateToken: @escaping @Sendable (_ token: String) async -> Void = { _ in }
    ) {
        self.session = session
        self.sspURL = sspURL
        self.allowsPlaintext = allowsPlaintext
        self.getToken = getToken
        self.invalidateToken = invalidateToken
    }

    /// - Parameter retry: How a failed delivery is sent again. A refused session is always sent
    ///   again once, under a fresh one: the SSP runs nothing for a session it refuses.
    func executeRaw(
        query: String,
        variables: [String: any Sendable]? = nil,
        retry: SspRetry = .standard
    ) async throws -> [String: Any] {
        let token = try await getToken()
        do {
            return try await execute(token: token, query: query, variables: variables, retry: retry)
        } catch let error as SparkError where Self.isAuthFailure(error) {
            // The SSP no longer honours the cached session (it stays "valid" by its own
            // `valid_until` for hours): drop it and retry ONCE with a fresh one, instead of
            // failing every SSP call — fee quotes, coop exits, invoices — until the process restarts.
            await invalidateToken(token)
            let freshToken = try await getToken()
            return try await execute(token: freshToken, query: query, variables: variables, retry: retry)
        }
    }

    /// One delivery of a mutation the SSP must get at most once a call, such as a Lightning send,
    /// whose caller asks again itself: no transport retry on HTTP 502, 503 or 504 or a failed
    /// connection, since the SSP may have run a copy whose answer was lost. A session the SSP
    /// refuses is dropped, for the next call to sign in afresh, and the call fails without a
    /// second copy. Other GraphQL errors throw `SspGraphQLError`, with the SSP's name for them.
    func executeOnce(query: String, variables: [String: any Sendable]?) async throws -> [String: Any] {
        let token = try await getToken()
        do {
            return try await executeGraphQL(
                session: session, url: sspURL, token: token, query: query, variables: variables,
                retry: .once, namingErrors: true, allowsPlaintext: allowsPlaintext
            ).data
        } catch let error as SparkError where Self.isAuthFailure(error) {
            await invalidateToken(token)
            throw error
        } catch let error as SspGraphQLError where Self.isAuthFailure(.graphqlError(error.messages)) {
            // A refused session says nothing of the mutation, whatever the SSP names it.
            await invalidateToken(token)
            throw SparkError.graphqlError(error.messages)
        }
    }

    private func execute(
        token: String,
        query: String,
        variables: [String: any Sendable]?,
        retry: SspRetry
    ) async throws -> [String: Any] {
        try await executeGraphQL(
            session: session,
            url: sspURL,
            token: token,
            query: query,
            variables: variables,
            retry: retry,
            allowsPlaintext: allowsPlaintext
        ).data
    }

    /// An HTTP 401/403, or a GraphQL error that names authentication. A false positive only
    /// costs one re-authentication and one retry.
    static func isAuthFailure(_ error: SparkError) -> Bool {
        guard case .graphqlError(let message) = error else { return false }
        let m = message.lowercased()
        return ["http 401", "http 403", "unauthenticated", "unauthorized", "not authorized",
                "authentication", "invalid token", "expired token", "token expired"]
            .contains { m.contains($0) }
    }
}

/// How SSP requests are retried: the reference SDK's fetch wrapper — up to 5 more attempts, 1 s
/// doubling to 10 s between them, on HTTP 502, 503 and 504 and on a connection that failed, but
/// not on a timeout or a cancellation. Mutations are retried too; the ones that move funds are
/// keyed by the transfer they pay from, and the SSP answers a repeat with its first answer.
struct SspRetry: Sendable {
    var maxRetries = 5
    var baseDelay: Duration = .seconds(1)
    var maxDelay: Duration = .seconds(10)

    static let standard = SspRetry()
    /// One attempt: for calls whose caller asks again itself.
    static let once = SspRetry(maxRetries: 0)
    static let retryableStatusCodes: Set<Int> = [502, 503, 504]
    /// Network/transport errors worth retrying. `.secureConnectionFailed` (`-1200`) covers transient
    /// TLS handshake drops (e.g. Wi-Fi/cellular switches); certificate validation errors have
    /// distinct codes (`.serverCertificateUntrusted`, `.serverCertificateHasBadDate`, etc.) and are
    /// intentionally excluded.
    static let retryableErrors: Set<URLError.Code> = [
        .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
        .dnsLookupFailed, .resourceUnavailable, .badServerResponse, .secureConnectionFailed,
    ]

    func delay(afterAttempt attempt: Int) -> Duration {
        min(baseDelay * (1 << min(attempt, 20)), maxDelay)
    }

    /// `send`, repeated per the policy. A retryable status on the last attempt is returned as is.
    func run(_ send: () async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            do {
                let (data, response) = try await send()
                if let status = (response as? HTTPURLResponse)?.statusCode,
                   Self.retryableStatusCodes.contains(status), attempt < maxRetries {
                    try await Task.sleep(for: delay(afterAttempt: attempt))
                    attempt += 1
                    continue
                }
                return (data, response)
            } catch let error as URLError where Self.retryableErrors.contains(error.code) && attempt < maxRetries {
                try await Task.sleep(for: delay(afterAttempt: attempt))
                attempt += 1
            }
        }
    }
}

/// GraphQL errors the SSP answered a call with, and the name it gave the first of them
/// (`extensions.error_name`), by which the reference SDK tells a refusal from a failure.
struct SspGraphQLError: Swift.Error, CustomStringConvertible {
    let messages: String
    let name: String?

    var description: String {
        name.map { "\($0): \(messages)" } ?? messages
    }
}

/// - Parameter namingErrors: GraphQL errors throw `SspGraphQLError`, keeping the SSP's name for
///   them, instead of `SparkError.graphqlError`.
/// - Parameter allowsPlaintext: Whether an `http://` SSP URL is permitted (never on mainnet).
func executeGraphQL(
    session: URLSession,
    url: String,
    token: String?,
    query: String,
    variables: [String: any Sendable]?,
    retry: SspRetry = .standard,
    namingErrors: Bool = false,
    allowsPlaintext: Bool = false
) async throws -> GraphQLResponse {
    guard let requestURL = URL(string: url),
          let scheme = requestURL.scheme?.lowercased(),
          let host = requestURL.host, !host.isEmpty else {
        throw SparkError.graphqlError("Invalid URL: \(url)")
    }
    guard scheme == "https" || (scheme == "http" && allowsPlaintext) else {
        throw SparkError.invalidArgument("SSP \(url) must be reached over https")
    }

    var request = URLRequest(url: requestURL)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    var body: [String: Any] = ["query": query]
    if let variables {
        body["variables"] = variables
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await retry.run { try await session.data(for: request) }

    guard let httpResponse = response as? HTTPURLResponse,
          (200...299).contains(httpResponse.statusCode) else {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        throw SparkError.graphqlError("HTTP \(statusCode)")
    }

    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw SparkError.graphqlError("Invalid JSON response")
    }

    if let errors = json["errors"] as? [[String: Any]], !errors.isEmpty {
        let messages = errors.compactMap { $0["message"] as? String }.joined(separator: "; ")
        if namingErrors {
            let name = (errors[0]["extensions"] as? [String: Any])?["error_name"] as? String
            throw SspGraphQLError(messages: messages, name: name?.isEmpty == false ? name : nil)
        }
        throw SparkError.graphqlError(messages)
    }

    guard let resultData = json["data"] as? [String: Any] else {
        throw SparkError.graphqlError("No data in response")
    }

    return GraphQLResponse(data: resultData)
}

/// An SSP `CurrencyAmount` (`original_value` in `original_unit`) in sats.
enum SspCurrencyAmount {
    /// SATOSHI as is, MILLISATOSHI rounded up to whole sats; any other unit, a missing field or a
    /// negative value is refused, as the reference SDK refuses a fee estimate in another unit.
    static func sats(_ amount: [String: Any]?, field: String) throws -> Int64 {
        guard let amount,
              let value = amount["original_value"] as? Int64, value >= 0,
              let unit = amount["original_unit"] as? String else {
            throw SparkError.invalidResponse("SSP \(field) is missing or malformed")
        }
        switch unit {
        case "SATOSHI":
            return value
        case "MILLISATOSHI":
            return value / 1000 + (value % 1000 == 0 ? 0 : 1)
        default:
            throw SparkError.invalidResponse("SSP \(field) is in an unsupported unit: \(unit)")
        }
    }
}
