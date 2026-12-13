#if ORBIT_LOCAL_TUNNEL
import Foundation
import NetworkExtension
import OrbitCore

@MainActor
enum OrbitLocalTunnel {
    static func connect(existingOnly: Bool = false) async throws {
        #if targetEnvironment(simulator)
        throw CodeFailure("The Apple installation connection needs an iPhone.")
        #else
        guard #available(iOS 27, *) else { throw CodeFailure("Pairing the Apple installation connection needs iOS 27 or later.") }
        guard let bundleID = Bundle.main.bundleIdentifier else { throw CodeFailure("Orbit’s app identifier is missing.") }
        let extensionID = bundleID + ".local-tunnel"
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let manager: NETunnelProviderManager
        if let existing = managers.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == extensionID }) {
            manager = existing
        } else {
            guard !existingOnly else { throw CodeFailure("Check Installation in More → Remote builds to reconnect.") }
            manager = NETunnelProviderManager()
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = extensionID
            configuration.serverAddress = "Orbit Apple Connection"
            manager.protocolConfiguration = configuration
            manager.localizedDescription = "Orbit Apple Connection"
        }
        if !manager.isEnabled {
            guard !existingOnly else { throw CodeFailure("Enable Orbit’s Apple connection in VPN settings.") }
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        if manager.connection.status == .disconnected {
            try manager.connection.startVPNTunnel()
        }
        for _ in 0..<40 {
            if manager.connection.status == .connected { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CodeFailure("Orbit’s Apple connection is unavailable. Check the VPN approval in Settings.")
        #endif
    }

    static func remotePairingPort() async -> UInt16 {
        let key = "Orbit.appleRemotePairingPort"
        if let port = await OrbitApplePairingBrowser().findPort() {
            UserDefaults.standard.set(Int(port), forKey: key)
            return port
        }
        let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: key))
        return saved.flatMap { $0 > 0 ? $0 : nil } ?? 49152
    }

    static func connected() async throws -> Bool {
        guard let extensionID = Bundle.main.bundleIdentifier.map({ $0 + ".local-tunnel" }) else { return false }
        return try await NETunnelProviderManager.loadAllFromPreferences().contains {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == extensionID &&
                $0.connection.status == .connected
        }
    }
}
#endif
