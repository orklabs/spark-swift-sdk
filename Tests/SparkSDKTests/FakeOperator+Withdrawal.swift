import Foundation
import GRPCCore
import GRPCProtobuf
@testable import SparkSDK

extension FakeOperator {
    /// What withdrawing everything calls besides a send's methods: `claim_transfer`, which gives the
    /// wallet a pending transfer's leaves (`FakeOperatorState.claim`), and `cooperative_exit_v2`,
    /// which takes the leaves it is handed (`FakeOperatorState.exit`).
    func registerWithdrawalMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.claim_transfer.descriptor,
            deserializer: ProtobufDeserializer<Spark_ClaimTransferRequest>(),
            serializer: ProtobufSerializer<Spark_ClaimTransferResponse>()
        ) { [state] request, _ in
            guard await state.admit("claim_transfer", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            guard let transfer = await state.claim(try await ServerRequest(stream: request).message) else {
                return StreamingServerResponse(error: RPCError(code: .notFound, message: "no such pending transfer"))
            }
            let response = Spark_ClaimTransferResponse.with { $0.transfer = transfer }
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.cooperative_exit_v2.descriptor,
            deserializer: ProtobufDeserializer<Spark_CooperativeExitRequest>(),
            serializer: ProtobufSerializer<Spark_CooperativeExitResponse>()
        ) { [state] request, _ in
            guard await state.admit("cooperative_exit_v2", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            let transfer = await state.exit(try await ServerRequest(stream: request).message)
            let response = Spark_CooperativeExitResponse.with { $0.transfer = transfer }
            return StreamingServerResponse(single: ServerResponse(message: response, metadata: await state.timeHeaders))
        }
    }
}
