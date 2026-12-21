import Foundation
import Security

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum GatewayCheck {
    enum Failure: LocalizedError {
        case code, denied, reply
        var errorDescription: String? {
            switch self {
            case .code: return "Enter the 64-character gateway test code."
            case .denied: return "Gateway rejected the request."
            case .reply: return "Unexpected gateway response."
            }
        }
    }

    static func run(profile: Profile, code: String) async throws -> [String] {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count == 64, code.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw Failure.code }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let id = UUID().uuidString.lowercased()

        func send(_ frame: RillFrame) async throws -> RillFrame {
            var request = URLRequest(url: URL(string: "https://vpn-fr.freedomhub.at:8444/rillip-check")!)
            request.httpMethod = "POST"
            request.setValue("Bearer " + code, forHTTPHeaderField: "Authorization")
            request.setValue(id, forHTTPHeaderField: "X-Rill-Session")
            request.setValue(String(profile.flag), forHTTPHeaderField: "X-Rill-Profile")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = try frame.encode(profile: profile)
            let (body, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.denied }
            guard body.count <= 1536 else { throw Failure.reply }
            let reply = try RillFrame.decode(body, profile: profile)
            guard reply.messageID == frame.messageID else { throw Failure.reply }
            return reply
        }

        let zero = Data(repeating: 0, count: 16)
        var challenge = Data(count: 16)
        let randomStatus = challenge.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard randomStatus == errSecSuccess else { throw Failure.reply }
        let offer = try await send(RillFrame(kind: 1, lease: zero, generation: 0, messageID: 1, payload: challenge))
        guard offer.kind == 2, offer.lease != zero, offer.generation == 1,
              offer.payload.count == 52, offer.payload.prefix(16) == challenge
        else { throw Failure.reply }
        let lease = offer.lease
        let ready = try await send(RillFrame(kind: 3, lease: lease, generation: 1, messageID: 2,
                                             payload: Data(offer.payload.suffix(16))))
        guard ready == RillFrame(kind: 4, lease: lease, generation: 1, messageID: 2, payload: Data())
        else { throw Failure.reply }
        let state = try await send(RillFrame(kind: 5, lease: lease, generation: 0, messageID: 3, payload: Data()))
        guard state == RillFrame(kind: 6, lease: lease, generation: 1, messageID: 3, payload: Data([1]))
        else { throw Failure.reply }
        let closed = try await send(RillFrame(kind: 8, lease: lease, generation: 1, messageID: 4, payload: Data()))
        guard closed == RillFrame(kind: 9, lease: lease, generation: 1, messageID: 4, payload: Data())
        else { throw Failure.reply }
        return ["French gateway authenticated over TLS 1.3", "Lease offer verified", "Commit acknowledged", "Ownership confirmed", "Session closed"]
    }
}
