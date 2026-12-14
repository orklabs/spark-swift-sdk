import Foundation
import Testing
@testable import SparkSDK

/// The watchtower listing against the live operators and the mainnet explorer. Read-only: no
/// wallet is started, and nothing is signed or broadcast.
@Suite("Watchtower recovery (live)", .enabled(if: TestConfig.hasIntegrationCredentials))
struct WatchtowerRecoveryLiveTests {
    @Test("The operators answer the stranded-leaf query for both test wallets", .timeLimit(.minutes(2)))
    func listsOnLiveOperators() async throws {
        for mnemonic in [TestConfig.walletAMnemonic, TestConfig.walletBMnemonic] {
            let wallet = try SparkWallet(config: SparkConfig(), mnemonic: mnemonic, account: 0)
            do {
                // Neither test wallet has been through a watchtower exit.
                let listed = try await wallet.getWatchtowerExitedLeaves()
                #expect(listed.isEmpty, "\(listed)")
            } catch {
                await wallet.close()
                throw error
            }
            await wallet.close()
        }
    }

    @Test("The explorer names the confirmed spender of a spent output, and none for an unspent one",
          .timeLimit(.minutes(1)))
    func readsTheMainnetExplorer() async throws {
        let explorer = EsploraRecoveryChainSource(baseURL: SparkConfig().explorerBaseURL)
        // Block 9's coinbase, spent by block 170's transaction, the first payment between people.
        let coinbase = "0437cd7f8525ceed2324359c2d0ba26006d92d856a9c20fa0241106ee5a597c9"
        let payment = "f4184fc596403b9d638783cf57adfe4c75c605f6356fbc91338530e9831e9e16"

        // The genesis coinbase's output can never be spent.
        let genesis = "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"

        #expect(try await explorer.confirmedSpender(txid: coinbase, vout: 0) == payment)
        #expect(try await explorer.confirmedSpender(txid: genesis, vout: 0) == nil)
        let tx = try WatchtowerRecovery.parseExplorerTransaction(try await explorer.transactionHex(txid: payment), txid: payment)
        #expect(tx.inputs.count == 1)
        #expect(Data(tx.inputs[0].previousTxid.reversed()).hexString == coinbase)
    }
}
