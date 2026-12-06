import Foundation
import OrbitCore

struct CodePhoneSignedBuildInstaller {
    let hub: CodeReverseFlowHub
    let artifacts: URL
    let exportRoot: URL

    func install(_ artifact: CodeBuildArtifact, readiness: CodeReverseReadiness,
                 recordRoute: @escaping @Sendable (CodeInstallRoute) async throws -> Void) async -> CodeArtifactInstallResult {
        var handedOff = false
        let description = "Phone-local Apple Remote Pairing over " + readiness.provider.rawValue
        let exportRoot = exportRoot.appendingPathComponent(UUID().uuidString)
        let exporter = CodeRefreshExport()
        defer { try? FileManager.default.removeItem(at: exportRoot) }
        do {
            var chunk = try await exporter.chunk(artifact: artifact, artifacts: artifacts, root: exportRoot, offset: 0)
            let offer = CodeSignedBuildOffer(artifact: artifact, archive: chunk)
            try offer.validate()
            let socket = try await hub.open(readiness: readiness, service: .signedBuild, port: 0)
            defer { socket.close() }
            return try await withTaskCancellationHandler {
                async let response = Self.readReply(socket)
                try await socket.write(JSONEncoder().encode(offer))
                var offset = 0
                while offset < offer.archiveSize {
                    guard chunk.artifactID == offer.artifactID, chunk.digest == offer.archiveDigest,
                          chunk.byteCount == offer.archiveSize, chunk.offset == offset, !chunk.bytes.isEmpty,
                          chunk.bytes.count <= offer.archiveSize - offset else {
                        throw CodeFailure("The retained build changed during transfer.")
                    }
                    for start in stride(from: 0, to: chunk.bytes.count, by: CodeInstallFrame.maximumPayload) {
                        try Task.checkCancellation()
                        let end = min(start + CodeInstallFrame.maximumPayload, chunk.bytes.count)
                        try await socket.write(chunk.bytes.subdata(in: start..<end))
                    }
                    offset += chunk.bytes.count
                    if offset < offer.archiveSize {
                        chunk = try await exporter.chunk(artifact: artifact, artifacts: artifacts, root: exportRoot, offset: offset)
                    }
                }
                try await recordRoute(.init(provider: readiness.provider, sessionID: readiness.id, generation: readiness.generation, description: description))
                try Task.checkCancellation()
                handedOff = true
                try await socket.halfClose()
                let reply = try await response
                switch reply.state {
                case .installed:
                    guard let revision = reply.revision, offer.matches(revision) else {
                        throw CodeFailure("The installed revision did not match the build.")
                    }
                    return .init(state: .succeeded, connectionDescription: description)
                case .waitingForPhone:
                    return .init(state: .waitingForPhone, error: .init(.transport, stage: "phoneInstall.connect",
                        recovery: "Open Orbit on the enrolled iPhone and check its Apple installation connection."))
                case .failed:
                    return .init(state: .failed, error: .init(.integrity, stage: "phoneInstall.prepare",
                        recovery: "Orbit couldn’t prepare the signed build on your iPhone. Check the phone diagnostics."))
                case .unknownCompletion:
                    return .init(state: .unknownCompletion, error: .init(.unknown, stage: "phoneInstall.readback",
                        recovery: "Reconnect your iPhone so Orbit can check the installed revision."))
                }
            } onCancel: { socket.close() }
        } catch {
            let state: CodeInstallAttempt.State = handedOff ? .unknownCompletion : (Task.isCancelled ? .cancelled : .waitingForPhone)
            return .init(state: state, error: .init(handedOff ? .unknown : .transport, stage: "phoneInstall.transfer",
                recovery: handedOff ? "Reconnect your iPhone so Orbit can check the installed revision." : "Open Orbit on your iPhone to continue the install."))
        }
    }

    private static func readReply(_ socket: any CodeDeviceFlowSocket) async throws -> CodeSignedBuildReply {
        try await withTaskCancellationHandler {
            var data = Data()
            while let bytes = try await socket.read(maximum: 4096) {
                guard data.count <= 4096 - bytes.count else { throw CodeFailure("The phone returned an oversized installation result.") }
                data.append(bytes)
            }
            return try JSONDecoder().decode(CodeSignedBuildReply.self, from: data)
        } onCancel: { socket.close() }
    }
}
