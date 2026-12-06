import Foundation
import OrbitCore
import IdeviceGateway

/// The private Apple host key is created on this phone. No account sign-in,
/// re-signing, or Apple credentials are involved in delivering a Mac build.
public actor CodeModernAppleInstall {
    public static let shared = CodeModernAppleInstall(root: FileManager.default.temporaryDirectory.appendingPathComponent("OrbitMacInstalls"))

    private let root: URL
    private let secrets = CodeRefreshSecrets()
    private var busy = false
    private var pairing = false

    public init(root: URL) { self.root = root }

    public func hasPairing() throws -> Bool { try secrets.read("modern-install-pairing") != nil }

    public func pair(expectedDevice: String, port: UInt16,
                     onReady: @escaping @Sendable (String, UInt16, [String: String]) -> Void,
                     onPin: @escaping @Sendable (String) -> Void) async throws {
        guard !busy, !pairing else { throw CodeFailure("The Apple connection is busy.") }
        pairing = true
        defer { pairing = false }
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = IdeviceGateway()
        gateway.setLogging(false)
        let file = directory.appendingPathComponent("pairing.plist")
        _ = try await gateway.startWirelessPair(hostName: "Orbit", hostModel: "Mac14,7", outPath: file.path,
            resolveFileName: nil, onReady: onReady, onPin: onPin, waitSeconds: 60)
        try Task.checkCancellation()
        let data = try Data(contentsOf: file)
        _ = try await connect(expectedDevice: expectedDevice, port: port, data: data)
        try Task.checkCancellation()
        try secrets.write(data, account: "modern-install-pairing")
    }

    public func check(expectedDevice: String, port: UInt16) async throws {
        guard !busy, !pairing else { throw CodeFailure("The Apple connection is busy.") }
        busy = true
        defer { busy = false }
        _ = try await connect(expectedDevice: expectedDevice, port: port)
    }

    public func endpoint(expectedDevice: String, port: UInt16,
                         available: @escaping @Sendable () async throws -> Void) throws -> any CodeDeviceFlowSocket {
        try CodePhoneSignedBuildSocket(root: root.appendingPathComponent("Transfers")) { [self] offer, archive in
            await install(offer, archive: archive, expectedDevice: expectedDevice, port: port, available: available)
        }
    }

    private func connect(expectedDevice: String, port: UInt16, data: Data? = nil) async throws -> IdeviceGateway {
        guard let data = try data ?? secrets.read("modern-install-pairing"), let text = String(data: data, encoding: .utf8) else {
            throw CodeFailure("Pair the Apple installation connection in More → Remote builds.")
        }
        let gateway = IdeviceGateway()
        try await gateway.startForRemoteInstall(pairingFileContent: text, port: port)
        let actualDevice = try await gateway.fetchUDID()
        guard actualDevice.caseInsensitiveCompare(expectedDevice) == .orderedSame else {
            throw CodeFailure("The Apple connection belongs to a different iPhone.")
        }
        return gateway
    }

    private func install(_ offer: CodeSignedBuildOffer, archive: URL, expectedDevice: String, port: UInt16,
                         available: @Sendable () async throws -> Void) async -> CodeSignedBuildReply {
        guard !busy, !pairing else { return CodeSignedBuildReply(.waitingForPhone) }
        guard offer.bundleID != Bundle.main.bundleIdentifier else { return CodeSignedBuildReply(.failed) }
        busy = true
        defer { busy = false }
        let gateway: IdeviceGateway
        do {
            try await available()
            gateway = try await connect(expectedDevice: expectedDevice, port: port)
            let revision = try await gateway.installedRevision(bundleID: offer.bundleID)
            if offer.matches(revision) {
                try? await gateway.removeStagedRemoteBuild(artifactID: offer.artifactID)
                return CodeSignedBuildReply(.installed, revision: revision)
            }
        } catch {
            OrbitDiagnostics.shared.error("connection", "modern_install_connect", error)
            return CodeSignedBuildReply(.waitingForPhone)
        }
        let app: URL
        do {
            app = try CodeRefreshIPA.extract(archive, to: archive.deletingLastPathComponent())
            guard let info = Bundle(url: app)?.infoDictionary,
                  offer.matches(info.compactMapValues { $0 as? String }) else { throw CodeFailure("The signed build’s revision changed.") }
        } catch {
            OrbitDiagnostics.shared.error("connection", "modern_install_prepare", error)
            return CodeSignedBuildReply(.failed)
        }
        do {
            try await gateway.sendAppBundleAfc(bundleId: offer.artifactID, appURL: app)
            try Task.checkCancellation()
            try await available()
        } catch {
            OrbitDiagnostics.shared.error("connection", "modern_install_upload", error)
            try? await gateway.removeStagedRemoteBuild(artifactID: offer.artifactID)
            return CodeSignedBuildReply(.waitingForPhone)
        }
        do {
            try await gateway.installAppBundle(bundleId: offer.artifactID, appName: app.lastPathComponent)
        } catch {
            OrbitDiagnostics.shared.error("connection", "modern_install_handoff", error)
        }
        do {
            try await available()
            let verifier = try await connect(expectedDevice: expectedDevice, port: port)
            let revision = try await verifier.installedRevision(bundleID: offer.bundleID)
            if offer.matches(revision) {
                try? await verifier.removeStagedRemoteBuild(artifactID: offer.artifactID)
                return CodeSignedBuildReply(.installed, revision: revision)
            }
        } catch {
            OrbitDiagnostics.shared.error("connection", "modern_install_readback", error)
        }
        return CodeSignedBuildReply(.unknownCompletion)
    }
}
