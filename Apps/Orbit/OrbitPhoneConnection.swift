import Foundation
import OrbitCore
import OrbitRefresh
import OrbitWire
import OrbitTransport

final class OrbitPhoneConnection: @unchecked Sendable {
    static let shared = OrbitPhoneConnection()
    private let routeSync = OrbitRouteSync()
    private let preference = OrbitRoutePreference()
    private let forwarding = OrbitPhoneForwarding()
    static var root: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Orbit", isDirectory: true) }
    let transport = OrbitGoTransport(configuration: .init(stateDirectory: root.appendingPathComponent("Identity"), requestLocalNetworkAccess: true))
    var pairingCode: String {
        get { UserDefaults.standard.string(forKey: "Orbit.pairing") ?? "" }
        set {
            OrbitDiagnostics.shared.record("connection", "pairing_changed")
            if newValue != pairingCode {
                preference.reset()
                UserDefaults.standard.removeObject(forKey: "Orbit.connectionRoutes")
            }
            UserDefaults.standard.set(newValue, forKey: "Orbit.pairing")
        }
    }
    var localID: String { UserDefaults.standard.string(forKey: "Orbit.localID") ?? "" }
    var peerID: String { (try? OrbitPairingCode(string: pairingCode).deviceID.description) ?? "unpaired" }
    lazy var client = CodeClient.overRPC { [self] request in
        try await rpc("code", request)
    }
    func offerInstallWindow(seconds: Int, isAllowed: @escaping @Sendable () async -> Bool = { true }) async {
        let deadline = Date().addingTimeInterval(Double(seconds))
        while !Task.isCancelled, Date() < deadline, !pairingCode.isEmpty, await isAllowed() {
            await syncRoutes()
            let snapshot = savedRoutes
            let paired = pairingCode
            let generation = peerID
            do {
                #if ORBIT_LOCAL_TUNNEL
                let modern = try await CodeModernAppleInstall.shared.hasPairing()
                if modern, try await !OrbitLocalTunnel.connected() {
                    // A VPN switch can remove the Mac route. Never silently fall
                    // back to the legacy Apple sockets for a paired installation.
                    try await OrbitLocalTunnel.connect(existingOnly: true)
                    preference.reset()
                }
                #else
                let modern = false
                #endif
                let (code, route) = try await reachableRoute()
                let automatic = self.automatic
                let account = snapshot?.accountPeerID ?? localID
                let provider: CodeInstallProvider
                if case .dumbpipe = route { provider = .dumbpipe }
                else if case .relay = route { provider = .syncthing }
                else if case .tailscale = route { provider = .tailscale }
                else { provider = .local }
                let local = provider == .dumbpipe ? try await OrbitDumbpipe.shared.start() : try transport.identity()
                let runtime = CodePhoneReverseRuntime(client: client,
                    identity: try installationIdentity(),
                    accountPeerID: account.isEmpty ? local.description : account, macPeerID: generation,
                    generation: generation, provider: provider, signedBuild: modern ? true : nil, dial: { [self] in
                        // Open a fresh stream on the route already authenticated by this window.
                        return OrbitInstallStream(authenticatedStream: try await transport.dial(route, expecting: code.deviceID,
                            irohRelay: code.irohRelay, lanProbeTimeout: automatic ? 1.5 : 20))
                    }, available: { [self] in
                        try Task.checkCancellation()
                        guard paired == pairingCode, snapshot == savedRoutes, await isAllowed() else { throw CancellationError() }
                        #if ORBIT_LOCAL_TUNNEL
                        guard try await CodeModernAppleInstall.shared.hasPairing() == modern else { throw CancellationError() }
                        if modern, try await !OrbitLocalTunnel.connected() { throw CancellationError() }
                        #endif
                    }, prepareEndpoint: { [self] in
                        #if ORBIT_LOCAL_TUNNEL
                        if modern {
                            let binding = try await installBinding()
                            let port = await OrbitLocalTunnel.remotePairingPort()
                            try await CodeModernAppleInstall.shared.check(expectedDevice: binding.deviceID, port: port)
                            return { service, portNumber in
                                guard service == .signedBuild, portNumber == 0 else { throw CodeFailure("Unexpected Apple service request.") }
                                return try await CodeModernAppleInstall.shared.endpoint(expectedDevice: binding.deviceID, port: port, available: {
                                    try Task.checkCancellation()
                                    guard paired == self.pairingCode, snapshot == self.savedRoutes, await isAllowed(),
                                          try await OrbitLocalTunnel.connected() else { throw CancellationError() }
                                })
                            }
                        }
                        #endif
                        let appleRoute = try await OrbitLocalAppleRoute.verified()
                        OrbitDiagnostics.shared.record("connection", "apple_service_reachable", ["route": "wifi"])
                        return { service, port in try await appleRoute.open(service, port: port) }
                    }, record: { state, error in
                        if let error, !(error is CancellationError) {
                            OrbitDiagnostics.shared.error("connection", "forwarding_" + state, error)
                        }
                    })
                guard await forwarding.begin(runtime) else {
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                do {
                    if try await runtime.start() {
                        while !Task.isCancelled, Date() < deadline, snapshot == savedRoutes, paired == pairingCode, await runtime.isActive {
                            try await Task.sleep(for: .seconds(2))
                        }
                    }
                } catch { OrbitDiagnostics.shared.error("connection", "forwarding_failed", error) }
                await runtime.stop(); await forwarding.end(runtime)
            } catch { OrbitDiagnostics.shared.error("connection", "readiness_failed", error) }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
    func checkInstallConnection() async throws -> String {
        #if ORBIT_LOCAL_TUNNEL
        if try await CodeModernAppleInstall.shared.hasPairing() {
            try await OrbitLocalTunnel.connect()
            preference.reset()
            let binding = try await installBinding()
            let port = await OrbitLocalTunnel.remotePairingPort()
            try await CodeModernAppleInstall.shared.check(expectedDevice: binding.deviceID, port: port)
            return "Apple Remote Pairing is ready. Keep Orbit open until installation finishes."
        }
        #endif
        _ = try await installBinding()
        _ = try await OrbitLocalAppleRoute.verified()
        return "The Wi-Fi installation service is ready. Keep Orbit open until installation finishes."
    }

    func installBinding() async throws -> CodeEndpointBinding {
        guard !pairingCode.isEmpty else { throw CodeFailure("Connect your Mac first.") }
        let identity = try installationIdentity()
        let bindings = try await client.call(CodeRequest(.endpointStatus)).endpointBindings ?? []
        guard let binding = bindings.first(where: { $0.publicKey == identity.publicKey }) else {
            throw CodeFailure("Connect and unlock this iPhone, then choose Authorize This Phone in Orbit → More → Mac.")
        }
        return binding
    }

    private func installationIdentity() throws -> CodeInstallEndpointIdentity {
        guard let bundleID = Bundle.main.bundleIdentifier else { throw CodeFailure("The app identifier is unavailable.") }
        return try CodeInstallEndpointIdentity(service: bundleID + ".installation")
    }

    func prepareIdentity() async throws {
        let code = try OrbitPairingCode(string: pairingCode)
        let id: DeviceID
        if code.addresses.contains(where: { if case .dumbpipe = $0 { return true }; return false }) {
            id = try await OrbitDumbpipe.shared.start(secretURL: Self.root.appendingPathComponent("Identity/iroh.key"))
        } else { id = try transport.identity() }
        UserDefaults.standard.set(id.description, forKey: "Orbit.localID")
    }
    var savedRoutes: OrbitConnectionRoutes? {
        guard let data = UserDefaults.standard.data(forKey: "Orbit.connectionRoutes") else { return nil }
        return try? JSONDecoder().decode(OrbitConnectionRoutes.self, from: data)
    }
    var connectionName: String? {
        guard let original = try? OrbitPairingCode(string: pairingCode) else { return nil }
        if let savedRoutes, let codes = try? savedRoutes.validated(), !codes.isEmpty {
            switch savedRoutes.provider {
            case "local": return "Local Wi-Fi"
            case "tailscale": return "Tailscale"
            case "syncthing": return "Private Syncthing relay"
            case "dumbpipe": return "Automatic (iroh)"
            default: break
            }
        }
        for route in original.addresses {
            switch route {
            case .dumbpipe: return "Automatic (iroh)"
            case .relay: return "Private Syncthing relay"
            case .tailscale: return "Tailscale"
            case .tcp: continue
            }
        }
        return nil
    }
    func syncRoutes() async {
        let original = pairingCode
        guard !original.isEmpty else { return }
        do {
            try await routeSync.synchronize(request: { [self] params in
                guard pairingCode == original else { throw CancellationError() }
                let object = try await rpc("connection_routes", params)
                return try JSONDecoder().decode(OrbitConnectionRoutes.self, from: JSONSerialization.data(withJSONObject: object))
            }, identity: { [self] provider in
                if provider == "dumbpipe" {
                    return try await OrbitDumbpipe.shared.start(secretURL: Self.root.appendingPathComponent("Identity/iroh.key"))
                }
                return try transport.identity()
            }, tcpIdentity: { [self] in try transport.identity() }, save: { [self] routes in
                guard pairingCode == original else { throw CancellationError() }
                guard routes != savedRoutes else { return }
                UserDefaults.standard.set(try JSONEncoder().encode(routes), forKey: "Orbit.connectionRoutes")
                if routes.provider != "dumbpipe" { try await OrbitDumbpipe.shared.stop() }
            })
        } catch { OrbitDiagnostics.shared.error("connection", "route_sync_failed", error) }
    }
    private var codes: [OrbitPairingCode] {
        let original = try? OrbitPairingCode(string: pairingCode)
        let updated = (try? savedRoutes?.validated()) ?? []
        return updated.isEmpty ? (original.map { [$0] } ?? []) : updated
    }
    private var automatic: Bool {
        codes.contains { $0.addresses.contains { if case .dumbpipe = $0 { return true }; return false } }
    }
    private var candidates: [OrbitConnectionRoutes.Candidate] {
        let routes = OrbitConnectionRoutes.candidates(codes, automatic: automatic)
        return automatic ? preference.ordered(routes) : routes
    }
    private func connectionFailure(_ last: Error) -> Error {
        guard automatic, !candidates.contains(where: { if case .tailscale = $0.address { return true }; return false }),
              !(last is CancellationError) else { return last }
        return CodeFailure("Couldn’t connect directly. Set up Tailscale in Orbit Mac → Settings for remote access.")
    }
    private func prepare(_ route: OrbitPeerAddress) async throws {
        if case .dumbpipe = route { _ = try await OrbitDumbpipe.shared.start(secretURL: Self.root.appendingPathComponent("Identity/iroh.key")) }
    }
    private func reachableRoute() async throws -> (OrbitPairingCode, OrbitPeerAddress) {
        var last: Error = CodeFailure("Your Mac is unavailable.")
        let payload = try JSONSerialization.data(withJSONObject: ["method": "connection_status"])
        for candidate in candidates {
            let (code, route) = (candidate.code, candidate.address)
            do {
                try await prepare(route)
                let stream = try await transport.dial(route, expecting: code.deviceID, irohRelay: code.irohRelay, lanProbeTimeout: automatic ? 1.5 : 20)
                let response = try JSONSerialization.jsonObject(with: await OrbitRPC.exchange(payload, stream: stream, timeout: 5)) as? [String: Any]
                if let error = response?["error"] as? String { throw CodeFailure(error) }
                guard response?["result"] != nil else { throw CodeFailure("Invalid connection reply.") }
                preference.succeeded(candidate)
                return (code, route)
            } catch {
                try Task.checkCancellation()
                preference.failed(candidate)
                last = error
            }
        }
        throw connectionFailure(last)
    }
    private let logSync = OrbitDiagnosticSync()
    func syncDiagnostics() async {
        guard await logSync.begin() else { return }
        let original = pairingCode, peer = peerID
        let key = "Orbit.diagnostics.cursor." + peer
        do {
            guard !original.isEmpty else { await logSync.end(); return }
            // Bound each foreground pass, then resume from the durable acknowledgement.
            for _ in 0..<4 {
                let events = OrbitDiagnostics.shared.events(after: UserDefaults.standard.string(forKey: key), maximum: 12)
                guard !events.isEmpty, pairingCode == original, !Task.isCancelled else { break }
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(events))
                let result = try await rpc("diagnostics_upload", ["events": object]) as? [String: Any]
                guard pairingCode == original, result?["acknowledged"] as? String == events.last?.id else { break }
                UserDefaults.standard.set(events.last?.id, forKey: key)
            }
        } catch { /* Offline journals remain on the phone and retry next foreground pass. */ }
        await logSync.end()
    }
    func rpc(_ method: String, _ params: [String: Any] = [:]) async throws -> Any {
        let trace = UUID().uuidString, started = Date()
        var fields = ["method": method, "request": trace]
        if let operation = params["operation"] as? String { fields["operation"] = operation }
        if let id = params["id"] as? String { fields["actionID"] = id }
        let polling = method == "code" && params["operation"] as? String == "endpointPoll"
        let logging = method != "diagnostics_upload"
        if logging { OrbitDiagnostics.shared.record("rpc", "started", fields) }
        do {
            guard !pairingCode.isEmpty else { throw CodeFailure("Connect your Mac first.") }
            let original = pairingCode
            let payload = try JSONSerialization.data(withJSONObject: ["method": method, "params": params, "trace": trace])
            var last: Error = CodeFailure("Your Mac is unavailable.")
            for candidate in candidates {
                let (code, route) = (candidate.code, candidate.address)
                try Task.checkCancellation()
                guard pairingCode == original else { throw CancellationError() }
                let stream: any BEPByteStream
                do {
                    fields["route"] = routeKind(route)
                    try await prepare(route)
                    stream = try await transport.dial(route, expecting: code.deviceID, irohRelay: code.irohRelay, lanProbeTimeout: automatic ? 1.5 : 20)
                } catch {
                    try Task.checkCancellation()
                    preference.failed(candidate)
                    if polling, let transportError = error as? OrbitTransportError,
                       case .identityMismatch = transportError { throw error }
                    last = error
                    if logging { OrbitDiagnostics.shared.error("rpc", "dial_failed", error, fields) }
                    continue
                }
                let data: Data
                let timeout: TimeInterval = polling ? 20 : (["targets", "mac_update_status", "xcode_update_status"].contains(method) ? 30 : 180)
                do { data = try await OrbitRPC.exchange(payload, stream: stream, timeout: timeout) }
                catch {
                    if logging { OrbitDiagnostics.shared.error("rpc", "exchange_failed", error, fields) }
                    try Task.checkCancellation()
                    preference.failed(candidate)
                    if polling, !(error is CodeFailure) { throw CodePollInterrupted() }
                    // The Mac may have accepted a mutation. Never resend a build/save
                    // just because its reply was lost. Refresh reads durable job state.
                    if !Self.readOnly(method, params) { throw CodeFailure("The Mac’s reply was interrupted. Check Apps before trying again.") }
                    last = error; continue
                }
                guard pairingCode == original else { throw CancellationError() }
                guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      response["result"] != nil || response["error"] is String else { throw CodeFailure("Your Mac sent an invalid reply. Update Orbit Mac and retry.") }
                if let message = response["error"] as? String { throw CodeFailure(message) }
                preference.succeeded(candidate)
                fields["milliseconds"] = String(Int(Date().timeIntervalSince(started) * 1000)); fields["bytes"] = String(data.count)
                if logging { OrbitDiagnostics.shared.record("rpc", "completed", fields) }
                return response["result"] ?? NSNull()
            }
            if polling, !(last is CodeFailure), !(last is CancellationError) { throw CodePollInterrupted() }
            throw connectionFailure(last)
        } catch {
            if logging { OrbitDiagnostics.shared.error("rpc", "failed", error, fields) }
            throw error
        }
    }
    private static func readOnly(_ method: String, _ params: [String: Any]) -> Bool {
        if method == "code" {
            return ["open", "schemes", "apps", "devices", "branches", "job", "overnightCapabilities", "overnightStatus", "overnightDiagnostics", "endpointStatus"].contains(params["operation"] as? String ?? "")
        }
        return ["mac_update_status", "xcode_update_status", "targets", "status", "job", "devices", "connection_status", "browse", "widgets", "applets", "installed_apps", "projects_detect", "project_summaries", "project_preview", "project_apps", "repo_search", "repo_inspect", "artifact", "diagnostics_upload"].contains(method)
    }
    private func routeKind(_ route: OrbitPeerAddress) -> String {
        switch route { case .dumbpipe: return "iroh"; case .relay: return "relay"; case .tcp: return "tcp"; case .tailscale: return "tailscale" }
    }

}
private actor OrbitPhoneForwarding {
    private var active: CodePhoneReverseRuntime?
    func begin(_ value: CodePhoneReverseRuntime) -> Bool { guard active == nil else { return false }; active = value; return true }
    func end(_ value: CodePhoneReverseRuntime) { if active === value { active = nil } }
}

private actor OrbitDiagnosticSync {
    private var active = false
    func begin() -> Bool { guard !active else { return false }; active = true; return true }
    func end() { active = false }
}
