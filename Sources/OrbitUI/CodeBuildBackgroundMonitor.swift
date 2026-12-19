#if os(iOS)
import BackgroundTasks
import Foundation
import OrbitCore

@MainActor protocol CodeBuildBackgroundMonitoring: AnyObject {
    var isRunning: Bool { get }
    func start(title: String)
    func update(stage: String, polled: Bool, finished: Bool)
    func finish(success: Bool, after delivery: Task<Void, Never>?)
}

protocol CodeBuildStatusTask: AnyObject {
    var progress: Progress { get }
    var title: String { get }
    var subtitle: String { get }
    var expirationHandler: (@Sendable () -> Void)? { get set }
    func updateTitle(_ title: String, subtitle: String)
    func setTaskCompleted(success: Bool)
}

extension BGContinuedProcessingTask: CodeBuildStatusTask {}

/// Keeps polling the Mac after the short UIApplication background window ends.
@MainActor final class CodeBuildBackgroundMonitor: CodeBuildBackgroundMonitoring {
    private let scheduler = BGTaskScheduler.shared
    private var identifier: String?
    private var task: (any CodeBuildStatusTask)?
    private var pendingResult: Bool?
    private var stage = ""
    private var checks = CodeBuildStatusChecks()
    var isRunning: Bool { task != nil }

    func start(title: String) {
        if let identifier { finish(id: identifier, success: false) }
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let id = bundleID + ".install-status." + UUID().uuidString
        let title = String(title.prefix(180))
        stage = "Starting on your Mac…"
        checks = CodeBuildStatusChecks()
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let continued = task as? BGContinuedProcessingTask, self.identifier == id else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.attach(continued, id: id)
            }
        }) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: stage)
        request.strategy = .fail
        identifier = id
        do { try scheduler.submit(request) }
        catch {
            finish(id: id, success: false)
            OrbitDiagnostics.shared.error("build_activity", "continued_monitoring_unavailable", error)
        }
    }

    func attach(_ task: any CodeBuildStatusTask, id: String) {
        identifier = id
        self.task = task
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.identifier == id else { return }
                if self.pendingResult == nil {
                    // Only the local status check is ending. Leave the durable job
                    // and its ActivityKit snapshot available for reconciliation.
                    self.task?.updateTitle("Check Orbit for updates", subtitle: self.stage)
                }
                OrbitDiagnostics.shared.record("build_activity", "continued_monitoring_expired")
                self.finish(id: id, success: true)
            }
        }
        updateTask()
    }

    func update(stage: String, polled: Bool, finished: Bool) {
        guard identifier != nil, pendingResult == nil else { return }
        self.stage = stage
        checks.record(polled: polled, finished: finished)
        updateTask()
    }

    func finish(success: Bool, after delivery: Task<Void, Never>?) {
        guard let id = identifier, pendingResult == nil else { return }
        guard let delivery else { finish(id: id, success: success); return }
        pendingResult = success
        Task {
            await delivery.value
            finish(id: id, success: success)
        }
    }

    private func updateTask() {
        guard let task else { return }
        if task.subtitle != stage { task.updateTitle(task.title, subtitle: stage) }
        checks.apply(to: task.progress)
    }

    private func finish(id: String, success: Bool) {
        guard identifier == id else { return }
        identifier = nil
        let result = pendingResult ?? success
        pendingResult = nil
        if let task {
            self.task = nil
            task.expirationHandler = nil
            task.setTaskCompleted(success: result)
        } else {
            scheduler.cancel(taskRequestWithIdentifier: id)
        }
    }
}

/// The system task checks status. Xcode command counts can regress or stay
/// frozen throughout installation, even as fresh Mac replies arrive each second.
/// Reserve one check for the final reply. Never advance on a timer or a retry.
private struct CodeBuildStatusChecks {
    private var replies: Int64 = 0
    private var finished = false

    mutating func record(polled: Bool, finished: Bool) {
        if polled { replies += 1 }
        self.finished = finished
    }

    func apply(to progress: Progress) {
        let total = replies + 1
        let completed = finished ? total : replies
        if progress.totalUnitCount != total { progress.totalUnitCount = total }
        if progress.completedUnitCount != completed { progress.completedUnitCount = completed }
    }
}
#endif
