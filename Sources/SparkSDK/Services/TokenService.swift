import Foundation
import CryptoKit
import GRPCCore
import SwiftProtobuf

private let queryTokenOutputsPageSize: UInt32 = 100
private let maxTokenOutputsTx = 500

extension SparkWallet {

    // MARK: - Public Token API

    /// Transfer tokens to a receiver's Spark address. A Spark invoice is refused with
    /// `SparkError.invalidAddress`, as in `send(receiverSparkAddress:amountSats:)`.
    ///
    /// - Parameter idempotencyKey: Makes retries safe. A retry with the same key, on the same
    ///   wallet, resends the transaction the first call built, so the transfer is made at most
    ///   once: a retry after it went through returns its hash again, and a retry after it failed
    ///   completes it if it can still be sent, else fails again. A key used for another token,
    ///   amount or receiver is refused with `SparkError.invalidArgument`. The wallet remembers
    ///   the last 1,000 keys; use a new key for a new transfer.
    public func transferTokens(
        tokenIdentifier: Bech32mTokenIdentifier,
        tokenAmount: UInt128,
        receiverSparkAddress: String,
        strategy: TokenOutputSelectionStrategy = .smallFirst,
        idempotencyKey: String? = nil
    ) async throws -> String {
        try requireServedTokenTransactionVersion()
        let (rawTokenId, _) = try decodeBech32mTokenIdentifier(tokenIdentifier, network: config.network)
        // The receiver's identity key, from a Spark address for this network (a Spark invoice is
        // refused), before any output is fetched.
        let receiverData = try SparkAddress.decode(receiverSparkAddress, network: config.network)
        let request = TokenTransferAttempts.Request(
            tokenIdentifier: rawTokenId, amount: tokenAmount, receiverIdentityPublicKey: receiverData
        )

        let attempt: TokenTransferAttempts.Attempt
        if let idempotencyKey {
            attempt = try await tokenTransferAttempts.resolve(key: idempotencyKey, request: request) { [self] in
                try await self.newTokenTransfer(request, tokenIdentifier: tokenIdentifier, strategy: strategy)
            }
        } else {
            attempt = try await newTokenTransfer(request, tokenIdentifier: tokenIdentifier, strategy: strategy)
        }

        return try await sendTokenTransaction(
            attempt.transaction, spentOutputs: attempt.spentOutputs, idempotencyKey: idempotencyKey, lockOwner: attempt.lockOwner
        ).transactionHash
    }

    /// Picks outputs for `request` and builds its transaction, with change back to the wallet.
    private func newTokenTransfer(
        _ request: TokenTransferAttempts.Request,
        tokenIdentifier: Bech32mTokenIdentifier,
        strategy: TokenOutputSelectionStrategy
    ) async throws -> TokenTransferAttempts.Attempt {
        let outputs = try await fetchTokenOutputs(tokenIdentifiers: [request.tokenIdentifier])
        guard !outputs.isEmpty else {
            throw SparkError.insufficientTokenBalance(token: tokenIdentifier, need: "\(request.amount)", have: "0")
        }

        // Only available outputs no other send from this wallet has picked (see `TokenOutputLocks`).
        try Task.checkCancellation()
        let (selected, lockOwner) = try tokenOutputLocks.acquireWithOwner(outputs) {
            try Self.selectTokenOutputs($0, amount: request.amount, strategy: strategy, tokenIdentifier: tokenIdentifier)
        }

        do {
            let receiver = TokenOutputSpec(
                owner: request.receiverIdentityPublicKey, tokenIdentifier: request.tokenIdentifier, amount: request.amount
            )
            let draft = transferDraft(
                spending: selected,
                outputs: try Self.transferOutputs(spending: selected, paying: [receiver], changeOwner: signer.identityPublicKey)
            )
            return TokenTransferAttempts.Attempt(
                request: request, transaction: draft, spentOutputs: selected, lockOwner: lockOwner
            )
        } catch {
            tokenOutputLocks.release(selected, ownerToken: lockOwner)
            throw error
        }
    }

    /// Get token balances for the current wallet.
    public func getTokenBalances() async throws -> [TokenBalance] {
        let outputs = try await fetchTokenOutputs()

        var balancesByToken: [Data: (owned: UInt128, available: UInt128)] = [:]
        for output in outputs {
            let tokenId = output.output.tokenIdentifier
            let amount = decodeUInt128(output.output.tokenAmount)
            var entry = balancesByToken[tokenId] ?? (0, 0)
            entry.owned = try Self.checkedAddUInt128(entry.owned, amount)
            if TokenOutputLocks.isAvailable(output) {
                entry.available = try Self.checkedAddUInt128(entry.available, amount)
            }
            balancesByToken[tokenId] = entry
        }

        let tokenIds = Array(balancesByToken.keys)
        let metadataMap = try await fetchTokenMetadata(tokenIdentifiers: tokenIds)

        var balances: [TokenBalance] = []
        for (tokenId, entry) in balancesByToken {
            if let meta = metadataMap[tokenId] {
                balances.append(TokenBalance(
                    tokenMetadata: meta,
                    ownedBalance: entry.owned,
                    availableToSendBalance: entry.available
                ))
            }
        }
        return balances
    }

    /// Query token outputs owned by this wallet.
    public func getTokenOutputs(
        tokenIdentifier: Bech32mTokenIdentifier? = nil
    ) async throws -> [TokenOutputInfo] {
        var rawTokenIds: [Data]? = nil
        if let tokenIdentifier {
            let (rawId, _) = try decodeBech32mTokenIdentifier(tokenIdentifier, network: config.network)
            rawTokenIds = [rawId]
        }

        let outputs = try await fetchTokenOutputs(tokenIdentifiers: rawTokenIds)
        return outputs.map { protoOutput in
            let o = protoOutput.output
            return TokenOutputInfo(
                id: o.id.isEmpty ? nil : o.id,
                ownerPublicKey: o.ownerPublicKey,
                tokenIdentifier: o.tokenIdentifier,
                tokenAmount: decodeUInt128(o.tokenAmount),
                previousTransactionHash: protoOutput.previousTransactionHash,
                previousTransactionVout: protoOutput.previousTransactionVout,
                status: o.hasStatus ? "\(o.status)" : "AVAILABLE"
            )
        }
    }

    /// Query token metadata.
    public func queryTokenMetadata(
        tokenIdentifiers: [Bech32mTokenIdentifier]? = nil,
        issuerPublicKeys: [Data]? = nil
    ) async throws -> [TokenMetadata] {
        let client = try await getTokenClient()
        let authMetadata = try await getAuthMetadata(for: config.coordinatorAddress)

        var request = SparkToken_QueryTokenMetadataRequest()
        if let ids = tokenIdentifiers {
            request.tokenIdentifiers = try ids.map { id in
                try decodeBech32mTokenIdentifier(id, network: config.network).tokenIdentifier
            }
        }
        if let keys = issuerPublicKeys {
            request.issuerPublicKeys = keys
        }

        let response = try await client.query_token_metadata(
            request: ClientRequest(message: request, metadata: authMetadata)
        )

        return try response.tokenMetadata.map { meta in
            let bech32Id = try encodeBech32mTokenIdentifier(meta.tokenIdentifier, network: config.network)
            return TokenMetadata(
                tokenIdentifier: bech32Id,
                rawTokenIdentifier: meta.tokenIdentifier,
                issuerPublicKey: meta.issuerPublicKey,
                tokenName: meta.tokenName,
                tokenTicker: meta.tokenTicker,
                decimals: meta.decimals,
                maxSupply: meta.maxSupply,
                isFreezable: meta.isFreezable,
                extraMetadata: meta.hasExtraMetadata ? meta.extraMetadata : nil
            )
        }
    }

    // MARK: - Token Issuance

    /// Create a new token on Spark. The caller's identity key becomes the issuer.
    ///
    /// The parameters are checked as the operators check them (`validateTokenParameters`).
    public func createToken(
        tokenName: String,
        tokenTicker: String,
        decimals: UInt32,
        maxSupply: UInt128 = 0,
        isFreezable: Bool,
        extraMetadata: Data? = nil
    ) async throws -> TokenCreationResult {
        try requireServedTokenTransactionVersion()
        try Self.validateTokenParameters(
            tokenName: tokenName, tokenTicker: tokenTicker, decimals: decimals, extraMetadata: extraMetadata
        )

        let issuerPubKey = signer.identityPublicKey

        var createInput = SparkToken_TokenCreateInput()
        createInput.issuerPublicKey = issuerPubKey
        createInput.tokenName = tokenName
        createInput.tokenTicker = tokenTicker
        createInput.decimals = decimals
        createInput.maxSupply = encodeUInt128(maxSupply)
        createInput.isFreezable = isFreezable
        if let extra = extraMetadata {
            createInput.extraMetadata = extra
        }

        let (txHash, tokenId) = try await sendTokenTransaction(createDraft(createInput))

        var bech32TokenId: Bech32mTokenIdentifier? = nil
        if let tokenId {
            bech32TokenId = try encodeBech32mTokenIdentifier(tokenId, network: config.network)
        }

        return TokenCreationResult(transactionHash: txHash, tokenIdentifier: bech32TokenId)
    }

    /// The operators' rules for a new token (`TokenMetadata.ValidatePartial`), also the reference
    /// SDK's: the name 3–20 and the ticker 3–6 UTF-8 bytes, both in Unicode normalization form C;
    /// decimals up to 255; extra metadata up to 1024 bytes. The operators refuse a token that
    /// breaks them with INTERNAL, which reaches the wallet as "Something went wrong.", so each rule
    /// is checked here to say which one.
    static func validateTokenParameters(
        tokenName: String,
        tokenTicker: String,
        decimals: UInt32,
        extraMetadata: Data?
    ) throws {
        // Compared as bytes: String equality treats canonically equivalent strings as equal.
        guard Array(tokenName.utf8) == Array(tokenName.precomposedStringWithCanonicalMapping.utf8) else {
            throw SparkError.tokenValidationFailed("Token name must be NFC-normalized UTF-8")
        }
        guard Array(tokenTicker.utf8) == Array(tokenTicker.precomposedStringWithCanonicalMapping.utf8) else {
            throw SparkError.tokenValidationFailed("Token ticker must be NFC-normalized UTF-8")
        }
        guard (3...20).contains(tokenName.utf8.count) else {
            throw SparkError.tokenValidationFailed("Token name must be 3-20 UTF-8 bytes, not \(tokenName.utf8.count)")
        }
        guard (3...6).contains(tokenTicker.utf8.count) else {
            throw SparkError.tokenValidationFailed("Token ticker must be 3-6 UTF-8 bytes, not \(tokenTicker.utf8.count)")
        }
        guard decimals <= 255 else {
            throw SparkError.tokenValidationFailed("Decimals must be <= 255")
        }
        if let extra = extraMetadata, extra.count > 1024 {
            throw SparkError.tokenValidationFailed("Extra metadata must be <= 1024 bytes")
        }
    }

    /// Mint additional tokens for an existing token. Caller must be the token issuer.
    public func mintTokens(
        tokenIdentifier: Bech32mTokenIdentifier,
        tokenAmount: UInt128
    ) async throws -> String {
        try requireServedTokenTransactionVersion()
        guard tokenAmount > 0 else {
            throw SparkError.tokenValidationFailed("Mint amount must be greater than 0")
        }

        let (rawTokenId, _) = try decodeBech32mTokenIdentifier(tokenIdentifier, network: config.network)
        return try await sendTokenTransaction(mintDraft(tokenIdentifier: rawTokenId, amount: tokenAmount)).transactionHash
    }

    /// Burn tokens by transferring them to a dead address.
    public func burnTokens(
        tokenIdentifier: Bech32mTokenIdentifier,
        tokenAmount: UInt128,
        strategy: TokenOutputSelectionStrategy = .smallFirst
    ) async throws -> String {
        try requireServedTokenTransactionVersion()
        let burnPubKey = Data(repeating: 0x02, count: 33)
        let (rawTokenId, _) = try decodeBech32mTokenIdentifier(tokenIdentifier, network: config.network)

        let outputs = try await fetchTokenOutputs(tokenIdentifiers: [rawTokenId])
        guard !outputs.isEmpty else {
            throw SparkError.insufficientTokenBalance(token: tokenIdentifier, need: "\(tokenAmount)", have: "0")
        }

        try Task.checkCancellation()
        let (selected, lockOwner) = try tokenOutputLocks.acquireWithOwner(outputs) {
            try Self.selectTokenOutputs($0, amount: tokenAmount, strategy: strategy, tokenIdentifier: tokenIdentifier)
        }

        let draft: TokenTransactionDraft
        do {
            let burn = TokenOutputSpec(owner: burnPubKey, tokenIdentifier: rawTokenId, amount: tokenAmount)
            draft = transferDraft(
                spending: selected,
                outputs: try Self.transferOutputs(spending: selected, paying: [burn], changeOwner: signer.identityPublicKey)
            )
        } catch {
            tokenOutputLocks.release(selected, ownerToken: lockOwner)
            throw error
        }
        return try await sendTokenTransaction(draft, spentOutputs: selected, lockOwner: lockOwner).transactionHash
    }

    // MARK: - Token Output Selection

    static func checkedAddUInt128(_ lhs: UInt128, _ rhs: UInt128) throws -> UInt128 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else {
            throw SparkError.invalidResponse("token output amounts overflow UInt128")
        }
        return sum
    }

    /// Select token outputs to satisfy a target amount.
    static func selectTokenOutputs(
        _ outputs: [SparkToken_OutputWithPreviousTransactionData],
        amount: UInt128,
        strategy: TokenOutputSelectionStrategy,
        tokenIdentifier: String = "token"
    ) throws -> [SparkToken_OutputWithPreviousTransactionData] {
        guard amount > 0 else {
            throw SparkError.tokenValidationFailed("Token amount must be greater than 0")
        }

        var totalAvailable: UInt128 = 0
        for output in outputs {
            totalAvailable = try checkedAddUInt128(totalAvailable, decodeUInt128(output.output.tokenAmount))
        }
        guard totalAvailable >= amount else {
            throw SparkError.insufficientTokenBalance(
                token: tokenIdentifier, need: "\(amount)", have: "\(totalAvailable)"
            )
        }

        if let exact = outputs.first(where: { decodeUInt128($0.output.tokenAmount) == amount }) {
            return [exact]
        }

        switch strategy {
        case .smallFirst:
            let sorted = outputs.sorted { decodeUInt128($0.output.tokenAmount) < decodeUInt128($1.output.tokenAmount) }
            var sum: UInt128 = 0
            var count = 0
            for output in sorted {
                sum = try checkedAddUInt128(sum, decodeUInt128(output.output.tokenAmount))
                count += 1
                if sum >= amount { return Array(sorted.prefix(count)) }
                if count >= maxTokenOutputsTx { break }
            }

            var selected = Array(sorted.prefix(min(count, maxTokenOutputsTx)))
            // Swap in at most `selected.count` largest outputs so newly added large outputs are
            // never evicted when `outputs.count > 2 * maxTokenOutputsTx`.
            let remaining = Array(sorted.dropFirst(min(count, maxTokenOutputsTx)).reversed().prefix(selected.count))
            var smallSum: UInt128 = 0
            for output in selected {
                smallSum = try checkedAddUInt128(smallSum, decodeUInt128(output.output.tokenAmount))
            }

            for largeOutput in remaining {
                if smallSum >= amount { break }
                guard !selected.isEmpty else { break }
                let smallest = selected.removeFirst()
                let withoutSmallest = smallSum - decodeUInt128(smallest.output.tokenAmount)
                smallSum = try checkedAddUInt128(withoutSmallest, decodeUInt128(largeOutput.output.tokenAmount))
                selected.append(largeOutput)
            }

            guard smallSum >= amount else {
                throw SparkError.insufficientTokenBalance(token: tokenIdentifier, need: "\(amount)", have: "\(smallSum)")
            }
            return selected

        case .largeFirst:
            let sorted = outputs.sorted { decodeUInt128($0.output.tokenAmount) > decodeUInt128($1.output.tokenAmount) }
            var selected: [SparkToken_OutputWithPreviousTransactionData] = []
            var remaining = amount
            for output in sorted {
                if remaining == 0 { break }
                if selected.count >= maxTokenOutputsTx { break }
                selected.append(output)
                let outputAmount = decodeUInt128(output.output.tokenAmount)
                remaining = outputAmount >= remaining ? 0 : remaining - outputAmount
            }
            guard remaining == 0 else {
                throw SparkError.insufficientTokenBalance(
                    token: tokenIdentifier, need: "\(amount)", have: "\(amount - remaining)"
                )
            }
            return selected
        }
    }

    // MARK: - Internal: Fetch Token Outputs

    func fetchTokenOutputs(
        tokenIdentifiers: [Data]? = nil
    ) async throws -> [SparkToken_OutputWithPreviousTransactionData] {
        let client = try await getTokenClient()
        let authMetadata = try await getAuthMetadata(for: config.coordinatorAddress)

        return try await Self.collectPages { cursor in
            var request = SparkToken_QueryTokenOutputsRequest()
            request.ownerPublicKeys = [signer.identityPublicKey]
            request.network = config.networkProto
            if let ids = tokenIdentifiers {
                request.tokenIdentifiers = ids
            }
            var pageReq = Spark_PageRequest()
            pageReq.pageSize = queryTokenOutputsPageSize
            if let cursor { pageReq.cursor = cursor }
            pageReq.direction = .next
            request.pageRequest = pageReq

            let response = try await client.query_token_outputs(
                request: ClientRequest(message: request, metadata: authMetadata)
            )
            return (response.outputsWithPreviousTransactionData, response.hasPageResponse ? response.pageResponse : nil)
        }
    }

    /// The most pages `collectPages` follows: 100,000 token outputs at 100 a page.
    static let maxTokenOutputPages = 1_000

    /// Every item of a paged listing, as the reference SDK pages token outputs: the next page is
    /// fetched only while the operators say there is one (`has_next_page`), from the cursor they
    /// name. A cursor they repeat is refused instead of followed forever, and so is a listing
    /// longer than `maxPages` pages; each page has the RPC deadline.
    static func collectPages<Item>(
        maxPages: Int = maxTokenOutputPages,
        fetch: (_ cursor: String?) async throws -> (items: [Item], page: Spark_PageResponse?)
    ) async throws -> [Item] {
        var items: [Item] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        for _ in 0..<maxPages {
            let (pageItems, page) = try await fetch(cursor)
            items.append(contentsOf: pageItems)
            guard let page, page.hasNextPage_p, !page.nextCursor.isEmpty else { return items }
            guard seenCursors.insert(page.nextCursor).inserted else {
                throw SparkError.invalidResponse("the coordinator repeated page cursor \(page.nextCursor)")
            }
            cursor = page.nextCursor
        }
        throw SparkError.invalidResponse("the listing runs past \(maxPages) pages")
    }

    // MARK: - Internal: Fetch Token Metadata

    /// Metadata of `tokenIdentifiers`, asked for at most `tokenMetadataBatchSize` at a time: the
    /// operators refuse larger filters, and anyone can send a wallet tokens of as many kinds as
    /// they like.
    func fetchTokenMetadata(
        tokenIdentifiers: [Data]
    ) async throws -> [Data: TokenMetadata] {
        guard !tokenIdentifiers.isEmpty else { return [:] }

        let client = try await getTokenClient()
        let authMetadata = try await getAuthMetadata(for: config.coordinatorAddress)

        var metadata: [SparkToken_TokenMetadata] = []
        for start in stride(from: 0, to: tokenIdentifiers.count, by: Self.tokenMetadataBatchSize) {
            var request = SparkToken_QueryTokenMetadataRequest()
            request.tokenIdentifiers = Array(tokenIdentifiers[start..<min(start + Self.tokenMetadataBatchSize, tokenIdentifiers.count)])
            let response = try await client.query_token_metadata(
                request: ClientRequest(message: request, metadata: authMetadata)
            )
            metadata += response.tokenMetadata
        }

        var result: [Data: TokenMetadata] = [:]
        for meta in metadata {
            let bech32Id = try encodeBech32mTokenIdentifier(meta.tokenIdentifier, network: config.network)
            result[meta.tokenIdentifier] = TokenMetadata(
                tokenIdentifier: bech32Id,
                rawTokenIdentifier: meta.tokenIdentifier,
                issuerPublicKey: meta.issuerPublicKey,
                tokenName: meta.tokenName,
                tokenTicker: meta.tokenTicker,
                decimals: meta.decimals,
                maxSupply: meta.maxSupply,
                isFreezable: meta.isFreezable,
                extraMetadata: meta.hasExtraMetadata ? meta.extraMetadata : nil
            )
        }
        return result
    }

    /// Token identifiers per metadata query: the operators' `MaxTokenMetadataFilterValues`.
    static let tokenMetadataBatchSize = 500

    // MARK: - Internal: Timestamp

    /// Now on the operators' clock: they refuse a client timestamp outside the transaction's
    /// validity window measured on theirs (the reference SDK stamps server time too).
    func currentTimestamp() -> Google_Protobuf_Timestamp {
        var ts = Google_Protobuf_Timestamp(date: serverClock.now())
        ts.nanos = (ts.nanos / 1000) * 1000
        return ts
    }

    // MARK: - Internal: Operator Keys

    func collectOperatorIdentityPublicKeys() -> [Data] {
        config.signingOperators
            .compactMap { Data(hexString: $0.identityPublicKeyHex) }
            .filter { !$0.isEmpty }
            .sorted { $0.lexicographicallyPrecedes($1) }
    }
}
