import Foundation
import GRPCCore
import GRPCProtobuf
@testable import SparkSDK

/// The coordinator's wallet setting, as `update_wallet_setting` and `query_wallet_setting` keep
/// it.
actor FakeWalletSetting {
    private(set) var setting = Spark_WalletSetting()
    /// Every `update_wallet_setting` request, in order.
    private(set) var updates: [Spark_UpdateWalletSettingRequest] = []
    /// Whether updates leave the viewer key as it is, as an operator that does not know the
    /// field skips it.
    private(set) var ignoresViewerKey = false

    func ignoreViewerKey() {
        ignoresViewerKey = true
    }

    func set(_ setting: Spark_WalletSetting) {
        self.setting = setting
    }

    func update(_ request: Spark_UpdateWalletSettingRequest) -> Spark_WalletSetting {
        updates.append(request)
        if request.hasPrivateEnabled {
            setting.privateEnabled = request.privateEnabled
        }
        if !ignoresViewerKey {
            switch request.masterIdentityPublicKey {
            case .setMasterIdentityPublicKey(let key)?:
                setting.masterIdentityPublicKey = key
            case .clearMasterIdentityPublicKey_p(true)?:
                setting.clearMasterIdentityPublicKey()
            default:
                break
            }
        }
        return setting
    }
}

extension FakeOperator {
    /// `update_wallet_setting` applies the request to `FakeOperatorState.walletSetting` and answers
    /// with the result; `query_wallet_setting` answers with it.
    func registerSettingsMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: Spark_SparkService.Method.update_wallet_setting.descriptor,
            deserializer: ProtobufDeserializer<Spark_UpdateWalletSettingRequest>(),
            serializer: ProtobufSerializer<Spark_UpdateWalletSettingResponse>()
        ) { [state] request, _ in
            guard await state.admit("update_wallet_setting", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = Spark_UpdateWalletSettingResponse()
            response.walletSetting = await state.walletSetting.update(try await ServerRequest(stream: request).message)
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
        router.registerHandler(
            forMethod: Spark_SparkService.Method.query_wallet_setting.descriptor,
            deserializer: ProtobufDeserializer<Spark_QueryWalletSettingRequest>(),
            serializer: ProtobufSerializer<Spark_QueryWalletSettingResponse>()
        ) { [state] request, _ in
            guard await state.admit("query_wallet_setting", authorization: Self.authorization(request.metadata)) else {
                return await Self.reject(state)
            }
            var response = Spark_QueryWalletSettingResponse()
            response.walletSetting = await state.walletSetting.setting
            return StreamingServerResponse(single: ServerResponse(message: response))
        }
    }
}
