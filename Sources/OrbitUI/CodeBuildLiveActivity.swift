#if os(iOS)
import ActivityKit
import Foundation
import OrbitCore

@MainActor protocol CodeBuildActivityReporting: AnyObject {
    @discardableResult func report(_ state: CodeBuildActivityAttributes.ContentState, jobID: String, title: String, start: Bool) -> Task<Void, Never>?
    func removeActivities(except jobID: String?)
}

@MainActor final class CodeBuildLiveActivity: CodeBuildActivityReporting {
    private typealias BuildActivity = Activity<CodeBuildActivityAttributes>
    private var pending: Task<Void, Never>?
    private var last: (activity: BuildActivity, content: ActivityContent<CodeBuildActivityAttributes.ContentState>)?

    @discardableResult func report(_ state: CodeBuildActivityAttributes.ContentState, jobID: String, title: String, start: Bool) -> Task<Void, Never>? {
        let now = Date()
        let running = state.phase == .running
        let content = ActivityContent(state: state, staleDate: running ? now.addingTimeInterval(20) : nil)
        if let activity = activeActivity(for: jobID) {
            if let last, last.activity.id == activity.id {
                if last.content.state.phase != .running { return pending }
                // Refresh the stale date while polls succeed, including unchanged steps.
                if last.content.state == state, let staleDate = last.content.staleDate,
                   staleDate.timeIntervalSince(now) > 10 { return nil }
            }
            last = (activity, content)
            let previous = pending
            pending = Task {
                await previous?.value
                if running {
                    // Skip queued progress when a newer snapshot is ready,
                    // especially if the confirmed result has already arrived.
                    guard last?.activity.id == activity.id, last?.content.staleDate == content.staleDate else { return }
                    await activity.update(content)
                } else {
                    await activity.end(content, dismissalPolicy: .after(Date().addingTimeInterval(120)))
                    OrbitDiagnostics.shared.record("build_activity", "finished", ["job": jobID, "outcome": state.phase.rawValue])
                }
            }
            return pending
        } else if start, running, ActivityAuthorizationInfo().areActivitiesEnabled {
            do {
                let activity = try BuildActivity.request(attributes: .init(jobID: jobID, title: String(title.prefix(180))), content: content)
                last = (activity, content)
                OrbitDiagnostics.shared.record("build_activity", "started", ["job": jobID])
            } catch {
                OrbitDiagnostics.shared.error("build_activity", "start_failed", error, ["job": jobID])
            }
        }
        return nil
    }

    private func activeActivity(for jobID: String) -> BuildActivity? {
        let matches: (BuildActivity) -> Bool = {
            $0.attributes.jobID == jobID && ($0.activityState == .active || $0.activityState == .stale)
        }
        if let activity = last?.activity, matches(activity) { return activity }
        return BuildActivity.activities.first(where: matches)
    }

    func removeActivities(except jobID: String?) {
        let old = BuildActivity.activities.filter {
            $0.attributes.jobID != jobID && ($0.activityState == .active || $0.activityState == .stale)
        }
        guard !old.isEmpty else { return }
        let previous = pending
        pending = Task {
            await previous?.value
            for activity in old { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
#endif
