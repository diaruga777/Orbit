#if ORBIT_LOCAL_TUNNEL
import Foundation
import OrbitTransport

/// Resolve only the phone’s own advertisement. A LAN peer cannot substitute
/// its address or its tunnel port for the Apple service on this phone.
@MainActor
final class OrbitApplePairingBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var port: UInt16?

    func findPort() async -> UInt16? {
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer {
            browser.stop()
            services.forEach { $0.stop() }
            services.removeAll()
        }
        for _ in 0..<12 {
            if let port { return port }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
        }
        return port
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard services.count < 16 else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 2)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let found = UInt16(exactly: sender.port), found > 0,
              sender.addresses?.contains(where: OrbitLocalAppleRoute.ownsWiFiAddress) == true else { return }
        port = found
    }
}
#endif
