import Foundation
import GRPCCore
import GRPCProtobuf
@testable import SparkSDK

extension FakeOperator {
    /// The Lightning send calls: `query_htlc` answers with the held sends whose transfer id the
    /// query names, or fails with `htlcQueryError`; `initiate_preimage_swap_v3` records its idempotency key, then answers with
    /// `FakeOperatorState.preimageSwapAnswer` or fails with `preimageSwapError`.
    func registerLightningMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.query_htlc.descriptor,
            deserializer: ProtobufDeserializer<Spark_QueryHtlcRequest>(),
            serializer: ProtobufSerializer<Spark_QueryHtlcResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_htlc", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            if let error = await state.htlcQueryError {
                return StreamingServerResponse(error: error)
            }
            let query = try await ServerRequest(stream: request).message
            var response = Spark_QueryHtlcResponse()
            response.preimageRequests = await state.heldSends.filter { query.transferIds.contains($0.transfer.id) }
            response.offset = -1
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.initiate_preimage_swap_v3.descriptor,
            deserializer: ProtobufDeserializer<Spark_InitiatePreimageSwapRequest>(),
            serializer: ProtobufSerializer<Spark_InitiatePreimageSwapResponse>()
        ) { [state] request, _ in
            guard await state.admit("initiate_preimage_swap_v3", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            await state.recordPreimageSwap(
                idempotencyKey: request.metadata[stringValues: "x-idempotency-key"].first { _ in true } ?? ""
            )
            if let transfer = await state.preimageSwapAnswer {
                var response = Spark_InitiatePreimageSwapResponse()
                response.transfer = transfer
                return StreamingServerResponse(single: ServerResponse(message: response))
            }
            return StreamingServerResponse(error: await state.preimageSwapError)
        }
    }
}
