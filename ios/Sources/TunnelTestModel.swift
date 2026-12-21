import Foundation
import Network
import NetworkExtension
import SwiftUI

@MainActor final class TunnelTestModel: ObservableObject {
    @Published var status = "Disconnected"
    @Published var connected = false
    @Published var connecting = false
    @Published var probeResult = ""
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    private var probe: NWConnection?

    func connect(code: String, profile: Profile) async {
        connecting = true
        status = "Starting test tunnel"
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let identifier = (Bundle.main.bundleIdentifier ?? "at.freedomhub.rillip") + ".Tunnel"
            let selected = managers.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
            } ?? NETunnelProviderManager()
            let config = NETunnelProviderProtocol()
            config.providerBundleIdentifier = identifier
            config.serverAddress = "vpn-fr.freedomhub.at"
            selected.protocolConfiguration = config
            selected.localizedDescription = "FreedomHub RillIP test"
            selected.isEnabled = true
            try await selected.saveToPreferences()
            try await selected.loadFromPreferences()
            manager = selected
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
                                                               object: selected.connection, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            guard let connection = selected.connection as? NETunnelProviderSession else {
                throw GatewayCheck.Failure.reply
            }
            try connection.startTunnel(options: ["code": code as NSString, "profile": profile.rawValue as NSString])
            refresh()
        } catch {
            status = error.localizedDescription
            connecting = false
        }
    }

    func disconnect() {
        probe?.cancel()
        probe = nil
        manager?.connection.stopVPNTunnel()
        refresh()
    }

    private func refresh() {
        guard let state = manager?.connection.status else { return }
        connected = state == .connected
        connecting = state == .connecting || state == .reasserting
        switch state {
        case .connected: status = "Test tunnel connected"
        case .connecting, .reasserting: status = "Connecting"
        case .disconnecting: status = "Disconnecting"
        case .disconnected: status = "Disconnected"
        case .invalid: status = "Invalid VPN configuration"
        @unknown default: status = "Unknown tunnel status"
        }
    }

    func checkPacket() {
        guard connected, probe == nil else { return }
        probeResult = "Sending test packet…"
        let connection = NWConnection(host: "192.0.2.1", port: 53535, using: .udp)
        probe = connection
        var bytes = Data("RILL".utf8)
        bytes.append(contentsOf: (0..<16).map { _ in UInt8.random(in: 0...255) })
        let payload = bytes
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.probe === connection else { return }
                switch state {
                case .ready:
                    connection.send(content: payload, completion: .contentProcessed { error in
                        Task { @MainActor in
                            if let error { self.finish(connection, message: error.localizedDescription); return }
                            connection.receiveMessage { reply, _, _, error in
                                Task { @MainActor in
                                    self.finish(connection, message: reply == payload ? "IP packet round trip passed" :
                                        (error?.localizedDescription ?? "Unexpected packet response"))
                                }
                            }
                        }
                    })
                case .failed(let error): self.finish(connection, message: error.localizedDescription)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            self?.finish(connection, message: "Packet test timed out")
        }
    }

    private func finish(_ connection: NWConnection, message: String) {
        guard probe === connection else { return }
        probe = nil
        connection.cancel()
        probeResult = message
    }
}
