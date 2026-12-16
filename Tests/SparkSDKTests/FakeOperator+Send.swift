import Foundation
import Testing
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import SwiftProtobuf
@testable import SparkSDK

extension FakeOperator {
    /// `get_signing_operator_list`, naming `FakeOperatorState.signingOperatorIDs`, and
    /// `start_transfer_v2`, doing what `FakeOperatorState.startTransferScript` says.
    func registerSendMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.get_signing_operator_list.descriptor,
            deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
            serializer: ProtobufSerializer<Spark_GetSigningOperatorListResponse>()
        ) { [state] request, _ in
            guard await state.admit("get_signing_operator_list", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = Spark_GetSigningOperatorListResponse()
            for (index, id) in await state.signingOperatorIDs.enumerated() {
                response.signingOperators[id] = .with {
                    $0.index = UInt64(index)
                    $0.identifier = id
                }
            }
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.start_transfer_v2.descriptor,
            deserializer: ProtobufDeserializer<Spark_StartTransferRequest>(),
            serializer: ProtobufSerializer<Spark_StartTransferResponse>()
        ) { [state] request, _ in
            guard await state.admit("start_transfer_v2", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let message = try await ServerRequest(stream: request).message
            switch await state.nextStartTransfer(message) {
            case .commit:
                let transfer = Self.committedTransfer(for: message)
                await state.know(transfer)
                let response = Spark_StartTransferResponse.with { $0.transfer = transfer }
                return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
            case .commitThenFail(let error):
                await state.know(Self.committedTransfer(for: message))
                return StreamingServerResponse(error: error)
            case .fail(let error):
                return StreamingServerResponse(error: error)
            case .refuseToken(let verificationFailures):
                await state.failNextVerifications(with: verificationFailures)
                return StreamingServerResponse(error: Self.unauthenticated)
            }
        }
    }

    /// The transfer an operator stores for a start call: the request's leaves, sent by its owner
    /// to its receiver.
    static func committedTransfer(for request: Spark_StartTransferRequest) -> Spark_Transfer {
        storedTransfer(
            id: request.transferID,
            sender: request.ownerIdentityPublicKey,
            leaves: request.transferPackage.leavesToSend.map { ($0.leafID, request.receiverIdentityPublicKey) },
            status: .completed
        )
    }

    /// A transfer as an operator returns it: `senders` and `receivers` filled in, each leaf tied to
    /// its receiver's edge, and the deprecated single-party fields set as well.
    static func storedTransfer(
        id: String,
        sender: Data,
        leaves: [(leafID: String, receiver: Data)],
        status: Spark_TransferStatus,
        sparkInvoice: String = ""
    ) -> Spark_Transfer {
        var receiverIDs: [Data: String] = [:]
        var receivers: [Spark_TransferReceiver] = []
        for (_, receiver) in leaves where receiverIDs[receiver] == nil {
            let receiverID = "receiver-\(receivers.count + 1)"
            receiverIDs[receiver] = receiverID
            receivers.append(.with {
                $0.id = receiverID
                $0.identityPublicKey = receiver
            })
        }
        var transfer = Spark_Transfer()
        transfer.id = id
        transfer.senderIdentityPublicKey = sender
        transfer.senders = [.with {
            $0.id = "sender-1"
            $0.identityPublicKey = sender
        }]
        transfer.receiverIdentityPublicKey = leaves.first?.receiver ?? Data()
        transfer.receivers = receivers
        transfer.leaves = leaves.map { leaf in
            .with {
                $0.leaf = .with { $0.id = leaf.leafID }
                $0.transferSenderID = "sender-1"
                $0.transferReceiverID = receiverIDs[leaf.receiver] ?? ""
            }
        }
        transfer.status = status
        transfer.sparkInvoice = sparkInvoice
        transfer.network = .regtest
        transfer.type = .transfer
        return transfer
    }
}

/// Runs `body` against a regtest wallet whose operators are `FakeOperator`s serving `states`, the
/// first as the coordinator, which names them all as the signing operators. With two or more, a
/// send's key tweak splits into a share each, as FROST takes no threshold below 2. The wallet's SSP
/// is `ssp`, or else unreachable.
func withFakeOperators<T: Sendable>(
    _ states: [FakeOperatorState],
    ssp: StubSsp.Endpoint? = nil,
    _ body: (SparkWallet) async throws -> T
) async throws -> T {
    let ids = states.indices.map { String(format: "%064x", $0 + 1) }
    for state in states {
        await state.setSigningOperators(ids)
    }
    return try await withFakeOperatorAddresses(states[...], []) { addresses in
        let config = SparkConfig(
            network: .regtest,
            signingOperators: zip(addresses, ids).map { address, id in
                SigningOperatorConfig(
                    address: address,
                    identifier: id,
                    identityPublicKeyHex: "03dfbdff4b6332c220f8fa2ba8ed496c698ceada563fa01b67d9983bfc5c95e763"
                )
            },
            sspURL: ssp?.url ?? "unreachable://127.0.0.1/graphql",
            sspIdentityPublicKeyHex: "022bf283544b16c0622daecb79422007d167eca6ce9f0c98c0c49833b1f7170bfe"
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
            let result = try await body(wallet)
            await wallet.close()
            return result
        } catch {
            await wallet.close()
            throw error
        }
    }
}

private func withFakeOperatorAddresses<T: Sendable>(
    _ states: ArraySlice<FakeOperatorState>,
    _ addresses: [String],
    _ body: ([String]) async throws -> T
) async throws -> T {
    guard let state = states.first else {
        return try await body(addresses)
    }
    return try await withFakeOperatorAddress(state) { address in
        try await withFakeOperatorAddresses(states.dropFirst(), addresses + [address], body)
    }
}
