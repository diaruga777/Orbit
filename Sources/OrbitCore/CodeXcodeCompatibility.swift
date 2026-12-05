import Foundation

public struct CodeXcodeCompatibility: Codable, Equatable, Sendable, LocalizedError {
    public var iOSVersion: String?
    public var xcodeVersion: String?

    public init(iOSVersion: String? = nil, xcodeVersion: String? = nil) {
        self.iOSVersion = iOSVersion
        self.xcodeVersion = xcodeVersion
    }

    public var errorDescription: String? {
        let phone = iOSVersion.map { "This device’s iOS version (\($0))" } ?? "This device’s iOS version"
        let xcode = xcodeVersion.map { "Xcode \($0)" } ?? "the selected Xcode"
        return "\(phone) is too new for \(xcode) on your Mac. Update Xcode to continue."
    }

    public var minimumSDK: String? {
        iOSVersion.map { $0.split(separator: ".").prefix(2).joined(separator: ".") }
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func components(_ version: String) -> [Int] {
            Array((version.split(separator: ".").compactMap { Int($0) } + [0, 0, 0]).prefix(3))
        }
        let left = components(lhs), right = components(rhs)
        if left == right { return .orderedSame }
        return left.lexicographicallyPrecedes(right) ? .orderedAscending : .orderedDescending
    }

    /// Xcode reports versions followed by a build number in parentheses.
    public static func version(in text: String?) -> String? {
        guard let text, let value = text.split(whereSeparator: \.isWhitespace).first,
              value.wholeMatch(of: #/[0-9]{1,3}(\.[0-9]{1,3}){0,2}/#) != nil else { return nil }
        return String(value)
    }
}

public struct CodeXcodeUpdate: Codable, Equatable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable {
        case awaitingMac, checking, downloading, installing, verifying, ready, lowStorage, failed, cancelled

        public var isWorking: Bool { [.checking, .downloading, .installing, .verifying].contains(self) }
    }

    public var id = UUID().uuidString
    public var targetID: String
    public var issue: CodeXcodeCompatibility
    public var phase: Phase = .awaitingMac
    public var message = "Open Orbit Mac → Apps and choose Install Xcode."
    public var version: String?
    public var downloadProgress: Double?

    public init(targetID: String, issue: CodeXcodeCompatibility) {
        self.targetID = targetID
        self.issue = issue
    }
}
