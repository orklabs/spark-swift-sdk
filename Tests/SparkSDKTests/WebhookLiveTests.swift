import Foundation
import Testing
@testable import SparkSDK

/// Wallet A's webhooks on mainnet. Moves no sats.
@Suite("Webhooks live", .enabled(if: TestConfig.hasIntegrationCredentials))
struct WebhookLiveTests {

    @Test("Should list wallet A's webhooks")
    func list() async throws {
        let wallet = try await makeWallet(walletAMnemonic)
        defer { Task { await wallet.close() } }

        let webhooks = try await wallet.listWebhooks()
        print("Wallet A has \(webhooks.count) webhook(s): \(webhooks.map(\.eventTypes))")
        #expect(webhooks.count <= 5)
    }

    /// Changes wallet A's settings: registers a webhook to an address nobody answers, then
    /// deletes it.
    @Test("Should register, list and delete a webhook")
    func registerAndDelete() async throws {
        let wallet = try await makeWallet(walletAMnemonic)
        defer { Task { await wallet.close() } }

        // A sixth webhook would silently delete the oldest: stop first.
        try #require(try await wallet.listWebhooks().count < 5)
        let url = try #require(URL(string: "https://example.com/spark-swift-sdk-webhook-test/\(UUID().uuidString.lowercased())"))
        let id: String
        do {
            id = try await wallet.registerWebhook(url: url, secret: UUID().uuidString, eventTypes: [.coopExitFinished])
        } catch {
            // The registration may have gone through although its answer did not.
            for hook in (try? await wallet.listWebhooks()) ?? [] where hook.url == url.absoluteString {
                _ = try? await wallet.deleteWebhook(id: hook.id)
            }
            throw error
        }

        let hook = try await wallet.listWebhooks().first { $0.id == id }
        #expect(hook?.url == url.absoluteString)
        #expect(hook?.eventTypes == [.coopExitFinished])

        #expect(try await wallet.deleteWebhook(id: id))
        #expect(try await !wallet.listWebhooks().contains { $0.id == id })
        // The SSP answers with an error for a webhook it no longer holds (seen 2026-12-14).
        do {
            let again = try await wallet.deleteWebhook(id: id)
            print("Deleting it again: \(again)")
            #expect(!again)
        } catch {
            print("Deleting it again: \(error)")
        }
    }
}
