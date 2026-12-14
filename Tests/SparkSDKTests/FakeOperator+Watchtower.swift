import Foundation
import GRPCCore
import GRPCProtobuf
@testable import SparkSDK

extension FakeOperator {
    static let recoveryRefusal = RPCError(code: .failedPrecondition, message: "the fake operator co-signs no recovery")

    /// `recover_watchtower_exited_leaf`: records the request, then answers with
    /// `FakeOperatorState.watchtowerRecoveryAnswer`, or refuses with `recoveryRefusal`.
    func registerWatchtowerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.recover_watchtower_exited_leaf.descriptor,
            deserializer: ProtobufDeserializer<Spark_RecoverWatchtowerExitedLeafRequest>(),
            serializer: ProtobufSerializer<Spark_RecoverWatchtowerExitedLeafResponse>()
        ) { [state] request, _ in
            guard await state.admit("recover_watchtower_exited_leaf", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            await state.recordWatchtowerRecovery(try await ServerRequest(stream: request).message)
            guard let answer = await state.watchtowerRecoveryAnswer else {
                return StreamingServerResponse(error: Self.recoveryRefusal)
            }
            return StreamingServerResponse(single: ServerResponse(message: answer, metadata: await state.timeHeaders))
        }
    }
}
