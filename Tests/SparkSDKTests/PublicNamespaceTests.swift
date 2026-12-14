import Foundation
import SparkSDK
import Testing

/// Verifies the public `SparkSDK` module surface without `@testable`: in particular, importing
/// `SparkSDK` must not shadow `Swift.Error` with UniFFI's internal `Error` enum.
@Suite("Public API namespace")
struct PublicNamespaceTests {
    @Test("Importing SparkSDK does not shadow Swift.Error")
    func swiftErrorNotShadowed() {
        func acceptStandardError(_ error: any Error) -> String {
            error.localizedDescription
        }
        let message = acceptStandardError(SparkError.keyDerivationFailed)
        #expect(!message.isEmpty)
    }

    @Test("SparkConfig accepts custom explorerBaseURL and trims trailing slash")
    func customExplorerBaseURL() {
        let config = SparkConfig(network: .mainnet, explorerBaseURL: "https://explorer.example/api/")
        #expect(config.explorerBaseURL == "https://explorer.example/api")
    }
}
