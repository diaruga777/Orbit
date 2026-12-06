import Foundation
import NetworkExtension

/// This provider owns one host route. It has no external peer or listener.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let local: [UInt8] = [10, 7, 1, 1]
    private static let peer: [UInt8] = [10, 7, 0, 1]

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.7.1.1"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255")]
        settings.ipv4Settings = ipv4
        settings.mtu = 1280
        setTunnelNetworkSettings(settings) { [weak self] error in
            completionHandler(error)
            if error == nil { self?.readPackets() }
        }
    }

    private func readPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            let reflected = zip(packets, protocols).compactMap { packet, family -> Data? in
                guard family.int32Value == AF_INET, packet.count >= 20, packet[0] >> 4 == 4,
                      packet[9] == UInt8(IPPROTO_TCP) || packet[9] == UInt8(IPPROTO_UDP) else { return nil }
                let source = Array(packet[12..<16]), destination = Array(packet[16..<20])
                guard source == Self.local, destination == Self.peer else { return nil }
                // Exchanging the IPv4 addresses preserves the IP and transport checksums.
                var reply = packet
                reply.replaceSubrange(12..<16, with: destination)
                reply.replaceSubrange(16..<20, with: source)
                return reply
            }
            if !reflected.isEmpty {
                self.packetFlow.writePackets(reflected, withProtocols: Array(repeating: NSNumber(value: AF_INET), count: reflected.count))
            }
            self.readPackets()
        }
    }
}
