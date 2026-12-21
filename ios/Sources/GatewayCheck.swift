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

actor GatewayTransport {
    let profile: Profile
    private let code: String
    private let session: URLSession
    private let id = UUID().uuidString.lowercased()
    private var lease = Data(repeating: 0, count: 16)
    private var sequence: UInt64 = 1

    init(profile: Profile, code: String) throws {
        self.profile = profile
        self.code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard self.code.count == 64, self.code.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw GatewayCheck.Failure.code }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    private func send(_ frame: RillFrame) async throws -> RillFrame {
        var request = URLRequest(url: URL(string: "https://vpn-fr.freedomhub.at:8444/rillip-check")!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + code, forHTTPHeaderField: "Authorization")
        request.setValue(id, forHTTPHeaderField: "X-Rill-Session")
        request.setValue(String(profile.flag), forHTTPHeaderField: "X-Rill-Profile")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = try frame.encode(profile: profile)
        let (body, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw GatewayCheck.Failure.denied }
        guard body.count <= 1536 else { throw GatewayCheck.Failure.reply }
        let reply = try RillFrame.decode(body, profile: profile)
        guard reply.messageID == frame.messageID else { throw GatewayCheck.Failure.reply }
        return reply
    }

    func open() async throws {
        let zero = Data(repeating: 0, count: 16)
        var challenge = Data(count: 16)
        let status = challenge.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw GatewayCheck.Failure.reply }
        let offer = try await send(RillFrame(kind: 1, lease: zero, generation: 0, messageID: 1, payload: challenge))
        guard offer.kind == 2, offer.lease != zero, offer.generation == 1,
              offer.payload.count == 52, offer.payload.prefix(16) == challenge,
              offer.payload[16..<20] == Data([192, 0, 2, 2]),
              offer.payload[20..<36] == zero
        else { throw GatewayCheck.Failure.reply }
        lease = offer.lease
        let ready = try await send(RillFrame(kind: 3, lease: lease, generation: 1, messageID: 2,
                                             payload: Data(offer.payload.suffix(16))))
        guard ready == RillFrame(kind: 4, lease: lease, generation: 1, messageID: 2, payload: Data())
        else { throw GatewayCheck.Failure.reply }
        let state = try await send(RillFrame(kind: 5, lease: lease, generation: 0, messageID: 3, payload: Data()))
        guard state == RillFrame(kind: 6, lease: lease, generation: 1, messageID: 3, payload: Data([1]))
        else { throw GatewayCheck.Failure.reply }
    }

    func probe(_ packet: Data) async throws -> Data {
        guard Self.isFixture(packet) else { throw GatewayCheck.Failure.reply }
        var payload = Data([0, 1, 0, 48])
        payload.append(packet)
        let result = try await send(RillFrame(kind: 16, lease: lease, generation: 1,
                                               messageID: sequence, payload: payload))
        guard result.kind == 16, result.lease == lease, result.generation == 1,
              result.payload.count == 52, result.payload.prefix(4) == Data([0, 1, 0, 48])
        else { throw GatewayCheck.Failure.reply }
        let reply = Data(result.payload.dropFirst(4))
        let actual = Array(reply), original = Array(packet)
        guard actual[0] == 0x45, actual[9] == 17,
              actual[12..<20].elementsEqual([192, 0, 2, 1, 192, 0, 2, 2]),
              actual[20..<22].elementsEqual(original[22..<24]),
              actual[22..<24].elementsEqual(original[20..<22]),
              actual[24..<26].elementsEqual([0, 28]),
              actual[28...].elementsEqual(original[28...])
        else { throw GatewayCheck.Failure.reply }
        sequence += 1
        return reply
    }

    nonisolated static func isFixture(_ packet: Data) -> Bool {
        let bytes = Array(packet)
        guard bytes.count == 48, bytes[0] == 0x45, bytes[9] == 17 else { return false }
        return bytes[12..<20].elementsEqual([192, 0, 2, 2, 192, 0, 2, 1])
            && bytes[22..<24].elementsEqual([0xd1, 0x1f])
            && bytes[28..<32].elementsEqual([82, 73, 76, 76])
    }

    func close() async throws {
        let closed = try await send(RillFrame(kind: 8, lease: lease, generation: 1, messageID: 4, payload: Data()))
        guard closed == RillFrame(kind: 9, lease: lease, generation: 1, messageID: 4, payload: Data())
        else { throw GatewayCheck.Failure.reply }
    }

    func invalidate() { session.invalidateAndCancel() }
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
        let transport = try GatewayTransport(profile: profile, code: code)
        do {
            try await transport.open()
            try await transport.close()
            await transport.invalidate()
            return ["French gateway authenticated over TLS 1.3", "Lease offer verified", "Commit acknowledged", "Ownership confirmed", "Session closed"]
        } catch {
            await transport.invalidate()
            throw error
        }
    }
}
