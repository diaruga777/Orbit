import Foundation
import CryptoKit
import OrbitCore

/// Receives one retained archive. EOF is an explicit handoff from the Mac.
public final class CodePhoneSignedBuildSocket: CodeDeviceFlowSocket, Sendable {
    private let receiver: Receiver

    public init(root: URL, install: @escaping @Sendable (CodeSignedBuildOffer, URL) async -> CodeSignedBuildReply) throws {
        receiver = try Receiver(root: root, install: install)
    }

    public func write(_ data: Data) async throws { try await receiver.write(data) }
    public func halfClose() async throws { try await receiver.finish() }
    public func read(maximum: Int) async throws -> Data? { try await receiver.read(maximum: maximum) }
    public func close() { Task { [receiver] in await receiver.close() } }

    private actor Receiver {
        private let directory: URL
        private let archive: URL
        private let file: FileHandle
        private let install: @Sendable (CodeSignedBuildOffer, URL) async -> CodeSignedBuildReply
        private var offer: CodeSignedBuildOffer?
        private var size = 0
        private var hash = SHA256()
        private var handedOff = false
        private var closed = false
        private var reply: Data?
        private var reader: CheckedContinuation<Void, Never>?

        init(root: URL, install: @escaping @Sendable (CodeSignedBuildOffer, URL) async -> CodeSignedBuildReply) throws {
            directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            archive = directory.appendingPathComponent("Build.ipa")
            self.install = install
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            do {
                guard FileManager.default.createFile(atPath: archive.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CodeFailure("Couldn’t save the signed build.")
                }
                file = try FileHandle(forWritingTo: archive)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        func write(_ data: Data) throws {
            guard !closed, !handedOff else { throw CodeFailure("The signed build transfer ended.") }
            if let offer {
                guard !data.isEmpty, data.count <= offer.archiveSize - size else { throw CodeFailure("The signed build exceeds its offer.") }
                try file.write(contentsOf: data)
                hash.update(data: data)
                size += data.count
            } else {
                guard data.count <= 4096 else { throw CodeFailure("The signed build offer is too large.") }
                let value = try JSONDecoder().decode(CodeSignedBuildOffer.self, from: data)
                try value.validate()
                offer = value
            }
        }

        func finish() async throws {
            try Task.checkCancellation()
            guard let offer, !closed, !handedOff else { throw CodeFailure("The signed build transfer ended.") }
            handedOff = true
            defer { try? FileManager.default.removeItem(at: directory) }
            try file.close()
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            let result: CodeSignedBuildReply
            if offer.archiveSize == size, offer.archiveDigest == digest {
                result = await install(offer, archive)
            } else {
                result = CodeSignedBuildReply(.failed)
            }
            if !closed { reply = try JSONEncoder().encode(result) }
            reader?.resume()
            reader = nil
        }

        func read(maximum: Int) async throws -> Data? {
            guard maximum > 0, reader == nil else { throw CodeFailure("Invalid signed build reply read.") }
            if reply == nil, !closed {
                await withCheckedContinuation { reader = $0 }
            }
            guard !closed, let reply, !reply.isEmpty else { return nil }
            let bytes = Data(reply.prefix(maximum))
            self.reply = Data(reply.dropFirst(bytes.count))
            return bytes
        }

        func close() {
            guard !closed else { return }
            closed = true
            reader?.resume()
            reader = nil
            if !handedOff {
                try? file.close()
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }
}
