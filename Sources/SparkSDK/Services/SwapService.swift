import Foundation
import CryptoKit
import GRPCCore
internal import SparkFrostBindings
import SwiftProtobuf

// Constants defined in KeyTweakHelper.swift

extension SparkWallet {

    /// AVAILABLE leaves that can be sent right now.
    ///
    /// Renewable leaves are renewed first (best effort, as the reference SDK's leaf manager does
    /// before every spend): those whose refund timelock is in the coordinator's renewable range,
    /// and RETURNED leaves from a Lightning send that was returned. Leaves that still cannot move
    /// are left out, since including them would only make the whole operation fail: frozen leaves
    /// (refund timelock below 100, reported as `SatsBalance.frozen`) and any renewable leaf the
    /// operators did not renew. Every spend path (`send`,
    /// `payLightningInvoice`, `withdraw`, `withdrawAll`, swaps) selects from this set, so it is
    /// also the right basis for an app's "send everything" amount.
    public func getSpendableLeaves() async throws -> [SparkLeaf] {
        var leaves = try await getLeaves()
        if !Self.renewalCandidates(leaves).renewable.isEmpty {
            _ = try? await renewExhaustedLeaves()
            try Task.checkCancellation()
            leaves = try await getLeaves()
        }
        return Self.movableLeaves(leaves)
    }

    /// Leaves whose refund timelock is above the floor and can therefore be transferred.
    static func movableLeaves(_ leaves: [SparkLeaf]) -> [SparkLeaf] {
        leaves.filter(\.isSpendable)
    }

    /// Select leaves that exactly cover the target amounts. If no exact match exists,
    /// triggers a leaf swap via SSP to split leaves into the required denominations.
    func selectLeavesWithSwap(amountSats: Int64) async throws -> [SparkLeaf] {
        let leaves = try await getSpendableLeaves()

        // First try exact selection (leaves that sum exactly to the target)
        if let exact = Self.tryExactSelection(leaves, amountSats: amountSats) {
            return exact
        }

        // No exact match — swap leaves via SSP to get right denominations
        _ = try await requestLeavesSwap(targetAmounts: [amountSats])

        // Retry selection with the swap's output (must find exact match — never overspend). The
        // SSP may return leaves in the renewal range; renew them rather than leave them out, as
        // the reference SDK does before it uses swap outputs.
        if let exact = Self.tryExactSelection(try await getSpendableLeaves(), amountSats: amountSats) {
            return exact
        }

        throw SparkError.invalidResponse("Failed to select leaves for target amount \(amountSats) after swap")
    }

    /// Try to find leaves that exactly sum to the target amount.
    /// Uses descending greedy — works perfectly for power-of-2 denominations from SSP.
    /// Returns nil if no exact combination found.
    static func tryExactSelection(_ leaves: [SparkLeaf], amountSats: Int64) -> [SparkLeaf]? {
        // Check if single leaf matches exactly
        if let exact = leaves.first(where: { $0.valueSats == amountSats }) {
            return [exact]
        }

        // Greedy descending: take each leaf if it fits in the remaining amount.
        // For power-of-2 denominations this always finds an exact match if one exists.
        let sorted = leaves.sorted { $0.valueSats > $1.valueSats }
        var selected: [SparkLeaf] = []
        var remaining = amountSats
        for leaf in sorted {
            if leaf.valueSats <= remaining {
                selected.append(leaf)
                remaining -= leaf.valueSats
                if remaining == 0 {
                    return selected
                }
            }
        }
        return nil
    }

    /// Request leaf swap via SSP: splits existing leaves into target denominations.
    /// Returns newly claimed leaves after the swap.
    func requestLeavesSwap(targetAmounts: [Int64]) async throws -> [SparkLeaf] {
        let totalTarget = try Self.checkedPositiveSum(targetAmounts, label: "targetAmounts")
        let leaves = try await getSpendableLeaves()

        // Select leaves covering the total target (smallest first)
        let sorted = leaves.sorted { $0.valueSats < $1.valueSats }
        var selected: [SparkLeaf] = []
        var total: Int64 = 0
        for leaf in sorted {
            if total < totalTarget {
                selected.append(leaf)
                total += leaf.valueSats
            }
        }
        guard total >= totalTarget else {
            throw SparkError.insufficientBalance(need: totalTarget, have: total)
        }

        return try await processSwapBatch(leaves: selected, targetAmounts: targetAmounts)
    }

    static func checkedPositiveSum(_ amounts: [Int64], label: String) throws -> Int64 {
        guard !amounts.isEmpty else {
            throw SparkError.invalidArgument("\(label) must not be empty")
        }
        var total: Int64 = 0
        for amount in amounts {
            guard amount > 0 else {
                throw SparkError.invalidArgument("\(label) entries must be positive, got \(amount)")
            }
            let (next, overflow) = total.addingReportingOverflow(amount)
            guard !overflow else {
                throw SparkError.invalidArgument("\(label) sum overflows")
            }
            total = next
        }
        return total
    }

    /// Verify a swap's inbound counter-transfer from the SSP before claiming it. Claiming the
    /// counter-transfer completes the swap and hands over the user's primary leaves, so we must
    /// ensure the counter-transfer is on our network, comes from the SSP, and delivers the full
    /// expected sats to this wallet.
    static func validateSwapCounterTransfer(
        _ transfer: Spark_Transfer,
        expectedSats: Int64,
        sspIdentityPublicKey: Data,
        walletIdentityPublicKey: Data,
        network: Spark_Network
    ) throws {
        guard transfer.network == network else {
            throw SparkError.untrustedResponse(
                "swap counter-transfer \(transfer.id) is on network \(transfer.network), not \(network)"
            )
        }
        guard transfer.type == .counterSwap || transfer.type == .counterSwapV3 else {
            throw SparkError.untrustedResponse(
                "swap counter-transfer \(transfer.id) has unexpected type \(transfer.type)"
            )
        }
        let fromSSP = transfer.senderIdentityPublicKey == sspIdentityPublicKey
            || transfer.senders.contains { $0.identityPublicKey == sspIdentityPublicKey }
        guard fromSSP else {
            throw SparkError.untrustedResponse(
                "swap counter-transfer \(transfer.id) did not come from the configured SSP"
            )
        }
        let scoped = try TransferLeafVerifier.scoped(transfer, toReceiver: walletIdentityPublicKey)
        try TransferLeafVerifier.verify(transfer: scoped, receiverIdentityPublicKey: walletIdentityPublicKey)
        let receivedSats = TransferLeafVerifier.sats(scoped.leaves)
        guard receivedSats == expectedSats else {
            throw SparkError.untrustedResponse(
                "swap counter-transfer \(transfer.id) carries \(receivedSats) sats, expected \(expectedSats) sats"
            )
        }
    }

    /// Process a single batch of leaves for swapping.
    /// 1. Send swap transfer to coordinator (with adaptor key)
    /// 2. Aggregate FROST signatures with adaptor pubkey
    /// 3. Call SSP request_swap mutation
    /// 4. Validate and claim inbound transfer from SSP
    func processSwapBatch(leaves: [SparkLeaf], targetAmounts: [Int64]) async throws -> [SparkLeaf] {
        guard !leaves.isEmpty else {
            throw SparkError.invalidArgument("swap batch must contain at least one leaf")
        }
        let totalTarget = try Self.checkedPositiveSum(targetAmounts, label: "targetAmounts")
        let totalAmountSats = try Self.checkedPositiveSum(leaves.map(\.valueSats), label: "leaves")
        guard totalAmountSats >= totalTarget else {
            throw SparkError.insufficientBalance(need: totalTarget, have: totalAmountSats)
        }

        let client = try await getCoordinatorClient()
        let metadata = try await getAuthMetadata(for: config.coordinatorAddress)
        let networkStr = config.networkString
        let receiverPubKey = try config.requireSspIdentityPublicKey()

        // Get SO operator list
        let soListResponse = try await client.get_signing_operator_list(
            request: ClientRequest(message: Google_Protobuf_Empty(), metadata: metadata)
        )
        let soOperators = soListResponse.signingOperators

        // Generate adaptor keypair
        var adaptorPrivKey = try randomSecretKeyBytes()
        let adaptorPubKey = try getPublicKeyBytes(privateKeyBytes: adaptorPrivKey, compressed: true)
        adaptorPrivKey.resetBytes(in: 0..<adaptorPrivKey.count)

        let transferID = UUID().uuidString.lowercased()
        let expiryTime = Google_Protobuf_Timestamp(date: serverClock.now().addingTimeInterval(16 * 24 * 60 * 60))

        // Get signing commitments (only cpfp needed for swap, direct/directFromCpfp cleared)
        let leafIDs = leaves.map(\.id)
        var commitmentsRequest = Spark_GetSigningCommitmentsRequest()
        commitmentsRequest.count = 1
        commitmentsRequest.nodeIds = leafIDs
        let commitmentsResponse = try await client.get_signing_commitments(
            request: ClientRequest(message: commitmentsRequest, metadata: metadata)
        )
        let allCommitments = commitmentsResponse.signingCommitments
        guard allCommitments.count >= leaves.count else {
            throw SparkError.invalidResponse("Got \(allCommitments.count) signing commitments, need \(leaves.count)")
        }

        // Build transfer package (only cpfp refund jobs — direct/directFromCpfp cleared for swaps)
        var cpfpRefundJobs: [Spark_UserSignedTxSigningJob] = []
        var leafSigningInfos: [SwapLeafSigningInfo] = []

        for i in 0..<leaves.count {
            let leaf = leaves[i]
            let node = leaf.node
            let oldSigningKey = try signer.deriveLeafSigningKey(leaf.id)
            let verifyingKey = Data(node.verifyingPublicKey)

            let cpfpCommitments = allCommitments[i].signingNonceCommitments
            let (cpfpSequence, _) = try Self.computeNextSequences(from: Data(node.refundTx))

            // Build CPFP refund tx
            let cpfpNodeTx = Data(node.nodeTx)
            let cpfpRefund = try constructRefundTx(
                tx: cpfpNodeTx, vout: 0,
                pubkey: receiverPubKey, network: networkStr, sequence: cpfpSequence
            )

            // Build signing job with adaptor key
            let publicKey = try getPublicKeyBytes(privateKeyBytes: oldSigningKey, compressed: true)
            let keyPackage = KeyPackage(secretKey: oldSigningKey, publicKey: publicKey, verifyingKey: verifyingKey)
            let nonceResult = try frostNonce(keyPackage: keyPackage)

            var nativeCommitments: [String: SigningCommitment] = [:]
            for (soID, protoCommitment) in cpfpCommitments {
                nativeCommitments[soID] = SigningCommitment(
                    hiding: protoCommitment.hiding,
                    binding: protoCommitment.binding
                )
            }

            let userSignature = try signFrost(
                msg: cpfpRefund.sighash,
                keyPackage: keyPackage,
                nonce: nonceResult.nonce,
                selfCommitment: nonceResult.commitment,
                statechainCommitments: nativeCommitments,
                adaptorPublicKey: adaptorPubKey
            )

            var signingCommitments = Spark_SigningCommitments()
            for (soID, commitment) in cpfpCommitments {
                signingCommitments.signingCommitments[soID] = commitment
            }

            var job = Spark_UserSignedTxSigningJob()
            job.leafID = leaf.id
            job.signingPublicKey = publicKey
            job.rawTx = cpfpRefund.tx
            job.signingNonceCommitment = Common_SigningCommitment.with {
                $0.hiding = nonceResult.commitment.hiding
                $0.binding = nonceResult.commitment.binding
            }
            job.userSignature = userSignature
            job.signingCommitments = signingCommitments
            cpfpRefundJobs.append(job)

            leafSigningInfos.append(SwapLeafSigningInfo(
                leafID: leaf.id,
                signingKey: oldSigningKey,
                verifyingKey: verifyingKey,
                selfCommitment: nonceResult.commitment,
                sighash: cpfpRefund.sighash
            ))
        }

        // Build key tweaks via shared helper
        let (_, tweakPackage) = try KeyTweakHelper.buildSendPackage(
            transferID: transferID,
            leaves: leaves,
            receiverPubKey: receiverPubKey,
            signer: signer,
            soOperators: soOperators,
            signingOperatorConfigs: config.signingOperators,
            threshold: config.signingThreshold
        )

        var transferPackage = Spark_TransferPackage()
        transferPackage.userSignature = tweakPackage.signature
        transferPackage.hashVariant = .v2
        transferPackage.leavesToSend = cpfpRefundJobs
        // Clear direct/directFromCpfp for swap (matching JS SDK line 320-321)
        transferPackage.directLeavesToSend = []
        transferPackage.directFromCpfpLeavesToSend = []
        for (soID, cipher) in tweakPackage.keyTweakPackage {
            transferPackage.keyTweakPackage[soID] = cipher
        }

        // Send swap transfer to coordinator
        var swapRequest = Spark_InitiateSwapPrimaryTransferRequest()
        var transferReq = Spark_StartTransferRequest()
        transferReq.transferID = transferID
        transferReq.ownerIdentityPublicKey = signer.identityPublicKey
        transferReq.receiverIdentityPublicKey = receiverPubKey
        transferReq.expiryTime = expiryTime
        transferReq.transferPackage = transferPackage
        swapRequest.transfer = transferReq

        var adaptorKeys = Spark_AdaptorPublicKeyPackage()
        adaptorKeys.adaptorPublicKey = adaptorPubKey
        swapRequest.adaptorPublicKeys = adaptorKeys

        let swapResponse = try await client.initiate_swap_primary_transfer(
            request: ClientRequest(message: swapRequest, metadata: metadata)
        )
        guard swapResponse.hasTransfer else {
            throw SparkError.invalidResponse("No transfer in swap response")
        }

        let userLeaves = try Self.buildSwapUserLeaves(
            swapResponse: swapResponse,
            leafSigningInfos: leafSigningInfos,
            cpfpRefundJobs: cpfpRefundJobs,
            adaptorPubKey: adaptorPubKey
        )

        // Call SSP request_swap mutation
        let sspResponse = try await sspClient.executeRaw(
            query: GraphQLMutations.requestSwap,
            variables: [
                "adaptor_pubkey": adaptorPubKey.hexString,
                "total_amount_sats": totalAmountSats,
                "target_amount_sats": targetAmounts,
                "fee_sats": Int64(0),
                "user_leaves": userLeaves,
                "user_outbound_transfer_external_id": swapResponse.transfer.id,
            ] as [String: any Sendable]
        )

        guard let requestSwap = sspResponse["request_swap"] as? [String: Any],
              let request = requestSwap["request"] as? [String: Any],
              let status = request["leaves_swap_request_status"] as? String,
              status != "FAILED",
              let inboundTransfer = request["leaves_swap_request_inbound_transfer"] as? [String: Any],
              let sparkId = inboundTransfer["transfer_spark_id"] as? String else {
            throw SparkError.invalidResponse("Leaf swap request failed")
        }

        // Query the inbound counter-transfer, verify it delivers the full swapped value from the
        // SSP on this wallet's network, and only then claim it.
        let inboundTransferProto = try await queryTransferById(sparkId)
        try Self.validateSwapCounterTransfer(
            inboundTransferProto,
            expectedSats: totalAmountSats,
            sspIdentityPublicKey: receiverPubKey,
            walletIdentityPublicKey: signer.identityPublicKey,
            network: config.networkProto
        )
        try await claimTransfer(inboundTransferProto)

        // Return the new leaves
        return try await getLeaves()
    }

    private struct SwapLeafSigningInfo {
        let leafID: String
        let signingKey: Data
        let verifyingKey: Data
        let selfCommitment: SigningCommitment
        let sighash: Data
    }

    private static func buildSwapUserLeaves(
        swapResponse: Spark_InitiateSwapPrimaryTransferResponse,
        leafSigningInfos: [SwapLeafSigningInfo],
        cpfpRefundJobs: [Spark_UserSignedTxSigningJob],
        adaptorPubKey: Data
    ) throws -> [[String: String]] {
        let signingResultsByLeafID = Dictionary(
            swapResponse.signingResults.map { ($0.leafID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let jobsByLeafID = Dictionary(
            cpfpRefundJobs.map { ($0.leafID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let transferLeavesByID = Dictionary(
            swapResponse.transfer.leaves.map { ($0.leaf.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return try leafSigningInfos.map { info in
            guard let signingResult = signingResultsByLeafID[info.leafID],
                  let job = jobsByLeafID[info.leafID] else {
                throw SparkError.invalidResponse("Swap response missing signing result for leaf \(info.leafID)")
            }
            let sigResult = signingResult.refundTxSigningResult
            let soCommitments = sigResult.signingNonceCommitments.mapValues {
                SigningCommitment(hiding: $0.hiding, binding: $0.binding)
            }
            let aggregated = try aggregateFrost(
                msg: info.sighash,
                statechainCommitments: soCommitments,
                selfCommitment: info.selfCommitment,
                statechainSignatures: sigResult.signatureShares,
                selfSignature: job.userSignature,
                statechainPublicKeys: sigResult.publicKeys,
                selfPublicKey: job.signingPublicKey,
                verifyingKey: Data(signingResult.verifyingKey),
                adaptorPublicKey: adaptorPubKey
            )
            let adaptorSigHex = aggregated.hexString
            let transferLeaf = transferLeavesByID[info.leafID]
            let rawRefundHex = Data(transferLeaf?.intermediateRefundTx ?? Data()).hexString
            let directRawRefundHex = Data(transferLeaf?.intermediateDirectRefundTx ?? Data()).hexString
            let directFromCpfpRawRefundHex = Data(
                transferLeaf?.intermediateDirectFromCpfpRefundTx ?? Data()
            ).hexString
            return [
                "leaf_id": info.leafID,
                "raw_unsigned_refund_transaction": rawRefundHex,
                "direct_raw_unsigned_refund_transaction": directRawRefundHex,
                "direct_from_cpfp_raw_unsigned_refund_transaction": directFromCpfpRawRefundHex,
                "adaptor_added_signature": adaptorSigHex,
                "direct_adaptor_added_signature": adaptorSigHex,
                "direct_from_cpfp_adaptor_added_signature": adaptorSigHex,
            ]
        }
    }

    /// Query a specific transfer by its ID
    /// A transfer this wallet sent or receives, by id, from the operators' by-id lookup
    /// (`query_transfers_by_id`, the reference SDK's `queryTransfer`): the whole transfer, every
    /// receiver's leaves included.
    func queryTransferById(_ transferId: String) async throws -> Spark_Transfer {
        let client = try await getCoordinatorClient()
        let metadata = try await getAuthMetadata(for: config.coordinatorAddress)

        var request = Spark_QueryTransfersByIdRequest()
        request.transferIds = [transferId]
        request.network = config.networkProto

        let response = try await client.query_transfers_by_id(
            request: ClientRequest(message: request, metadata: metadata)
        )

        guard let transfer = response.transfers.first(where: { $0.id.lowercased() == transferId.lowercased() }) else {
            throw SparkError.invalidResponse("Transfer not found: \(transferId)")
        }
        return transfer
    }
}
