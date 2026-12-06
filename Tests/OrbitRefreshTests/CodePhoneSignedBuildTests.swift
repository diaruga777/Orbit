import CryptoKit
import XCTest
@testable import OrbitRefresh
import OrbitCore

final class CodePhoneSignedBuildTests: XCTestCase {
    private func offer(_ archive: Data) -> CodeSignedBuildOffer {
        let project = CodeProject(path: "/fixture/App.xcodeproj", scheme: "App")
        let target = CodeOvernightTarget(peerID: "peer", deviceID: "phone", project: project, branch: "main", generation: "generation")
        let artifact = CodeBuildArtifact(id: UUID().uuidString, jobID: "job", target: target, bundleID: "org.fixture.app",
            version: "1.0", build: "42", commit: "revision", digest: "", signingAuthority: "", byteCount: 0)
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        return CodeSignedBuildOffer(artifact: artifact, archive: CodeRefreshArchiveChunk(artifactID: artifact.id, digest: digest,
            byteCount: archive.count, offset: 0, bytes: archive))
    }

    func testReceivesCompleteArchiveBeforeHandoffAndReturnsAppleRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = Data(repeating: 7, count: 100)
        let offer = offer(archive)
        let installed = expectation(description: "Apple installer called")
        let socket = try CodePhoneSignedBuildSocket(root: root) { offered, url in
            XCTAssertEqual(offered.artifactID, offer.artifactID)
            XCTAssertEqual(try? Data(contentsOf: url), archive)
            installed.fulfill()
            return CodeSignedBuildReply(.installed, revision: [
                "CFBundleIdentifier": "org.fixture.app", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "42",
            ])
        }
        defer { socket.close() }
        try await socket.write(JSONEncoder().encode(offer))
        try await socket.write(Data(archive.prefix(40)))
        try await socket.write(Data(archive.dropFirst(40)))
        async let response = socket.read(maximum: 4096)
        try await socket.halfClose()
        let data = try await response
        let reply = try JSONDecoder().decode(CodeSignedBuildReply.self, from: XCTUnwrap(data))
        XCTAssertEqual(reply.state, .installed)
        XCTAssertTrue(offer.matches(try XCTUnwrap(reply.revision)))
        let eof = try await socket.read(maximum: 4096)
        XCTAssertNil(eof)
        await fulfillment(of: [installed], timeout: 1)
    }

    func testRejectsChangedArchiveWithoutInvokingApple() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = try CodePhoneSignedBuildSocket(root: root) { _, _ in
            XCTFail("A corrupt archive must not reach Apple.")
            return CodeSignedBuildReply(.unknownCompletion)
        }
        defer { socket.close() }
        try await socket.write(JSONEncoder().encode(offer(Data([1, 2, 3]))))
        try await socket.write(Data([1, 2, 4]))
        try await socket.halfClose()
        let data = try await socket.read(maximum: 4096)
        let reply = try JSONDecoder().decode(CodeSignedBuildReply.self, from: XCTUnwrap(data))
        XCTAssertEqual(reply.state, .failed)
    }
}
