import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf

actor GrpcConnectionManager {
    private var clients: [String: GRPCClient<HTTP2ClientTransport.Posix>] = [:]
    private let addresses: [String]
    /// Whether an `http://` operator may be reached without TLS: never on mainnet.
    private let allowsPlaintext: Bool
    /// Builds the interceptors for one operator's client — see `AuthRetryInterceptor`.
    private let interceptorFactory: @Sendable (String) -> [any ClientInterceptor]

    /// Deadline applied to every RPC by default (`serviceConfig`). Mirrors the official Spark
    /// SDK's last-resort 60 s cap on unary calls: without any deadline, grpc-swift queues an RPC
    /// on a not-yet-ready client indefinitely, so a connection that looks alive but never
    /// answers parks the caller until the process restarts.
    static let defaultRPCTimeout: Duration = .seconds(60)

    /// The official SDK's retry policy: up to 3 attempts, 1 s → 10 s exponential backoff, on
    /// UNAVAILABLE and CANCELLED. That is how a pooled connection the server closed while idle (or
    /// rotated out by its max connection age) heals: the failed attempt never reached the server,
    /// and the retry re-establishes the connection. A deadline is deliberately NOT retryable.
    ///
    /// UNAUTHENTICATED is retried too: the official SDK's auth middleware re-issues a rejected call
    /// with a fresh token, and here `AuthRetryInterceptor` drops the rejected token so the retry
    /// authenticates again. grpc-swift only retries a call the server rejected before sending
    /// response headers, which is how the operators' auth interceptor answers — before any
    /// handler ran.
    static let retryPolicy = RetryPolicy(
        maxAttempts: 3,
        initialBackoff: .seconds(1),
        maxBackoff: .seconds(10),
        backoffMultiplier: 2,
        retryableStatusCodes: [.unavailable, .cancelled, .unauthenticated]
    )

    /// Keepalive pings, as the reference SDK sends them since 0.16.0: every 30 s, even with no call
    /// open, and a connection whose ping goes unanswered for 10 s is closed. Without them a
    /// connection that died silently — a Wi-Fi to cellular switch, a NAT or load balancer that
    /// dropped it — is found out only by each call's 60 s deadline, and the event stream, which has
    /// none, can hang on it. The operators refuse pings closer than 20 s apart.
    static let keepalive = HTTP2ClientTransport.Config.Keepalive(
        time: .seconds(30), timeout: .seconds(10), allowWithoutCalls: true
    )

    /// The transport's defaults, with `keepalive`.
    static let transportConfig = HTTP2ClientTransport.Posix.Config.defaults { $0.connection.keepalive = keepalive }

    /// Largest message sent or received: the reference SDK's 20 MB, raised from gRPC's 4 MiB
    /// default after `start_transfer_v2` answers of ~5 MB. (grpc-swift's HTTP/2 transport
    /// applies the request limit to the messages a client decodes as well.)
    static let maxMessageBytes = 20 * 1024 * 1024

    /// The event subscription is a long-lived server stream: unbounded and never retried here
    /// (reconnecting it with backoff is the subscriber's job, as in the official wallet). A
    /// per-method entry takes precedence over the global (empty-name) one.
    static let serviceConfig = ServiceConfig(methodConfig: [
        MethodConfig(names: [MethodConfig.Name(service: "", method: "")],
                     timeout: defaultRPCTimeout,
                     maxRequestMessageBytes: maxMessageBytes,
                     maxResponseMessageBytes: maxMessageBytes,
                     executionPolicy: .retry(retryPolicy)),
        MethodConfig(names: [MethodConfig.Name(service: "spark.SparkService", method: "subscribe_to_events")],
                     timeout: nil,
                     maxRequestMessageBytes: maxMessageBytes,
                     maxResponseMessageBytes: maxMessageBytes,
                     executionPolicy: nil),
        // Not retried here: a retried verify_challenge re-sends a challenge the operator may already
        // have consumed ("challenge reused"). The authenticator retries whole exchanges instead.
        MethodConfig(names: [MethodConfig.Name(service: AuthRetryInterceptor.authnService, method: "")],
                     timeout: defaultRPCTimeout,
                     maxRequestMessageBytes: maxMessageBytes,
                     maxResponseMessageBytes: maxMessageBytes,
                     executionPolicy: nil),
    ])

    init(addresses: [String],
         allowsPlaintext: Bool = false,
         interceptorFactory: @escaping @Sendable (String) -> [any ClientInterceptor] = { _ in [] }) {
        self.addresses = addresses
        self.allowsPlaintext = allowsPlaintext
        self.interceptorFactory = interceptorFactory
    }

    func getClient(for address: String) throws -> GRPCClient<HTTP2ClientTransport.Posix> {
        if let existing = clients[address] {
            return existing
        }

        guard let url = URL(string: address),
              let host = url.host else {
            throw SparkError.grpcError("Invalid SO address: \(address)")
        }
        let useTLS = url.scheme == "https"
        guard useTLS || (url.scheme == "http" && allowsPlaintext) else {
            throw SparkError.invalidArgument("operator \(address) must be reached over https")
        }

        let port = url.port ?? (useTLS ? 443 : 80)

        let transport = try HTTP2ClientTransport.Posix(
            target: .dns(host: host, port: port),
            transportSecurity: useTLS ? .tls(.defaults) : .plaintext,
            config: Self.transportConfig,
            serviceConfig: Self.serviceConfig
        )

        let client = GRPCClient(transport: transport, interceptors: interceptorFactory(address))
        clients[address] = client

        // Drive the client's connection loop. When it returns the client is terminal (shut down,
        // or the transport failed outright): evict it so the next call builds a fresh one instead
        // of throwing "client is stopped" for this operator until the wallet is closed.
        Task { [weak self] in
            try? await client.runConnections()
            await self?.evict(client, for: address)
        }

        return client
    }

    private func evict(_ client: GRPCClient<HTTP2ClientTransport.Posix>, for address: String) {
        if clients[address] === client {
            clients[address] = nil
        }
    }

    func getSparkClient(for address: String) throws -> Spark_SparkService.Client<HTTP2ClientTransport.Posix> {
        let client = try getClient(for: address)
        return Spark_SparkService.Client(wrapping: client)
    }

    func getAuthnClient(for address: String) throws -> SparkAuthn_SparkAuthnService.Client<HTTP2ClientTransport.Posix> {
        let client = try getClient(for: address)
        return SparkAuthn_SparkAuthnService.Client(wrapping: client)
    }

    func getSparkTokenClient(for address: String) throws -> SparkToken_SparkTokenService.Client<HTTP2ClientTransport.Posix> {
        let client = try getClient(for: address)
        return SparkToken_SparkTokenService.Client(wrapping: client)
    }

    var allAddresses: [String] { addresses }

    func close() {
        for (_, client) in clients {
            client.beginGracefulShutdown()
        }
        clients.removeAll()
    }

    deinit {
        for (_, client) in clients {
            client.beginGracefulShutdown()
        }
    }
}
