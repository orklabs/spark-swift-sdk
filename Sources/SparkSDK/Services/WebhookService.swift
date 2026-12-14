import Foundation

/// An event a wallet webhook is called for. Each is sent when its flow finishes, whichever way
/// it ended; the call says how. Values the SSP adds later are kept as they come.
public struct SparkWalletWebhookEventType: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// A Lightning payment to this wallet finished.
    public static let lightningReceiveFinished = Self(rawValue: "SPARK_LIGHTNING_RECEIVE_FINISHED")
    /// A Lightning payment from this wallet finished.
    public static let lightningSendFinished = Self(rawValue: "SPARK_LIGHTNING_SEND_FINISHED")
    /// A withdrawal (cooperative exit) finished.
    public static let coopExitFinished = Self(rawValue: "SPARK_COOP_EXIT_FINISHED")
    /// A static deposit claim finished.
    public static let staticDepositFinished = Self(rawValue: "SPARK_STATIC_DEPOSIT_FINISHED")

    /// Every event the SSP knew of when this SDK was released.
    public static let all: [Self] = [
        .lightningReceiveFinished, .lightningSendFinished, .coopExitFinished, .staticDepositFinished,
    ]

    public var description: String {
        rawValue
    }
}

/// A webhook registered for this wallet, as the SSP lists it. Its secret is not listed.
public struct SparkWalletWebhook: Sendable, Hashable {
    public let id: String
    public let url: String
    public let eventTypes: [SparkWalletWebhookEventType]
}

extension SparkWallet {
    /// The fewest characters the SSP takes for a webhook secret.
    public static let webhookSecretMinimumLength = 16

    /// Has the SSP call `url` when the flows in `eventTypes` finish, signing each call with
    /// HMAC-SHA256 under `secret`. Returns the webhook's id.
    ///
    /// The SSP keeps at most 5 webhooks for a wallet, and registering a sixth silently deletes the
    /// oldest. Registering again does not replace an earlier webhook for the same URL, and each
    /// copy is called for each event: list the webhooks first, and register only one that is
    /// missing.
    ///
    /// The registration is sent once: a lost answer is not sent again, as the SSP may have made
    /// the webhook, which a second copy would duplicate. After an error, list the webhooks to see
    /// whether it was made. Only a session the SSP refused is sent again, under a fresh one.
    ///
    /// - Parameters:
    ///   - url: An https URL, without a user name or password.
    ///   - secret: At least `webhookSecretMinimumLength` characters. It never appears in an error.
    ///   - eventTypes: At least one; repeats are sent once.
    /// - Throws: `SparkError.invalidArgument` for any other argument, before anything is sent.
    ///   `SparkError.invalidResponse` when the SSP answers without an id.
    public func registerWebhook(
        url: URL, secret: String, eventTypes: [SparkWalletWebhookEventType]
    ) async throws -> String {
        try Self.checkWebhookURL(url)
        guard secret.count >= Self.webhookSecretMinimumLength else {
            throw SparkError.invalidArgument(
                "a webhook secret must be at least \(Self.webhookSecretMinimumLength) characters, got \(secret.count)"
            )
        }
        var seen = Set<SparkWalletWebhookEventType>()
        let types = eventTypes.filter { seen.insert($0).inserted }
        guard !types.isEmpty else {
            throw SparkError.invalidArgument("a webhook needs at least one event type")
        }
        let input: [String: any Sendable] = [
            "url": url.absoluteString, "secret": secret, "event_types": types.map(\.rawValue),
        ]
        let response: [String: Any]
        do {
            response = try await sspClient.executeRaw(
                query: GraphQLMutations.registerWalletWebhook, variables: ["input": input], retry: .once
            )
        } catch {
            throw Self.error(error, without: secret)
        }
        guard let output = response["register_wallet_webhook"] as? [String: Any],
              let id = output["webhook_id"] as? String, !id.isEmpty else {
            throw SparkError.invalidResponse(
                "the SSP answered the webhook registration without an id; list the webhooks to find it"
            )
        }
        return id
    }

    /// The webhooks registered for this wallet, at most 5.
    public func listWebhooks() async throws -> [SparkWalletWebhook] {
        let response = try await sspClient.executeRaw(query: GraphQLQueries.walletWebhooks)
        guard let output = response["wallet_webhooks"] as? [String: Any],
              let entries = output["webhooks"] as? [[String: Any]] else {
            throw SparkError.invalidResponse("the SSP's list of webhooks is missing or malformed")
        }
        return try entries.map { entry in
            guard let id = entry["webhook_id"] as? String, let url = entry["url"] as? String,
                  let types = entry["event_types"] as? [String] else {
                throw SparkError.invalidResponse("the SSP listed a malformed webhook")
            }
            return SparkWalletWebhook(id: id, url: url, eventTypes: types.map(SparkWalletWebhookEventType.init(rawValue:)))
        }
    }

    /// Deletes the webhook with `id`, and returns the SSP's `success` flag.
    ///
    /// The SSP answers with an error for a webhook it does not hold for this wallet, as when an
    /// earlier delete went through although its answer was lost: after an error, list the
    /// webhooks to see whether it is gone.
    public func deleteWebhook(id: String) async throws -> Bool {
        guard !id.isEmpty else {
            throw SparkError.invalidArgument("a webhook id must not be empty")
        }
        let input: [String: any Sendable] = ["webhook_id": id]
        let response = try await sspClient.executeRaw(query: GraphQLMutations.deleteWalletWebhook, variables: ["input": input])
        guard let output = response["delete_wallet_webhook"] as? [String: Any],
              let success = output["success"] as? Bool else {
            throw SparkError.invalidResponse("the SSP's answer to the webhook deletion is missing or malformed")
        }
        return success
    }

    /// An https URL with a host and no user name or password, which would travel to the SSP and
    /// sit in its list.
    static func checkWebhookURL(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            throw SparkError.invalidArgument("a webhook URL must be https, with a host and no user name or password")
        }
    }

    /// `error`, unless its description holds `secret`, which an SSP message might quote.
    static func error(_ error: any Swift.Error, without secret: String) -> any Swift.Error {
        let description = String(describing: error)
        guard description.contains(secret) else { return error }
        return SparkError.graphqlError(description.replacingOccurrences(of: secret, with: "<secret>"))
    }
}
