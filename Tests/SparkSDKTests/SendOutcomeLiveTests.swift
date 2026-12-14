import Foundation
import Testing
@testable import SparkSDK

/// The send lookup against the live operators. Read-only: no wallet is started, so nothing is
/// claimed, and nothing is sent.
@Suite("Send outcome (live)", .enabled(if: TestConfig.hasIntegrationCredentials))
struct SendOutcomeLiveTests {
    @Test("Every operator answers the lookup: a committed send resolves as committed, an id never used as unknown",
          .timeLimit(.minutes(2)))
    func resolvesOnLiveOperators() async throws {
        var checked = false
        for mnemonic in [TestConfig.walletAMnemonic, TestConfig.walletBMnemonic] where !checked {
            let wallet = try SparkWallet(config: SparkConfig(), mnemonic: mnemonic, account: 0)
            do {
                checked = try await check(wallet)
            } catch {
                await wallet.close()
                throw error
            }
            await wallet.close()
        }
        #expect(checked, "neither test wallet has a completed outgoing Spark transfer to resolve")
    }

    /// False when the wallet has no completed outgoing Spark transfer to resolve.
    private func check(_ wallet: SparkWallet) async throws -> Bool {
        let sent = try await wallet.getTransfers(direction: .sent, limit: 100)
        guard let transfer = sent.first(where: { $0.type == "transfer" && $0.status == "completed" }) else {
            return false
        }
        let unused = UUID().uuidString.lowercased()
        let views = await wallet.lookupSendViews([transfer.id, unused], callTimeout: .seconds(5))

        // The coordinator holds the send, so the participants are asked only about the other id.
        guard case .present(let stored)? = views[transfer.id]?.coordinator else {
            Issue.record("the coordinator's view of \(transfer.id): \(String(describing: views[transfer.id]))")
            return true
        }
        #expect(stored.id == transfer.id)
        #expect(views[transfer.id]?.participants.isEmpty == true)

        // Every operator answers for an id never used, and holds no row under it.
        let unusedViews = try #require(views[unused])
        guard case .absent = unusedViews.coordinator else {
            Issue.record("the coordinator's view of an unused id: \(unusedViews.coordinator)")
            return true
        }
        #expect(unusedViews.participants.count == wallet.config.signingOperators.count - 1)
        for (index, view) in unusedViews.participants.enumerated() {
            guard case .absent = view else {
                Issue.record("participant \(index) read as \(view)")
                continue
            }
        }

        guard case .committed(let committed) = try await wallet.resolveSendOutcome(transferId: transfer.id) else {
            Issue.record("a completed send did not resolve as committed")
            return true
        }
        #expect(committed.id == transfer.id)
        // No row anywhere proves nothing: a copy of the call could still be on its way.
        guard case .unknown = try await wallet.resolveSendOutcome(transferId: unused) else {
            Issue.record("an unused id did not resolve as unknown")
            return true
        }
        return true
    }
}
