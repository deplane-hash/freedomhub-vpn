import NetworkExtension
import Foundation

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var transport: GatewayTransport?
    private var operation: Task<Void, Never>?
    private var running = false

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        operation = Task { @MainActor in
            do {
                guard let code = options?["code"] as? String,
                      let name = options?["profile"] as? String,
                      let profile = Profile(rawValue: name) else { throw GatewayCheck.Failure.code }
                let session = try GatewayTransport(profile: profile, code: code)
                transport = session
                try await session.open()
                try Task.checkCancellation()
                let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "62.171.165.206")
                settings.mtu = 1280
                let ip = NEIPv4Settings(addresses: ["192.0.2.2"], subnetMasks: ["255.255.255.255"])
                ip.includedRoutes = [NEIPv4Route(destinationAddress: "192.0.2.1", subnetMask: "255.255.255.255")]
                settings.ipv4Settings = ip
                try await setTunnelNetworkSettings(settings)
                try Task.checkCancellation()
                running = true
                completionHandler(nil)
                receive()
            } catch {
                if let transport { await transport.invalidate() }
                completionHandler(error)
            }
        }
    }

    @MainActor private func receive() {
        guard running else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            Task { @MainActor in
                guard let self, self.running, let transport = self.transport else { return }
                do {
                    for (packet, proto) in zip(packets, protocols) {
                        guard proto.intValue == AF_INET, GatewayTransport.isFixture(packet) else { continue }
                        let reply = try await transport.probe(packet)
                        guard self.running else { return }
                        guard self.packetFlow.writePackets([reply], withProtocols: [proto]) else {
                            throw GatewayCheck.Failure.reply
                        }
                    }
                    self.receive()
                } catch {
                    self.running = false
                    await transport.invalidate()
                    self.cancelTunnelWithError(error)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            running = false
            operation?.cancel()
            if let transport { await transport.invalidate() }
            transport = nil
            completionHandler()
        }
    }
}
