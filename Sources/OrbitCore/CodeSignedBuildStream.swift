import Foundation

public struct CodeSignedBuildOffer: Codable, Sendable {
    public static let byteLimit = 2 * 1024 * 1024 * 1024
    public let artifactID: String
    public let bundleID: String
    public let version: String
    public let build: String
    public let archiveSize: Int
    public let archiveDigest: String

    public init(artifact: CodeBuildArtifact, archive: CodeRefreshArchiveChunk) {
        artifactID = artifact.id
        bundleID = artifact.bundleID
        version = artifact.version
        build = artifact.build
        archiveSize = archive.byteCount
        archiveDigest = archive.digest
    }

    public func validate() throws {
        guard UUID(uuidString: artifactID) != nil,
              !bundleID.isEmpty, bundleID.utf8.count <= 255, bundleID.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
              }),
              !bundleID.lowercased().contains("webdriveragent"),
              !version.isEmpty, version.utf8.count <= 64,
              !build.isEmpty, build.utf8.count <= 64,
              (1...Self.byteLimit).contains(archiveSize),
              archiveDigest.utf8.count == 64, archiveDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw CodeFailure("Invalid signed build offer.") }
    }

    public func matches(_ revision: [String: String]) -> Bool {
        revision["CFBundleIdentifier"] == bundleID &&
            revision["CFBundleShortVersionString"] == version &&
            revision["CFBundleVersion"] == build
    }
}

public struct CodeSignedBuildReply: Codable, Sendable {
    public enum State: String, Codable, Sendable { case installed, waitingForPhone, failed, unknownCompletion }
    public let state: State
    public let revision: [String: String]?
    public init(_ state: State, revision: [String: String]? = nil) {
        self.state = state
        self.revision = revision
    }
}
