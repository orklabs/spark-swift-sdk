import Foundation
import SparkFrostBindings
import Testing
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
@testable import SparkSDK

/// A signing-operator stand-in on a local HTTP/2 port, for exercising the SDK's real transport
/// stack (connection manager, interceptors, authenticator) without mainnet.
///
/// It issues session tokens through the real authn RPCs (`session-1`, `session-2`, …) and answers
/// SparkService calls. Tokens the `rejects` predicate names are refused with UNAUTHENTICATED the
/// way an operator does: before any response headers (its auth interceptor), or after them when an
/// earlier operator interceptor already set a header such as `x-trace-id`.
actor FakeOperatorState {
    enum Rejection: Sendable {
        case beforeHeaders
        case afterHeaders
    }

    /// How the event subscription behaves after its `connected` event.
    enum Subscription: Sendable, Equatable {
        /// The stream ends.
        case end
        /// One heartbeat, then 3 s of silence (the local server waits for it before stopping).
        case heartbeatThenSilence
        /// 3 s of silence, without heartbeats.
        case silence
        /// These messages, then the stream ends.
        case messages([Spark_SubscribeToEventsResponse])
    }

    let rejection: Rejection
    private(set) var subscription: Subscription = .end
    /// How far the operator's clock is from the device's; its answers carry its `date`.
    private(set) var clockOffset: TimeInterval = 0
    /// What `generate_deposit_address` and `generate_static_deposit_address` hand out.
    let depositAddress: Spark_Address
    private let rejects: @Sendable (_ token: String) -> Bool
    /// Session tokens handed out by `verify_challenge`, in order.
    private(set) var issuedTokens: [String] = []
    /// Challenges handed out by `get_challenge`.
    private(set) var challengesIssued = 0
    /// Errors the next `verify_challenge` calls fail with, in order.
    private var verifyFailures: [RPCError] = []
    /// How long `verify_challenge` takes.
    private(set) var verifyDelay: Duration = .zero
    /// `"<method> <authorization header>"` for every SparkService call received.
    private(set) var calls: [String] = []
    /// What `query_pending_transfers` returns, in one page.
    private(set) var pendingTransfers: [Spark_Transfer] = []
    /// Lightning sends `query_htlc` reports as held, matched by transfer id.
    private(set) var heldSends: [Spark_PreimageRequestWithTransfer] = []
    /// Transfers `query_transfers_by_id` knows, matched by id.
    private(set) var knownTransfers: [Spark_Transfer] = []
    /// The filter of every `query_all_transfers` call, in order.
    private(set) var transferFilters: [Spark_TransferFilter] = []
    /// Token outputs `query_token_outputs` returns, in one page.
    private(set) var tokenOutputs: [SparkToken_OutputWithPreviousTransactionData] = []
    /// Token identifiers per `query_token_metadata` call; more than 500 are refused, as the
    /// operators refuse them.
    private(set) var metadataRequestSizes: [Int] = []
    /// Whether `query_token_metadata` fails.
    private(set) var failsTokenMetadata = false
    /// The outputs (`TokenOutputLocks.key`) each `broadcast_transaction` spends, in order.
    private(set) var startedSpends: [[String]] = []
    /// What `broadcast_transaction` does with a V3 transaction.
    enum Broadcast: Sendable {
        /// Refuses it.
        case refuse
        /// Finalizes it as the operators do (`FakeOperator.finalize`), then alters the answer as a
        /// dishonest coordinator would.
        case finalize(tamper: @Sendable (inout SparkToken_FinalTokenTransaction) -> Void = { _ in })
    }
    private(set) var broadcast: Broadcast = .refuse
    /// Each `broadcast_transaction` request and its `x-idempotency-key`, in order.
    private(set) var broadcasts: [(request: SparkToken_BroadcastTransactionRequest, idempotencyKey: String?)] = []
    /// Nodes `query_nodes` pages through by id, as the operators page an owner query.
    private(set) var nodes: [Spark_TreeNode] = []
    /// `(limit, offset)` of every `query_nodes` call.
    private(set) var nodePages: [[Int64]] = []
    /// Every `query_nodes` request, in order.
    private(set) var nodeQueries: [Spark_QueryNodesRequest] = []
    /// Every `get_signing_commitments` request, in order.
    private(set) var commitmentRequests: [Spark_GetSigningCommitmentsRequest] = []
    /// Every `renew_leaf` request and its `x-idempotency-key`, in order.
    private(set) var renewals: [(request: Spark_RenewLeafRequest, idempotencyKey: String?)] = []
    /// What every `initiate_preimage_swap_v3` fails with, unless `preimageSwapAnswer` is set.
    private(set) var preimageSwapError = RPCError(code: .internalError, message: "preimage swap failed")
    /// The transfer every `initiate_preimage_swap_v3` answers with, when set.
    private(set) var preimageSwapAnswer: Spark_Transfer?
    /// What every `query_htlc` fails with, when set.
    private(set) var htlcQueryError: RPCError?
    /// The `x-idempotency-key` of every `initiate_preimage_swap_v3`, in order.
    private(set) var preimageSwapIdempotencyKeys: [String] = []
    /// What `start_transfer_v2` does with a call.
    enum StartTransfer: Sendable {
        /// Commits the transfer, so `query_transfers_by_id` knows it, and answers with it.
        case commit
        /// Commits the transfer, then fails with the error: the answer is lost.
        case commitThenFail(RPCError)
        /// Fails with the error, committing nothing.
        case fail(RPCError)
        /// Refuses the call's token before any headers, and fails the `verify_challenge` calls
        /// after it with these errors, so no new session can be had.
        case refuseToken(thenVerificationsFail: [RPCError])
    }
    /// What `start_transfer_v2` does with each call, in order; the last one repeats.
    private(set) var startTransferScript: [StartTransfer] = [.commit]
    /// Every `start_transfer_v2` request, in order.
    private(set) var startTransferRequests: [Spark_StartTransferRequest] = []
    /// Every `initiate_swap_primary_transfer` request, in order.
    private(set) var swapPrimaryTransferRequests: [Spark_InitiateSwapPrimaryTransferRequest] = []
    /// Every `cooperative_exit_v2` request, in order.
    private(set) var cooperativeExits: [Spark_CooperativeExitRequest] = []
    /// The ids and `grpc-timeout` header of every `query_transfers_by_id` call, in order.
    private(set) var transferQueries: [(ids: [String], timeout: String?)] = []
    /// How long `query_transfers_by_id` takes to answer.
    private(set) var transferQueryDelay: Duration = .zero
    /// The operators `get_signing_operator_list` names, in index order.
    private(set) var signingOperatorIDs: [String] = [FakeOperator.operatorIdentifier]

    init(
        rejection: Rejection = .beforeHeaders,
        depositAddress: Spark_Address = Spark_Address(),
        rejects: @escaping @Sendable (_ token: String) -> Bool
    ) {
        self.rejection = rejection
        self.depositAddress = depositAddress
        self.rejects = rejects
    }

    func failNextVerifications(with errors: [RPCError]) {
        verifyFailures = errors
    }

    func setVerifyDelay(_ delay: Duration) {
        verifyDelay = delay
    }

    func issueChallenge() {
        challengesIssued += 1
    }

    /// The error the current `verify_challenge` fails with, if any.
    func nextVerifyFailure() -> RPCError? {
        verifyFailures.isEmpty ? nil : verifyFailures.removeFirst()
    }

    func issueToken() -> String {
        let token = "session-\(issuedTokens.count + 1)"
        issuedTokens.append(token)
        return token
    }

    func setClockOffset(_ offset: TimeInterval) {
        clockOffset = offset
    }

    /// The operator's current time, as its date header and token expiries state it.
    var now: Date {
        Date().addingTimeInterval(clockOffset)
    }

    /// The headers the operators' `TimestampHeaderInterceptor` adds to every successful answer.
    var timeHeaders: Metadata {
        var metadata = Metadata()
        metadata.addString(ServerClock.dateFormatter.string(from: now), forKey: "date")
        metadata.addString("1", forKey: "x-processing-time-ms")
        return metadata
    }

    func setSubscription(_ subscription: Subscription) {
        self.subscription = subscription
    }

    func setNodes(_ nodes: [Spark_TreeNode]) {
        self.nodes = nodes.sorted { $0.id < $1.id }
    }

    /// Every `recover_watchtower_exited_leaf` request, in order.
    private(set) var watchtowerRecoveries: [Spark_RecoverWatchtowerExitedLeafRequest] = []
    /// What `recover_watchtower_exited_leaf` answers; nil refuses with `FakeOperator.recoveryRefusal`.
    private(set) var watchtowerRecoveryAnswer: Spark_RecoverWatchtowerExitedLeafResponse?
    /// The wallet setting the coordinator keeps.
    let walletSetting = FakeWalletSetting()

    func recordWatchtowerRecovery(_ request: Spark_RecoverWatchtowerExitedLeafRequest) {
        watchtowerRecoveries.append(request)
    }

    func setWatchtowerRecoveryAnswer(_ answer: Spark_RecoverWatchtowerExitedLeafResponse?) {
        watchtowerRecoveryAnswer = answer
    }

    func recordNodeQuery(_ query: Spark_QueryNodesRequest) {
        nodeQueries.append(query)
    }

    func recordCommitmentRequest(_ request: Spark_GetSigningCommitmentsRequest) {
        commitmentRequests.append(request)
    }

    /// Applies a renewal as far as the wallet can see it: the leaf turns AVAILABLE with the
    /// transactions the request signed. Answers the refund decrement and the refund renewal, the
    /// arms a RETURNED leaf takes; nil for any other arm or an unknown leaf.
    func renew(_ request: Spark_RenewLeafRequest, idempotencyKey: String?) -> Spark_RenewLeafResponse.OneOf_RenewResult? {
        renewals.append((request, idempotencyKey))
        guard let index = nodes.firstIndex(where: { $0.id == request.leafID }) else { return nil }
        var node = nodes[index]
        node.status = "AVAILABLE"
        let result: Spark_RenewLeafResponse.OneOf_RenewResult
        switch request.signingJobs {
        case .decrementRefundTimelockSigningJob(let job)?:
            node.refundTx = job.refundTxSigningJob.rawTx
            node.directRefundTx = job.directRefundTxSigningJob.rawTx
            node.directFromCpfpRefundTx = job.directFromCpfpRefundTxSigningJob.rawTx
            result = .decrementRefundTimelockResult(.with { $0.node = node })
        case .renewRefundTimelockSigningJob(let job)?:
            node.nodeTx = job.nodeTxSigningJob.rawTx
            node.directTx = job.directNodeTxSigningJob.rawTx
            node.refundTx = job.refundTxSigningJob.rawTx
            node.directRefundTx = job.directRefundTxSigningJob.rawTx
            node.directFromCpfpRefundTx = job.directFromCpfpRefundTxSigningJob.rawTx
            result = .renewRefundTimelockResult(.with { $0.node = node })
        default:
            return nil
        }
        nodes[index] = node
        return result
    }

    /// The page the operators return: every node without a limit, else at most 100 from `offset`.
    func nodesPage(limit: Int64, offset: Int64) -> [String: Spark_TreeNode] {
        nodePages.append([limit, offset])
        let start = min(Int(offset), nodes.count)
        let end = limit > 0 ? min(start + Int(min(limit, 100)), nodes.count) : nodes.count
        return Dictionary(uniqueKeysWithValues: nodes[start..<end].map { ($0.id, $0) })
    }

    func setTokenOutputs(_ outputs: [SparkToken_OutputWithPreviousTransactionData]) {
        tokenOutputs = outputs
    }

    func setFailsTokenMetadata(_ fails: Bool) {
        failsTokenMetadata = fails
    }

    func recordMetadataRequest(size: Int) {
        metadataRequestSizes.append(size)
    }

    func setBroadcast(_ broadcast: Broadcast) {
        self.broadcast = broadcast
    }

    func recordBroadcast(_ request: SparkToken_BroadcastTransactionRequest, idempotencyKey: String?) {
        startedSpends.append(Self.spends(request.partialTokenTransaction.transferInput))
        broadcasts.append((request, idempotencyKey))
    }

    private static func spends(_ input: SparkToken_TokenTransferInput) -> [String] {
        input.outputsToSpend.map { "\($0.prevTokenTransactionHash.hexString):\($0.prevTokenTransactionVout)" }
    }

    func setPendingTransfers(_ transfers: [Spark_Transfer]) {
        pendingTransfers = transfers
    }

    /// Claims a pending transfer as far as the wallet can see it: the transfer leaves the pending
    /// set, and its leaves turn AVAILABLE with the refunds the request signed. Nil for a transfer
    /// that is not pending.
    func claim(_ request: Spark_ClaimTransferRequest) -> Spark_Transfer? {
        guard let index = pendingTransfers.firstIndex(where: { $0.id == request.transferID }) else { return nil }
        var transfer = pendingTransfers.remove(at: index)
        transfer.status = .completed
        let refunds = Dictionary(uniqueKeysWithValues: request.claimPackage.leavesToClaim.map { ($0.leafID, $0.rawTx) })
        setNodes(nodes + transfer.leaves.map { claimed in
            var node = claimed.leaf
            node.status = "AVAILABLE"
            node.refundTx = refunds[node.id] ?? Data()
            return node
        })
        return transfer
    }

    /// Records a `cooperative_exit_v2` request and takes the leaves it hands over.
    func exit(_ request: Spark_CooperativeExitRequest) -> Spark_Transfer {
        cooperativeExits.append(request)
        let exited = Set(request.transfer.transferPackage.leavesToSend.map(\.leafID))
        nodes.removeAll { exited.contains($0.id) }
        return FakeOperator.committedTransfer(for: request.transfer)
    }

    func know(_ transfer: Spark_Transfer) {
        knownTransfers.append(transfer)
    }

    func setStartTransfer(_ script: [StartTransfer]) {
        startTransferScript = script
    }

    /// Records a `start_transfer_v2` request and returns what to do with it.
    func nextStartTransfer(_ request: Spark_StartTransferRequest) -> StartTransfer {
        startTransferRequests.append(request)
        return startTransferScript.count > 1 ? startTransferScript.removeFirst() : startTransferScript[0]
    }

    func setTransferQueryDelay(_ delay: Duration) {
        transferQueryDelay = delay
    }

    func setSigningOperators(_ ids: [String]) {
        signingOperatorIDs = ids
    }

    func recordTransferQuery(ids: [String], timeout: String?) {
        transferQueries.append((ids, timeout))
    }

    func recordSwapPrimaryTransfer(_ request: Spark_InitiateSwapPrimaryTransferRequest) {
        swapPrimaryTransferRequests.append(request)
    }

    func recordTransferFilter(_ filter: Spark_TransferFilter) {
        transferFilters.append(filter)
    }

    func hold(_ send: Spark_PreimageRequestWithTransfer) {
        heldSends.append(send)
    }

    func failPreimageSwaps(with error: RPCError) {
        preimageSwapError = error
        preimageSwapAnswer = nil
    }

    func answerPreimageSwaps(with transfer: Spark_Transfer) {
        preimageSwapAnswer = transfer
    }

    func failHtlcQueries(with error: RPCError) {
        htlcQueryError = error
    }

    func recordPreimageSwap(idempotencyKey: String) {
        preimageSwapIdempotencyKeys.append(idempotencyKey)
    }

    /// The SparkService methods called, in order.
    var methods: [String] {
        calls.map { String($0.prefix { $0 != " " }) }
    }

    /// Records the call; returns whether its token is accepted.
    func admit(_ method: String, authorization: String) -> Bool {
        calls.append("\(method) \(authorization)")
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : authorization
        return !token.isEmpty && !rejects(token)
    }
}

struct FakeOperator: RegistrableRPCService {
    let state: FakeOperatorState

    static let unauthenticated = RPCError(code: .unauthenticated, message: "failed to verify token: token has expired")

    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        registerAuthn(with: &router)
        registerSparkService(with: &router)
        registerTransferMethods(with: &router)
        registerSendMethods(with: &router)
        registerWithdrawalMethods(with: &router)
        registerWatchtowerMethods(with: &router)
        registerLightningMethods(with: &router)
        registerSettingsMethods(with: &router)
        registerTokenService(with: &router)
        registerTokenTransactions(with: &router)
    }

    static let startRefusal = RPCError(code: .failedPrecondition, message: "the fake operator starts nothing")

    /// A V3 `broadcast_transaction` that records the request and refuses or finalizes it.
    private func registerTokenTransactions<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: SparkToken_SparkTokenService.Method.broadcast_transaction.descriptor,
            deserializer: ProtobufDeserializer<SparkToken_BroadcastTransactionRequest>(),
            serializer: ProtobufSerializer<SparkToken_BroadcastTransactionResponse>()
        ) { [state] request, _ in
            guard await state.admit("broadcast_transaction", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let message = try await ServerRequest(stream: request).message
            await state.recordBroadcast(message, idempotencyKey: Self.idempotencyKey(request.metadata))
            guard case .finalize(let tamper) = await state.broadcast else {
                return StreamingServerResponse(error: Self.startRefusal)
            }
            var response = SparkToken_BroadcastTransactionResponse()
            response.finalTokenTransaction = Self.finalize(message.partialTokenTransaction)
            tamper(&response.finalTokenTransaction)
            response.commitStatus = .commitFinalized
            if case .createInput = message.partialTokenTransaction.tokenInputs {
                response.tokenIdentifier = Self.createdTokenIdentifier
            }
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
    }

    /// The identifier `broadcast_transaction` reports for a created token.
    static let createdTokenIdentifier = Data(repeating: 0x07, count: 32)

    /// What the operators answer a V3 transaction with: the partial transaction, with a
    /// revocation commitment per output and, for a create, the creation entity key.
    static func finalize(_ partial: SparkToken_PartialTokenTransaction) -> SparkToken_FinalTokenTransaction {
        var final = SparkToken_FinalTokenTransaction()
        final.version = partial.version
        final.tokenTransactionMetadata = partial.tokenTransactionMetadata
        switch partial.tokenInputs {
        case .mintInput(let input): final.tokenInputs = .mintInput(input)
        case .transferInput(let input): final.tokenInputs = .transferInput(input)
        case .createInput(var input):
            input.creationEntityPublicKey = Data([0x02]) + Data(repeating: 0x0E, count: 32)
            final.tokenInputs = .createInput(input)
        case nil: break
        }
        final.finalTokenOutputs = partial.partialTokenOutputs.enumerated().map { index, output in
            var finalOutput = SparkToken_FinalTokenOutput()
            finalOutput.partialTokenOutput = output
            finalOutput.revocationCommitment = Data([0x03]) + Data(repeating: UInt8(index), count: 32)
            return finalOutput
        }
        return final
    }

    static func idempotencyKey(_ metadata: Metadata) -> String? {
        metadata[stringValues: "x-idempotency-key"].first { _ in true }
    }

    /// Token outputs and metadata, with the operators' 500-identifier limit on metadata queries.
    private func registerTokenService<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: SparkToken_SparkTokenService.Method.query_token_outputs.descriptor,
            deserializer: ProtobufDeserializer<SparkToken_QueryTokenOutputsRequest>(),
            serializer: ProtobufSerializer<SparkToken_QueryTokenOutputsResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_token_outputs", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = SparkToken_QueryTokenOutputsResponse()
            response.outputsWithPreviousTransactionData = await state.tokenOutputs
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        router.registerHandler(
            forMethod: SparkToken_SparkTokenService.Method.query_token_metadata.descriptor,
            deserializer: ProtobufDeserializer<SparkToken_QueryTokenMetadataRequest>(),
            serializer: ProtobufSerializer<SparkToken_QueryTokenMetadataResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_token_metadata", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let ids = try await ServerRequest(stream: request).message.tokenIdentifiers
            await state.recordMetadataRequest(size: ids.count)
            if await state.failsTokenMetadata {
                return StreamingServerResponse(error: RPCError(code: .internalError, message: "metadata unavailable"))
            }
            guard ids.count <= 500 else {
                return StreamingServerResponse(error: RPCError(
                    code: .invalidArgument, message: "too many token identifiers in filter: got \(ids.count), max 500"
                ))
            }
            var response = SparkToken_QueryTokenMetadataResponse()
            response.tokenMetadata = ids.map { id in
                var meta = SparkToken_TokenMetadata()
                meta.tokenIdentifier = id
                meta.tokenName = "Spam"
                meta.tokenTicker = "SPM"
                meta.maxSupply = Data(repeating: 0, count: 16)
                return meta
            }
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
    }

    /// The token-issuing service: every challenge verifies, and each session token is new.
    private func registerAuthn<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: SparkAuthn_SparkAuthnService.Method.get_challenge.descriptor,
            deserializer: ProtobufDeserializer<SparkAuthn_GetChallengeRequest>(),
            serializer: ProtobufSerializer<SparkAuthn_GetChallengeResponse>()
        ) { [state] _, _ in
            await state.issueChallenge()
            var response = SparkAuthn_GetChallengeResponse()
            response.protectedChallenge.challenge.nonce = Data(repeating: 7, count: 32)
            response.protectedChallenge.challenge.timestamp = Int64(await state.now.timeIntervalSince1970)
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
        router.registerHandler(
            forMethod: SparkAuthn_SparkAuthnService.Method.verify_challenge.descriptor,
            deserializer: ProtobufDeserializer<SparkAuthn_VerifyChallengeRequest>(),
            serializer: ProtobufSerializer<SparkAuthn_VerifyChallengeResponse>()
        ) { [state] _, _ in
            try await Task.sleep(for: await state.verifyDelay)
            if let failure = await state.nextVerifyFailure() {
                return StreamingServerResponse(error: failure)
            }
            var response = SparkAuthn_VerifyChallengeResponse()
            response.sessionToken = await state.issueToken()
            response.expirationTimestamp = Int64(await state.now.addingTimeInterval(3_600).timeIntervalSince1970)
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
    }

    private func registerSparkService<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.query_nodes.descriptor,
            deserializer: ProtobufDeserializer<Spark_QueryNodesRequest>(),
            serializer: ProtobufSerializer<Spark_QueryNodesResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_nodes", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let query = try await ServerRequest(stream: request).message
            await state.recordNodeQuery(query)
            var response = Spark_QueryNodesResponse()
            response.nodes = await state.nodesPage(limit: query.limit, offset: query.offset)
            response.offset = -1
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.generate_deposit_address.descriptor,
            deserializer: ProtobufDeserializer<Spark_GenerateDepositAddressRequest>(),
            serializer: ProtobufSerializer<Spark_GenerateDepositAddressResponse>()
        ) { [state] request, _ in
            guard await state.admit("generate_deposit_address", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = Spark_GenerateDepositAddressResponse()
            response.depositAddress = state.depositAddress
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.generate_static_deposit_address.descriptor,
            deserializer: ProtobufDeserializer<Spark_GenerateStaticDepositAddressRequest>(),
            serializer: ProtobufSerializer<Spark_GenerateStaticDepositAddressResponse>()
        ) { [state] request, _ in
            guard await state.admit("generate_static_deposit_address", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = Spark_GenerateStaticDepositAddressResponse()
            response.depositAddress = state.depositAddress
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.query_all_transfers.descriptor,
            deserializer: ProtobufDeserializer<Spark_TransferFilter>(),
            serializer: ProtobufSerializer<Spark_QueryTransfersResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_all_transfers", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            await state.recordTransferFilter(try await ServerRequest(stream: request).message)
            var response = Spark_QueryTransfersResponse()
            response.offset = -1
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
    }

    /// Transfers, Lightning sends and the event subscription.
    private func registerTransferMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.query_pending_transfers.descriptor,
            deserializer: ProtobufDeserializer<Spark_TransferFilter>(),
            serializer: ProtobufSerializer<Spark_QueryTransfersResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_pending_transfers", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = Spark_QueryTransfersResponse()
            if try await ServerRequest(stream: request).message.offset == 0 {
                response.transfers = await state.pendingTransfers
            }
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.query_transfers_by_id.descriptor,
            deserializer: ProtobufDeserializer<Spark_QueryTransfersByIdRequest>(),
            serializer: ProtobufSerializer<Spark_QueryTransfersResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_transfers_by_id", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let message = try await ServerRequest(stream: request).message
            await state.recordTransferQuery(
                ids: message.transferIds, timeout: request.metadata[stringValues: "grpc-timeout"].first { _ in true }
            )
            let delay = await state.transferQueryDelay
            if delay > .zero {
                try await Task.sleep(for: delay)
            }
            let ids = Set(message.transferIds.map { $0.lowercased() })
            var response = Spark_QueryTransfersResponse()
            response.transfers = await state.knownTransfers.filter { ids.contains($0.id) }
            response.offset = -1
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        registerRenewalMethods(with: &router)
        router.registerHandler(
            forMethod: Spark_SparkService.Method.subscribe_to_events.descriptor,
            deserializer: ProtobufDeserializer<Spark_SubscribeToEventsRequest>(),
            serializer: ProtobufSerializer<Spark_SubscribeToEventsResponse>()
        ) { [state] request, _ in
            guard await state.admit("subscribe_to_events", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let subscription = await state.subscription
            return StreamingServerResponse { writer in
                var event = Spark_SubscribeToEventsResponse()
                event.connected = Spark_ConnectedEvent()
                try await writer.write(event)
                if case .messages(let messages) = subscription {
                    for message in messages {
                        try await writer.write(message)
                    }
                    return [:]
                }
                if subscription == .heartbeatThenSilence {
                    var heartbeat = Spark_SubscribeToEventsResponse()
                    heartbeat.heartbeat = Spark_HeartbeatEvent()
                    try await writer.write(heartbeat)
                }
                if subscription != .end {
                    try await Task.sleep(for: .seconds(3))
                }
                return [:]
            }
        }
    }

    /// `get_signing_commitments`, answered with valid nonce commitments for the one operator, and
    /// `renew_leaf` (`FakeOperatorState.renew`).
    private func registerRenewalMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.get_signing_commitments.descriptor,
            deserializer: ProtobufDeserializer<Spark_GetSigningCommitmentsRequest>(),
            serializer: ProtobufSerializer<Spark_GetSigningCommitmentsResponse>()
        ) { [state] request, _ in
            guard await state.admit("get_signing_commitments", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let message = try await ServerRequest(stream: request).message
            await state.recordCommitmentRequest(message)
            var response = Spark_GetSigningCommitmentsResponse()
            // `count` is per leaf, and a claim gives the number of leaves instead of their ids.
            let leaves = max(message.nodeIds.count, Int(message.nodeIDCount))
            response.signingCommitments = try (0..<Int(message.count) * leaves).map { _ in try Self.operatorCommitments() }
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.initiate_swap_primary_transfer.descriptor,
            deserializer: ProtobufDeserializer<Spark_InitiateSwapPrimaryTransferRequest>(),
            serializer: ProtobufSerializer<Spark_InitiateSwapPrimaryTransferResponse>()
        ) { [state] request, _ in
            guard await state.admit("initiate_swap_primary_transfer", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let message = try await ServerRequest(stream: request).message
            await state.recordSwapPrimaryTransfer(message)
            return StreamingServerResponse(error: RPCError(code: .aborted, message: "recorded swap primary transfer in fake operator"))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.renew_leaf.descriptor,
            deserializer: ProtobufDeserializer<Spark_RenewLeafRequest>(),
            serializer: ProtobufSerializer<Spark_RenewLeafResponse>()
        ) { [state] request, _ in
            guard await state.admit("renew_leaf", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let message = try await ServerRequest(stream: request).message
            guard let result = await state.renew(message, idempotencyKey: Self.idempotencyKey(request.metadata)) else {
                return StreamingServerResponse(error: RPCError(code: .unimplemented, message: "the fake operator does not renew that"))
            }
            var response = Spark_RenewLeafResponse()
            response.renewResult = result
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
    }

    /// The operator's nonce commitments for one signing job: two valid points, which is all the
    /// wallet's FROST share needs from them.
    static func operatorCommitments() throws -> Spark_RequestedSigningCommitments {
        var commitment = Common_SigningCommitment()
        commitment.hiding = try getPublicKeyBytes(privateKeyBytes: Data(repeating: 0x11, count: 32), compressed: true)
        commitment.binding = try getPublicKeyBytes(privateKeyBytes: Data(repeating: 0x22, count: 32), compressed: true)
        var commitments = Spark_RequestedSigningCommitments()
        commitments.signingNonceCommitments = [operatorIdentifier: commitment]
        return commitments
    }

    /// The identifier the wallet's config gives the fake operator.
    static let operatorIdentifier = "0000000000000000000000000000000000000000000000000000000000000001"

    static func authorization(_ metadata: Metadata) -> String {
        metadata[stringValues: "authorization"].first { _ in true } ?? ""
    }

    static func reject<Output>(_ state: FakeOperatorState) async -> StreamingServerResponse<Output> {
        switch state.rejection {
        case .beforeHeaders:
            return StreamingServerResponse(error: unauthenticated)
        case .afterHeaders:
            return StreamingServerResponse(metadata: ["x-trace-id": "0af7651916cd43dd8448eb211c80319c"]) { _ in
                throw unauthenticated
            }
        }
    }
}

/// Runs `body` against a regtest wallet whose only operator is a `FakeOperator` on a local port.
/// The wallet's SSP URL cannot be sent to, so any SSP call fails fast offline.
@discardableResult
/// Runs `body` with the address of a local operator stand-in serving `state`.
func withFakeOperatorAddress<T: Sendable>(
    _ state: FakeOperatorState,
    _ body: (_ address: String) async throws -> T
) async throws -> T {
    let transport = HTTP2ServerTransport.Posix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
    )
    let server = GRPCServer(transport: transport, services: [FakeOperator(state: state)])
    // Stopped abruptly rather than gracefully: a handler still writing to a stream the client has
    // reset can hold a graceful shutdown open indefinitely, and nothing waits on the server.
    let serving = Task { try await server.serve() }
    defer { serving.cancel() }
    let port = try #require(try await transport.listeningAddress.ipv4?.port)
    return try await body("http://127.0.0.1:\(port)")
}

func withFakeOperator<T: Sendable>(
    _ state: FakeOperatorState,
    tokenTransactionVersion: TokenTransactionVersion = .v3,
    ssp: StubSsp.Endpoint? = nil,
    _ body: (SparkWallet) async throws -> T
) async throws -> T {
    try await withFakeOperatorAddress(state) { address in
        try await withWallet(on: address, tokenTransactionVersion: tokenTransactionVersion, ssp: ssp, body)
    }
}

/// A regtest wallet whose one operator is at `address`, closed after `body`. Its SSP is `ssp`, or
/// else unreachable; a Lightning send asks it again without pausing.
private func withWallet<T: Sendable>(
    on address: String,
    tokenTransactionVersion: TokenTransactionVersion,
    ssp: StubSsp.Endpoint?,
    _ body: (SparkWallet) async throws -> T
) async throws -> T {
    let config = SparkConfig(
        network: .regtest,
        signingOperators: [SigningOperatorConfig(
            address: address,
            identifier: FakeOperator.operatorIdentifier,
            identityPublicKeyHex: "03dfbdff4b6332c220f8fa2ba8ed496c698ceada563fa01b67d9983bfc5c95e763"
        )],
        // A scheme URLSession cannot send: every SSP call fails at once, without retries.
        sspURL: ssp?.url ?? "unreachable://127.0.0.1/graphql",
        sspIdentityPublicKeyHex: "022bf283544b16c0622daecb79422007d167eca6ce9f0c98c0c49833b1f7170bfe",
        tokenTransactionVersion: tokenTransactionVersion
    )
    let wallet = SparkWallet(
        config: config,
        signer: try SparkSigner(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            account: 0
        ),
        sspSession: ssp?.session ?? .shared
    )
    do {
        let result = try await LightningSendAsking.$current.withValue(.immediate) { try await body(wallet) }
        await wallet.close()
        return result
    } catch {
        await wallet.close()
        throw error
    }
}
