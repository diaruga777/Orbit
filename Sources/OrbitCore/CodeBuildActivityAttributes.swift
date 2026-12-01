#if os(iOS)
import ActivityKit
import Foundation

public struct CodeBuildActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public enum Phase: String, Codable {
            case running, succeeded, failed, cancelled, handoff
        }

        public var phase: Phase
        public var stage: String
        public var progress: Double

        public init(phase: Phase, stage: String, progress: Double) {
            self.phase = phase
            self.stage = stage
            self.progress = progress
        }

        public var symbol: String {
            switch phase {
            case .running: "hammer"
            case .succeeded: "checkmark.circle.fill"
            case .failed: "exclamationmark.circle.fill"
            case .cancelled: "pause.circle"
            case .handoff: "arrow.down.circle"
            }
        }
    }

    public let jobID: String
    public let title: String

    public init(jobID: String, title: String) {
        self.jobID = jobID
        self.title = title
    }
}
#endif
