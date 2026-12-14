import Foundation
import CryptoKit
import GRPCCore
import GRPCNIOTransportHTTP2
internal import SparkFrostBindings
import SwiftProtobuf

extension SparkWallet {
    /// Send sats to another Spark wallet identified by its bech32m Spark address
    /// (`spark1...` on mainnet, `sparkrt1...` on regtest). The address must be for the wallet's
    /// network. A Spark invoice is refused with `SparkError.invalidAddress`: sending to it as an
    /// address would ignore its amount, expiry and sender, and the payee would not see it paid.
    ///
    /// `transferId`, and what a failed send reports, work as in
    /// `send(receiverIdentityPublicKey:amountSats:transferId:)`.
    public func send(
        receiverSparkAddress: String,
        amountSats: Int64,
        transferId: String? = nil
    ) async throws -> SparkTransfer {
        let receiver = try SparkAddress.decode(receiverSparkAddress, network: config.network)
        return try await send(receiverIdentityPublicKey: receiver, amountSats: amountSats, transferId: transferId)
    }

    /// Validate the arguments of a Spark transfer before any leaf is selected or swapped.
    static func validateSendArguments(receiverIdentityPublicKey: Data, amountSats: Int64) throws {
        guard amountSats > 0 else {
            throw SparkError.invalidArgument("amountSats must be positive, got \(amountSats)")
        }
        guard receiverIdentityPublicKey.count == 33,
              receiverIdentityPublicKey.first == 0x02 || receiverIdentityPublicKey.first == 0x03 else {
            throw SparkError.invalidArgument("receiverIdentityPublicKey must be a 33-byte compressed secp256k1 public key")
        }
    }

    /// Send sats to the Spark wallet whose identity key is `receiverIdentityPublicKey`.
    ///
    /// A send can commit after its start call failed, so a failed call is looked up on every
    /// operator before anything is reported. A send that committed returns its transfer. One whose
    /// outcome the operators cannot show yet throws `SparkError.sendOutcomeUnknown`: resolve it with
    /// `resolveSendOutcome(transferId:)` before paying again, over Spark or any other rail. One
    /// that can never commit throws the send's own error.
    ///
    /// - Parameter transferId: The send's id, a UUID other than nil; one is chosen when it is nil.
    ///   Retry a send whose outcome is unknown under the same id: the operators commit an id at
    ///   most once, and a send already committed under it throws `SparkError.transferIdInUse`
    ///   with that transfer. Move to a new id only once `resolveSendOutcome(transferId:)` reports
    ///   `.notSent`. The wallet remembers unresolved sends in memory only.
    public func send(
        receiverIdentityPublicKey: Data,
        amountSats: Int64,
        transferId: String? = nil
    ) async throws -> SparkTransfer {
        try Self.validateSendArguments(receiverIdentityPublicKey: receiverIdentityPublicKey, amountSats: amountSats)
        let callerTransferId = try LightningValidator.normalizeTransferId(transferId)
        // A caller's id is never swapped for a new one: the caller may send again under it, and two
        // ids could then both commit.
        let transferID = callerTransferId ?? UUID().uuidString.lowercased()
        // One send at a time under an id. The operators already commit an id at most once; this
        // keeps what the caller is told about the id clear.
        guard sendAttempts.start(transferID) else {
            throw SparkError.sendOutcomeUnknown(
                transferId: transferID, reason: "an earlier send under this transfer id is still under way"
            )
        }
        defer { sendAttempts.finish(transferID) }

        return try await spendLock.run {
            let leaves: [SparkLeaf]
            do {
                leaves = try await self.selectLeavesWithSwap(amountSats: amountSats)
            } catch {
                throw self.earlierSendStaysOpen(callerTransferId, error)
            }
            let attempt = SparkSendAttempt(
                transferId: transferID, idFromCaller: callerTransferId != nil, retriesRefusedAttempt: false,
                leaves: leaves, receiver: receiverIdentityPublicKey
            )
            return try await self.send(attempt, callerTransferId: callerTransferId) {
                try await self.selectLeavesWithSwap(amountSats: amountSats)
            }
        }
    }

    /// Transfer exactly `selectedLeaves` to the receiver in one Spark transfer, under an id the SDK
    /// chooses. A failed start call is looked up as in
    /// `send(receiverIdentityPublicKey:amountSats:transferId:)`, and a refused one resends the
    /// same leaves.
    func transferLeaves(_ selectedLeaves: [SparkLeaf], receiverIdentityPublicKey: Data) async throws -> SparkTransfer {
        let transferID = UUID().uuidString.lowercased()
        guard sendAttempts.start(transferID) else {
            throw SparkError.sendOutcomeUnknown(
                transferId: transferID, reason: "an earlier send under this transfer id is still under way"
            )
        }
        defer { sendAttempts.finish(transferID) }
        let attempt = SparkSendAttempt(
            transferId: transferID, idFromCaller: false, retriesRefusedAttempt: false,
            leaves: selectedLeaves, receiver: receiverIdentityPublicKey
        )
        return try await spendLock.run {
            try await self.send(attempt, callerTransferId: nil) { selectedLeaves }
        }
    }

    /// Sends `attempt`, and once more under its id if the operators refused it for an unavailable
    /// leaf and none holds a row, from the leaves `reselect` gives.
    private func send(
        _ attempt: SparkSendAttempt,
        callerTransferId: String?,
        reselect: () async throws -> [SparkLeaf]
    ) async throws -> SparkTransfer {
        switch try await sendResolvingOutcome(attempt) {
        case .sent(let transfer):
            return transfer
        case .notStarted(let error):
            throw earlierSendStaysOpen(callerTransferId, error)
        case .refused(let refusal):
            return try await resendRefused(attempt, refusal: refusal, reselect: reselect)
        }
    }

    /// What became of a send reported with `SparkError.sendOutcomeUnknown`. Unlike
    /// `getTransfer(id:)`, which asks only the coordinator, it can tell a send that unwound from
    /// one still in flight, once every participant (every operator but the coordinator) holds a
    /// row under its id.
    ///
    /// `.unknown` means the operators cannot show either yet. A send that some participant never
    /// stored stays unknown, since that participant could still take a copy of the call. Sending
    /// the same payment again under the same `transferId` settles it.
    ///
    /// The stored transfer is checked against what the send carried while this wallet remembers
    /// the send, in memory. Otherwise only the sender can be checked, so a reused id reads as
    /// whichever request holds it.
    public func resolveSendOutcome(transferId: String) async throws -> SendOutcome {
        let id = try LightningValidator.normalizeTransferId(transferId) ?? transferId
        let attempt = sendAttempts.unresolvedAttempt(id) ?? AttemptedSend(transferId: id)
        let identity = signer.identityPublicKey
        switch await outcomeOfFailedSend(attempt, lookup: .standard) {
        // A refusal alone does not show the send can never commit.
        case .unknown, .refused:
            return .unknown
        case .notSent:
            sendAttempts.settle(id)
            return .notSent
        case .committed(let transfer):
            sendAttempts.settle(id)
            return .committed(SparkTransfer(transfer, wallet: identity))
        case .idInUse(let transfer):
            sendAttempts.settle(id)
            return .idInUse(SparkTransfer(transfer, wallet: identity))
        }
    }

    /// Sends one attempt. A start call that fails is looked up before anything is reported: see
    /// `send(receiverIdentityPublicKey:amountSats:transferId:)`.
    private func sendResolvingOutcome(_ attempt: SparkSendAttempt) async throws -> SendAttemptResult {
        let prepared: PreparedTransfer
        do {
            prepared = try await prepareTransfer(attempt)
        } catch {
            return .notStarted(error)
        }
        let identity = signer.identityPublicKey
        let failure: StartTransferFailure
        switch await startTransfer(prepared) {
        case .success(let transfer):
            sendAttempts.settle(attempt.transferId)
            return .sent(SparkTransfer(transfer, wallet: identity))
        case .failure(let startFailure):
            failure = startFailure
        }

        // A refusal of the request answers only the copy that got it. One sent before it, by this
        // client or by a layer below it that this client cannot see, may have committed. So only a
        // call that never went out is not looked up, and under an id that may carry an earlier
        // attempt, not even that.
        let earlierAttempt = attempt.idFromCaller || attempt.retriesRefusedAttempt
        guard earlierAttempt || failure.resent || !failure.failedBeforeDispatch else {
            throw failure.error
        }
        var lookedUp = attempt.attempted
        // A refusal says something about the send only for a call sent once, under a fresh id the
        // SDK chose. After a resend it answers only the last copy.
        if !earlierAttempt && !failure.resent {
            lookedUp.refusedForUnavailableLeaf = Self.refusedForUnavailableLeaf(failure.error)
            lookedUp.refusedOnRequest = Self.refusedOnRequest(failure.error)
        }
        switch await outcomeOfFailedSend(lookedUp, lookup: .standard) {
        case .committed(let transfer):
            sendAttempts.settle(attempt.transferId)
            return .sent(SparkTransfer(transfer, wallet: identity))
        case .idInUse(let transfer):
            sendAttempts.settle(attempt.transferId)
            throw SparkError.transferIdInUse(
                transferId: attempt.transferId, transfer: SparkTransfer(transfer, wallet: identity)
            )
        case .unknown:
            // Kept without its refusal: once the caller has the id, another send under it may be
            // on its way, which a later lookup cannot see.
            sendAttempts.recordUnresolved(attempt.attempted)
            throw SparkError.sendOutcomeUnknown(transferId: attempt.transferId, reason: String(describing: failure.error))
        case .notSent:
            sendAttempts.settle(attempt.transferId)
            throw failure.error
        case .refused:
            return .refused(failure.error)
        }
    }

    /// The operators refused `refused` for an unavailable leaf, and none holds a row under its id.
    /// A late copy of that call, made below the SDK or replayed by an operator that received it,
    /// could still commit once the other flow lets go of the leaf. So the send goes out again under
    /// the same id, once, from the leaves `reselect` gives: an id commits at most once.
    private func resendRefused(
        _ refused: SparkSendAttempt, refusal: any Swift.Error, reselect: () async throws -> [SparkLeaf]
    ) async throws -> SparkTransfer {
        let leaves: [SparkLeaf]
        do {
            leaves = try await reselect()
        } catch {
            return try await refusedSendLeftOpen(refused, refusal: refusal, resendError: error)
        }
        let resend = SparkSendAttempt(
            transferId: refused.transferId, idFromCaller: false, retriesRefusedAttempt: true,
            leaves: leaves, receiver: refused.receiver
        )
        switch try await sendResolvingOutcome(resend) {
        case .sent(let transfer):
            return transfer
        case .notStarted(let error), .refused(let error):
            return try await refusedSendLeftOpen(refused, refusal: refusal, resendError: error)
        }
    }

    /// A refusal left the send's id with no row on any operator, and no resend under that id went
    /// out. A late copy of the refused call could still commit, so the send is unknown, unless the
    /// operators now show what became of one: the selection before the resend gave it time.
    private func refusedSendLeftOpen(
        _ refused: SparkSendAttempt, refusal: any Swift.Error, resendError: any Swift.Error
    ) async throws -> SparkTransfer {
        let attempt = refused.attempted
        switch await outcomeOfFailedSend(attempt, lookup: .lateCopy) {
        case .committed(let transfer):
            sendAttempts.settle(refused.transferId)
            return SparkTransfer(transfer, wallet: signer.identityPublicKey)
        case .notSent:
            // Every participant holds a row under the id, which refuses any copy.
            sendAttempts.settle(refused.transferId)
            throw refusal
        default:
            sendAttempts.recordUnresolved(attempt)
            throw SparkError.sendOutcomeUnknown(
                transferId: refused.transferId,
                reason: "\(refusal); the resend under the same id could not go out: \(resendError)"
            )
        }
    }

    /// A send under a caller's id that fails before going out leaves an earlier send under that id
    /// as open as it was. It is reported unknown again, so the caller keeps the id rather than
    /// paying under a new one. An id the SDK chose has no earlier send.
    func earlierSendStaysOpen(_ callerTransferId: String?, _ error: any Swift.Error) -> any Swift.Error {
        guard let callerTransferId, sendAttempts.unresolvedAttempt(callerTransferId) != nil else {
            return error
        }
        return SparkError.sendOutcomeUnknown(
            transferId: callerTransferId,
            reason: "an earlier send under this transfer id is unresolved, and this one could not go out: \(error)"
        )
    }

    /// Whether the operators refused the request itself as malformed. No other copy of the call
    /// causes one, though one can arrive after other operators prepared. It answers only the copy
    /// that got it, so the send is still looked up.
    ///
    /// Never add a code that another copy of the call can cause: a duplicate id, a locked leaf, or a
    /// rate or concurrency limit (RESOURCE_EXHAUSTED). UNAUTHENTICATED is not one either: it
    /// refuses the token, not the request.
    static func refusedOnRequest(_ error: any Swift.Error) -> Bool {
        (error as? RPCError)?.code == .invalidArgument
    }

    /// Whether the coordinator refused the start call because a leaf was unavailable, such as one
    /// another device spent. Matched on the message. Other FAILED_PRECONDITION refusals do not
    /// count: a feature switch flipped between a call and a copy of it refuses the copy while the
    /// call, already past the switch, goes on to commit.
    static func refusedForUnavailableLeaf(_ error: any Swift.Error) -> Bool {
        guard let error = error as? RPCError else {
            return false
        }
        return error.code == .failedPrecondition && error.message.contains("is not available to transfer")
    }

    /// What became of a send whose start call failed, read from every operator. It never throws.
    func outcomeOfFailedSend(_ attempt: AttemptedSend, lookup: FailedSendLookup) async -> FailedSendOutcome {
        let transferId = attempt.transferId
        let callTimeout = lookup.callTimeout
        return await SendOutcomeRules.outcomeOfFailedSend(
            attempt, identityPublicKey: signer.identityPublicKey, lookup: lookup
        ) { [self] in
            await lookupSendViews([transferId], callTimeout: callTimeout)[transferId]
        }
    }

    /// What each operator reports for these ids. One call per operator covers every id, and
    /// participants are asked only about the ids the coordinator could not settle. A failed or
    /// timed-out call reads as unreachable.
    func lookupSendViews(_ transferIds: [String], callTimeout: Duration) async -> [String: SendViews] {
        let coordinatorAddress = config.coordinatorAddress
        let participantAddresses = config.signingOperatorAddresses.filter { $0 != coordinatorAddress }
        let coordinatorViews = await queryOperatorViews(coordinatorAddress, transferIds: transferIds, callTimeout: callTimeout)
        let unsettled = transferIds.filter { id in
            if case .present = coordinatorViews[id] {
                return false
            }
            return true
        }
        var participantViews: [[String: OperatorView]] = []
        if !unsettled.isEmpty {
            participantViews = await withTaskGroup(of: (Int, [String: OperatorView]).self) { group in
                for (index, address) in participantAddresses.enumerated() {
                    group.addTask {
                        (index, await self.queryOperatorViews(address, transferIds: unsettled, callTimeout: callTimeout))
                    }
                }
                var byIndex: [Int: [String: OperatorView]] = [:]
                for await (index, views) in group {
                    byIndex[index] = views
                }
                return participantAddresses.indices.map { byIndex[$0] ?? [:] }
            }
        }
        var views: [String: SendViews] = [:]
        for id in transferIds {
            let coordinator = coordinatorViews[id] ?? .unreachable
            if case .present = coordinator {
                views[id] = SendViews(coordinator: coordinator, participants: [])
            } else {
                views[id] = SendViews(coordinator: coordinator, participants: participantViews.map { $0[id] ?? .unreachable })
            }
        }
        return views
    }

    /// What one operator reports for each id, in one call bounded by `callTimeout`, the session
    /// token's included.
    private func queryOperatorViews(
        _ address: String, transferIds: [String], callTimeout: Duration
    ) async -> [String: OperatorView] {
        let network = config.networkProto
        let answer = await SendOutcomeRules.value(within: callTimeout) { [self] () async -> [Spark_Transfer]? in
            do {
                let client = try await connectionManager.getSparkClient(for: address)
                var request = Spark_QueryTransfersByIdRequest()
                request.transferIds = transferIds
                request.network = network
                var options = CallOptions.defaults
                options.timeout = callTimeout
                let response = try await client.query_transfers_by_id(
                    request: ClientRequest(message: request, metadata: try await getAuthMetadata(for: address)),
                    options: options
                )
                return response.transfers
            } catch {
                return nil
            }
        }
        guard case let transfers?? = answer else {
            return Dictionary(transferIds.map { ($0, OperatorView.unreachable) }, uniquingKeysWith: { first, _ in first })
        }
        var views = Dictionary(transferIds.map { ($0, OperatorView.absent) }, uniquingKeysWith: { first, _ in first })
        for transfer in transfers {
            // Only the ids asked about, and one transfer each: an operator holds one row per id.
            let id = transfer.id.lowercased()
            if case .absent = views[id] {
                views[id] = .present(transfer)
            }
        }
        return views
    }

    /// Sends a prepared start call. Everything the request needs is built before this, so a
    /// failure here means the call had begun.
    private func startTransfer(_ prepared: PreparedTransfer) async -> Result<Spark_Transfer, StartTransferFailure> {
        let attempts = CallAttemptLog()
        do {
            let response = try await CallAttemptLog.$current.withValue(attempts) {
                try await prepared.client.start_transfer_v2(
                    request: ClientRequest(message: prepared.request, metadata: prepared.metadata)
                )
            }
            guard response.hasTransfer else {
                return .failure(StartTransferFailure(
                    error: SparkError.invalidResponse("the coordinator answered start_transfer_v2 without a transfer"),
                    resent: attempts.resent, failedBeforeDispatch: false
                ))
            }
            return .success(response.transfer)
        } catch {
            return .failure(StartTransferFailure(
                error: error, resent: attempts.resent, failedBeforeDispatch: attempts.failedBeforeDispatch
            ))
        }
    }

    /// Builds an attempt's start call: the operators' nonce commitments, the refund signing jobs
    /// and the key tweak package. Nothing has gone out to start the transfer yet.
    private func prepareTransfer(_ attempt: SparkSendAttempt) async throws -> PreparedTransfer {
        let selectedLeaves = attempt.leaves
        let receiverIdentityPublicKey = attempt.receiver
        let client = try await getCoordinatorClient()
        let metadata = try await getAuthMetadata(for: config.coordinatorAddress)
        let networkStr = config.networkString

        let soListResponse = try await client.get_signing_operator_list(
            request: ClientRequest(message: Google_Protobuf_Empty(), metadata: metadata)
        )
        let soOperators = soListResponse.signingOperators

        // Get SO signing commitments (count=3: cpfp, direct, directFromCpfp)
        let leafIDs = selectedLeaves.map(\.id)
        var commitmentsRequest = Spark_GetSigningCommitmentsRequest()
        commitmentsRequest.count = 3
        commitmentsRequest.nodeIds = leafIDs
        let commitmentsResponse = try await client.get_signing_commitments(
            request: ClientRequest(message: commitmentsRequest, metadata: metadata)
        )
        let allCommitments = commitmentsResponse.signingCommitments
        guard allCommitments.count >= 3 * selectedLeaves.count else {
            throw SparkError.invalidResponse(
                "Got \(allCommitments.count) signing commitments, need \(3 * selectedLeaves.count)"
            )
        }

        var cpfpRefundJobs: [Spark_UserSignedTxSigningJob] = []
        var directRefundJobs: [Spark_UserSignedTxSigningJob] = []
        var directFromCpfpRefundJobs: [Spark_UserSignedTxSigningJob] = []

        let transferID = attempt.transferId
        let expiryTime = Google_Protobuf_Timestamp(date: serverClock.now().addingTimeInterval(16 * 24 * 60 * 60))

        for i in 0..<selectedLeaves.count {
            let leaf = selectedLeaves[i]
            let node = leaf.node
            let oldSigningKey = try signer.deriveLeafSigningKey(leaf.id)
            let verifyingKey = Data(node.verifyingPublicKey)

            let cpfpCommitments = allCommitments[i].signingNonceCommitments
            let directCommitments = allCommitments[i + selectedLeaves.count].signingNonceCommitments
            let directFromCpfpCommitments = allCommitments[i + 2 * selectedLeaves.count].signingNonceCommitments

            let (cpfpSequence, directSequence) = try Self.computeNextSequences(from: Data(node.refundTx))

            let refundTrio = try Self.leafRefundTrio(
                node: node,
                receivingPubkey: receiverIdentityPublicKey,
                network: networkStr,
                sequence: cpfpSequence,
                directSequence: directSequence
            )

            cpfpRefundJobs.append(try FrostSigningHelper.buildSigningJob(
                leafID: leaf.id, signingKey: oldSigningKey, verifyingKey: verifyingKey,
                rawTx: refundTrio.cpfpRefund.tx, sighash: refundTrio.cpfpRefund.sighash,
                soCommitments: cpfpCommitments
            ))

            if let directRefund = refundTrio.directRefund {
                directRefundJobs.append(try FrostSigningHelper.buildSigningJob(
                    leafID: leaf.id, signingKey: oldSigningKey, verifyingKey: verifyingKey,
                    rawTx: directRefund.tx, sighash: directRefund.sighash,
                    soCommitments: directCommitments
                ))
            }

            directFromCpfpRefundJobs.append(try FrostSigningHelper.buildSigningJob(
                leafID: leaf.id, signingKey: oldSigningKey, verifyingKey: verifyingKey,
                rawTx: refundTrio.directFromCpfpRefund.tx, sighash: refundTrio.directFromCpfpRefund.sighash,
                soCommitments: directFromCpfpCommitments
            ))
        }

        let (_, tweakPackage) = try KeyTweakHelper.buildSendPackage(
            transferID: transferID,
            leaves: selectedLeaves,
            receiverPubKey: receiverIdentityPublicKey,
            signer: signer,
            soOperators: soOperators,
            signingOperatorConfigs: config.signingOperators,
            threshold: config.signingThreshold
        )

        var transferPackage = Spark_TransferPackage()
        transferPackage.userSignature = tweakPackage.signature
        transferPackage.hashVariant = .v2
        transferPackage.leavesToSend = cpfpRefundJobs
        transferPackage.directLeavesToSend = directRefundJobs
        transferPackage.directFromCpfpLeavesToSend = directFromCpfpRefundJobs
        for (soID, cipher) in tweakPackage.keyTweakPackage {
            transferPackage.keyTweakPackage[soID] = cipher
        }

        var transferRequest = Spark_StartTransferRequest()
        transferRequest.transferID = transferID
        transferRequest.ownerIdentityPublicKey = signer.identityPublicKey
        transferRequest.receiverIdentityPublicKey = receiverIdentityPublicKey
        transferRequest.expiryTime = expiryTime
        transferRequest.transferPackage = transferPackage

        return PreparedTransfer(client: client, metadata: metadata, request: transferRequest)
    }

    /// A leaf's refund transactions paying `receivingPubkey` at the given sequences: the CPFP
    /// refund, the direct-from-CPFP refund, and a direct refund when `directNodeTxForRefund`
    /// allows one.
    static func leafRefundTrio(
        node: Spark_TreeNode,
        receivingPubkey: Data,
        network: String,
        sequence: UInt32,
        directSequence: UInt32
    ) throws -> RefundTxTrioResult {
        try refundTxTrio(
            cpfpNodeTx: Data(node.nodeTx),
            directNodeTx: try directNodeTxForRefund(node),
            receivingPubkey: receivingPubkey,
            network: network,
            sequences: (cpfp: sequence, direct: directSequence)
        )
    }

    /// The direct node transaction a leaf's direct refund spends, or nil when the leaf has none or
    /// is a zero-timelock node. The operators reject a direct refund for a zero node ("zero nodes
    /// must not have a direct refund tx"), and zero-timelock renewal leaves exactly that shape: a
    /// timelock-0 node transaction together with a direct one. Mirrors the reference SDK's
    /// `isZeroNode` check in its refund builders. (Lightning HTLC refunds follow a different rule:
    /// the operators expect a direct HTLC refund whenever a direct node transaction exists.)
    static func directNodeTxForRefund(_ node: Spark_TreeNode) throws -> Data? {
        guard !node.directTx.isEmpty, try !isZeroTimelockNode(Data(node.nodeTx)) else {
            return nil
        }
        return Data(node.directTx)
    }

    /// A refund timelock rounded down to the 100-block interval. The operators validate every
    /// successor refund against the rounded value (`RoundDownToTimelockInterval`), so a leaf whose
    /// timelock is not a multiple of 100 — 740, left by older SDKs — counts as 700.
    static func roundedTimelock(_ timelock: UInt32) -> UInt32 {
        timelock - timelock % sparkTimeLockInterval
    }

    /// Whether a leaf with this refund timelock can be transferred, swapped or exited without a
    /// renewal first. The operators require the rounded timelock to stay above 100 so the next
    /// refund does not reach zero (`ValidateRenewalTimelockFloor`): a refund timelock of at least
    /// 200. Leaves at 100…199 need renewing; below 100 they cannot be renewed either.
    static func isTransferableRefundTimelock(_ timelock: UInt32) -> Bool {
        roundedTimelock(timelock) > sparkTimeLockInterval
    }

    /// The next CPFP and direct refund sequences for a transfer, swap or cooperative exit: the
    /// current refund timelock rounded down to the interval, minus 100, and the direct refunds 50
    /// above that — exactly what the operators expect (`ValidateSequence`), and what the
    /// reference SDK builds (`createDecrementedTimelockRefundTxs` with `enforceTimelocks`). A raw
    /// decrement produced 640 for a leaf at 740 where the operators require 600. Bit 30 is kept.
    /// Lightning HTLC refunds use `htlcSequences` instead: they are not rounded.
    static func computeNextSequences(from refundTxData: Data) throws -> (cpfp: UInt32, direct: UInt32) {
        let rawSequence = try parseSequenceFromRawTx(refundTxData)
        let currentTimelock = rawSequence & 0xFFFF
        let bit30 = rawSequence & (1 << 30)
        // Checked before subtracting: an unchecked decrement used to underflow and trap.
        guard isTransferableRefundTimelock(currentTimelock) else {
            throw SparkError.leafTimelockExhausted(
                "Leaf timelock exhausted (\(currentTimelock), rounded \(roundedTimelock(currentTimelock)) <= "
                    + "\(sparkTimeLockInterval)); needs renewal before it can move"
            )
        }
        let nextTimelock = roundedTimelock(currentTimelock) - sparkTimeLockInterval
        return (bit30 | nextTimelock, bit30 | (nextTimelock + sparkDirectTimelockOffset))
    }

    /// Whether the leaf can be transferred, swapped or exited without an operator renewal
    /// (`isTransferableRefundTimelock` on its refund transaction).
    static func timelockCanDecrement(_ refundTxData: Data) -> Bool {
        // An unparseable refund tx is treated as exhausted: the leaf is skipped rather than
        // crashing the caller or being handed to the coordinator with a bogus sequence.
        guard let sequence = try? parseSequenceFromRawTx(refundTxData) else { return false }
        return isTransferableRefundTimelock(sequence & 0xFFFF)
    }
}

/// One attempt of a Spark send.
struct SparkSendAttempt: Sendable {
    let transferId: String
    /// A caller's id may already carry an earlier attempt of its own. A fresh id the SDK chose
    /// cannot.
    let idFromCaller: Bool
    /// Resends under the id of an attempt the operators refused. A late copy of that attempt could
    /// still commit, so its transfer is this payment too.
    let retriesRefusedAttempt: Bool
    let leaves: [SparkLeaf]
    let receiver: Data

    /// The attempt as a lookup checks it. Either attempt's transfer under a refused id would be this
    /// payment, so a resend is matched by its sender alone.
    var attempted: AttemptedSend {
        AttemptedSend(
            transferId: transferId,
            leafReceivers: retriesRefusedAttempt
                ? nil
                : Dictionary(leaves.map { ($0.id, receiver) }, uniquingKeysWith: { first, _ in first })
        )
    }
}

/// What one attempt of a Spark send came to, short of an error to report.
enum SendAttemptResult {
    case sent(SparkTransfer)
    /// It failed before its start call began, and left no transfer anywhere.
    case notStarted(any Swift.Error)
    /// The operators refused it for an unavailable leaf, and none holds a row under its id: see
    /// `SendOutcomeRules.refusedLeavingNoRow`.
    case refused(any Swift.Error)
}

/// A start call, built and ready to go out.
struct PreparedTransfer {
    let client: Spark_SparkService.Client<HTTP2ClientTransport.Posix>
    let metadata: Metadata
    let request: Spark_StartTransferRequest
}

/// A start call that failed after it began, so it may have left a transfer.
struct StartTransferFailure: Swift.Error {
    let error: any Swift.Error
    /// The transport sent the call more than once, and an earlier copy may have reached a handler:
    /// the error answers only the last. See `CallAttemptLog.resent`.
    let resent: Bool
    /// No copy of the call reached a handler. See `CallAttemptLog.failedBeforeDispatch`.
    let failedBeforeDispatch: Bool
}
