import Foundation
import Testing
@testable import SparkSDK

/// Registering, listing and deleting wallet webhooks against a stub SSP.
@Suite("Wallet webhooks")
struct WebhookTests {
    static let secret = "a-webhook-secret-of-32-chars-xyz"
    static let url = URL(string: "https://hooks.example.com/spark")!
    static let registered = StubSsp.Reply.json(#"{"data":{"register_wallet_webhook":{"webhook_id":"hook-1"}}}"#)

    /// How a call against the stub went: how it ended, the body of every call that reached the
    /// SSP, and the sign-ins.
    struct Run<Value> {
        let outcome: Result<Value, any Swift.Error>
        let bodies: [Data]
        let signIns: Int

        /// The `input` variable of call `index`.
        func input(_ index: Int) -> [String: Any]? {
            guard index < bodies.count,
                  let call = (try? JSONSerialization.jsonObject(with: bodies[index])) as? [String: Any] else {
                return nil
            }
            return (call["variables"] as? [String: Any])?["input"] as? [String: Any]
        }
    }

    /// `body` on a wallet whose SSP is a stub answering `replies`.
    static func run<Value>(
        _ replies: [StubSsp.Reply], _ body: (SparkWallet) async throws -> Value
    ) async throws -> Run<Value> {
        let host = "\(UUID().uuidString.lowercased()).ssp.test"
        let endpoint = StubSsp.endpoint(host: host, replies: replies)
        let config = SparkConfig(
            network: .regtest,
            signingOperators: [SigningOperatorConfig(
                address: "http://127.0.0.1:1", identifier: FakeOperator.operatorIdentifier,
                identityPublicKeyHex: "03dfbdff4b6332c220f8fa2ba8ed496c698ceada563fa01b67d9983bfc5c95e763"
            )],
            sspURL: endpoint.url,
            sspIdentityPublicKeyHex: "022bf283544b16c0622daecb79422007d167eca6ce9f0c98c0c49833b1f7170bfe"
        )
        let wallet = SparkWallet(
            config: config,
            signer: try SparkSigner(mnemonic: ViewerKeyTests.mnemonic, account: 0),
            sspSession: endpoint.session
        )
        let outcome: Result<Value, any Swift.Error>
        do {
            outcome = .success(try await body(wallet))
        } catch {
            outcome = .failure(error)
        }
        await wallet.close()
        return Run(outcome: outcome, bodies: StubSsp.bodies(host), signIns: StubSsp.signIns(host))
    }

    static func isInvalidArgument(_ outcome: Result<some Any, any Swift.Error>) -> Bool {
        guard case .failure(SparkError.invalidArgument) = outcome else { return false }
        return true
    }

    static func isInvalidResponse(_ outcome: Result<some Any, any Swift.Error>) -> Bool {
        guard case .failure(SparkError.invalidResponse) = outcome else { return false }
        return true
    }

    @Test("A registration sends the URL, the secret and each event type once, and returns the webhook's id")
    func register() async throws {
        let run = try await Self.run([Self.registered]) { wallet in
            try await wallet.registerWebhook(
                url: Self.url, secret: Self.secret,
                eventTypes: [.lightningReceiveFinished, .lightningSendFinished, .lightningReceiveFinished]
            )
        }
        #expect(try run.outcome.get() == "hook-1")
        try #require(run.bodies.count == 1)
        let input = try #require(run.input(0))
        #expect(input["url"] as? String == Self.url.absoluteString)
        #expect(input["secret"] as? String == Self.secret)
        #expect(input["event_types"] as? [String] == ["SPARK_LIGHTNING_RECEIVE_FINISHED", "SPARK_LIGHTNING_SEND_FINISHED"])
        #expect(String(bytes: run.bodies[0], encoding: .utf8)?.contains("register_wallet_webhook") == true)
    }

    @Test("A registration is sent once: not again after a 502 or a lost connection, only after a refused session")
    func registeredOnce() async throws {
        for reply in [StubSsp.Reply.httpStatus(502), .connectionLost] {
            let run = try await Self.run([reply, Self.registered]) { wallet in
                try await wallet.registerWebhook(url: Self.url, secret: Self.secret, eventTypes: SparkWalletWebhookEventType.all)
            }
            #expect((try? run.outcome.get()) == nil, Comment(rawValue: "\(reply)"))
            #expect(run.bodies.count == 1, Comment(rawValue: "\(reply)"))
        }
        let refused = try await Self.run([.httpStatus(401), Self.registered]) { wallet in
            try await wallet.registerWebhook(url: Self.url, secret: Self.secret, eventTypes: [.coopExitFinished])
        }
        #expect((try? refused.outcome.get()) == "hook-1")
        #expect(refused.bodies.count == 2)
        #expect(refused.signIns == 2)
    }

    @Test("A URL, secret, event list or id the SSP would refuse, or that would leak, is refused before anything is sent")
    func refusedArguments() async throws {
        let urls = ["http://hooks.example.com/spark", "https://user:pass@hooks.example.com/spark", "https:///spark", "ftp://hooks.example.com"]
        for text in urls {
            let url = try #require(URL(string: text))
            let run = try await Self.run([Self.registered]) { wallet in
                try await wallet.registerWebhook(url: url, secret: Self.secret, eventTypes: [.coopExitFinished])
            }
            #expect(Self.isInvalidArgument(run.outcome), Comment(rawValue: text))
            #expect(run.bodies.isEmpty && run.signIns == 0, Comment(rawValue: text))
        }
        let shortSecret = try await Self.run([Self.registered]) { wallet in
            try await wallet.registerWebhook(url: Self.url, secret: String(repeating: "s", count: 15), eventTypes: [.coopExitFinished])
        }
        #expect(Self.isInvalidArgument(shortSecret.outcome))
        let shortestSecret = try await Self.run([Self.registered]) { wallet in
            try await wallet.registerWebhook(url: Self.url, secret: String(repeating: "s", count: 16), eventTypes: [.coopExitFinished])
        }
        #expect((try? shortestSecret.outcome.get()) == "hook-1")
        let noEvents = try await Self.run([Self.registered]) { wallet in
            try await wallet.registerWebhook(url: Self.url, secret: Self.secret, eventTypes: [])
        }
        #expect(Self.isInvalidArgument(noEvents.outcome))
        let noId = try await Self.run([Self.registered]) { wallet in try await wallet.deleteWebhook(id: "") }
        #expect(Self.isInvalidArgument(noId.outcome))
        #expect(shortSecret.bodies.isEmpty && noEvents.bodies.isEmpty && noId.bodies.isEmpty)
    }

    @Test("The secret is in no error, even one the SSP quotes it in")
    func secretKeptOutOfErrors() async throws {
        let run = try await Self.run([.graphQLError(message: "secret \(Self.secret) is too weak", name: nil)]) { wallet in
            try await wallet.registerWebhook(url: Self.url, secret: Self.secret, eventTypes: [.coopExitFinished])
        }
        guard case .failure(let error) = run.outcome else {
            Issue.record("the SSP refused the registration")
            return
        }
        #expect(!String(describing: error).contains(Self.secret))
        #expect(!error.localizedDescription.contains(Self.secret))
        #expect(String(describing: error).contains("<secret>"))
    }

    @Test("A registration answered without an id is reported: the webhook may exist")
    func registrationWithoutId() async throws {
        let run = try await Self.run([.json(#"{"data":{"register_wallet_webhook":{}}}"#)]) { wallet in
            try await wallet.registerWebhook(url: Self.url, secret: Self.secret, eventTypes: [.coopExitFinished])
        }
        #expect(Self.isInvalidResponse(run.outcome))
    }

    @Test("The list keeps the SSP's webhooks, events this SDK does not know included; a malformed list is refused")
    func list() async throws {
        let listed = #"""
            {"data":{"wallet_webhooks":{"webhooks":[
              {"webhook_id":"hook-1","url":"https://a.example.com","event_types":["SPARK_COOP_EXIT_FINISHED"]},
              {"webhook_id":"hook-2","url":"https://b.example.com","event_types":["SPARK_LIGHTNING_SEND_FINISHED","SPARK_LATER_EVENT"]}
            ]}}}
            """#
        let run = try await Self.run([.json(listed)]) { wallet in try await wallet.listWebhooks() }
        #expect(try run.outcome.get() == [
            SparkWalletWebhook(id: "hook-1", url: "https://a.example.com", eventTypes: [.coopExitFinished]),
            SparkWalletWebhook(
                id: "hook-2", url: "https://b.example.com",
                eventTypes: [.lightningSendFinished, SparkWalletWebhookEventType(rawValue: "SPARK_LATER_EVENT")]
            ),
        ])
        let none = try await Self.run([.json(#"{"data":{"wallet_webhooks":{"webhooks":[]}}}"#)]) { wallet in
            try await wallet.listWebhooks()
        }
        #expect(try none.outcome.get().isEmpty)
        for malformed in [
            #"{"data":{"wallet_webhooks":{"webhooks":[{"webhook_id":"hook-1","event_types":[]}]}}}"#,
            #"{"data":{"wallet_webhooks":null}}"#,
        ] {
            let run = try await Self.run([.json(malformed)]) { wallet in try await wallet.listWebhooks() }
            #expect(Self.isInvalidResponse(run.outcome), Comment(rawValue: malformed))
        }
    }

    @Test("A deletion sends the id and returns whether the SSP deleted the webhook")
    func delete() async throws {
        let deleted = try await Self.run([.json(#"{"data":{"delete_wallet_webhook":{"success":true}}}"#)]) { wallet in
            try await wallet.deleteWebhook(id: "hook-1")
        }
        #expect(try deleted.outcome.get())
        #expect(deleted.input(0)?["webhook_id"] as? String == "hook-1")
        let kept = try await Self.run([.json(#"{"data":{"delete_wallet_webhook":{"success":false}}}"#)]) { wallet in
            try await wallet.deleteWebhook(id: "hook-1")
        }
        #expect(try kept.outcome.get() == false)
        let malformed = try await Self.run([.json(#"{"data":{"delete_wallet_webhook":{}}}"#)]) { wallet in
            try await wallet.deleteWebhook(id: "hook-1")
        }
        #expect(Self.isInvalidResponse(malformed.outcome))
    }
}
