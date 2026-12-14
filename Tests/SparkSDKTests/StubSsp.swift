import Foundation
import Synchronization
@testable import SparkSDK

/// A stand-in for the SSP's GraphQL endpoint, reached through a session from `endpoint(host:)`.
/// It signs a wallet in, and answers every other call with the next scripted reply, the last one
/// repeating. Hosts keep their scripts apart, so each test takes its own.
final class StubSsp: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        /// The request the SSP holds: a send of `invoice`, in `status`.
        case held(invoice: String, status: String = "TRANSFER_COMPLETED")
        /// A GraphQL error, named `name` in its extensions.
        case graphQLError(message: String, name: String?)
        /// An HTTP error status.
        case httpStatus(Int)
        /// `{"data": null}`.
        case empty
        /// A connection lost before any answer.
        case connectionLost
        /// This JSON text, with status 200.
        case json(String)
    }

    struct Endpoint: Sendable {
        let url: String
        let session: URLSession
    }

    private struct Script {
        var replies: [Reply]
        /// Sign-ins to refuse before one goes through.
        var refusedSignIns: Int
        /// The `user_outbound_transfer_external_id` of every call other than a sign-in, in order.
        var askedTransferIds: [String] = []
        /// The body of every call other than a sign-in, in order.
        var bodies: [Data] = []
        /// `get_challenge` calls, refused or not.
        var signIns = 0
    }

    private static let scripts = Mutex<[String: Script]>([:])

    /// An endpoint at `https://<host>/graphql` that answers with `replies`.
    static func endpoint(host: String, replies: [Reply], refusedSignIns: Int = 0) -> Endpoint {
        precondition(!replies.isEmpty)
        scripts.withLock { $0[host] = Script(replies: replies, refusedSignIns: refusedSignIns) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubSsp.self]
        return Endpoint(url: "https://\(host)/graphql", session: URLSession(configuration: configuration))
    }

    /// The transfer id of every call to `host` other than a sign-in, in order.
    static func askedTransferIds(_ host: String) -> [String] {
        scripts.withLock { $0[host]?.askedTransferIds ?? [] }
    }

    /// The body of every call to `host` other than a sign-in, in order.
    static func bodies(_ host: String) -> [Data] {
        scripts.withLock { $0[host]?.bodies ?? [] }
    }

    /// How many times a wallet began signing in to `host`.
    static func signIns(_ host: String) -> Int {
        scripts.withLock { $0[host]?.signIns ?? 0 }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host(),
              let body = Self.body(of: request),
              let call = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let query = call["query"] as? String else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let transferId = (call["variables"] as? [String: Any])?["user_outbound_transfer_external_id"] as? String
        switch Self.answer(host: host, query: query, transferId: transferId, body: body) {
        case let .success((status, data)):
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func answer(host: String, query: String, transferId: String?, body: Data) -> Result<(Int, Data), URLError> {
        scripts.withLock { scripts -> Result<(Int, Data), URLError> in
            guard var script = scripts[host] else { return .failure(URLError(.cannotFindHost)) }
            defer { scripts[host] = script }
            if query.contains("get_challenge") {
                script.signIns += 1
                guard script.refusedSignIns == 0 else {
                    script.refusedSignIns -= 1
                    return reply(.graphQLError(message: "challenge refused", name: "InvalidInputException"))
                }
                // Three zero bytes, base64url.
                return json(["data": ["get_challenge": ["protected_challenge": "AAAA"]]])
            }
            if query.contains("verify_challenge") {
                return json(["data": ["verify_challenge": [
                    "session_token": "session-\(script.signIns)", "valid_until": "2099-01-01T00:00:00.000Z",
                ]]])
            }
            script.askedTransferIds.append(transferId ?? "")
            script.bodies.append(body)
            return reply(script.replies.count > 1 ? script.replies.removeFirst() : script.replies[0])
        }
    }

    private static func reply(_ reply: Reply) -> Result<(Int, Data), URLError> {
        switch reply {
        case let .held(invoice, status):
            return json(["data": ["request_lightning_send": ["request": [
                "id": "request", "encoded_invoice": invoice, "status": status,
            ]]]])
        case let .graphQLError(message, name):
            var error: [String: Any] = ["message": message]
            if let name {
                error["extensions"] = ["error_name": name]
            }
            return json(["data": NSNull(), "errors": [error]])
        case let .httpStatus(status):
            return json(["message": "status \(status)"], status: status)
        case .empty:
            return json(["data": NSNull()])
        case .connectionLost:
            return .failure(URLError(.networkConnectionLost))
        case .json(let text):
            return .success((200, Data(text.utf8)))
        }
    }

    private static func json(_ object: [String: Any], status: Int = 200) -> Result<(Int, Data), URLError> {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            return .failure(URLError(.cannotParseResponse))
        }
        return .success((status, data))
    }

    /// The request's body, which a session hands over as a stream.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

extension LightningSendAsking {
    /// Every ask straight after the one before.
    static let immediate = LightningSendAsking(reaskDelays: Array(repeating: .zero, count: 5))
}
