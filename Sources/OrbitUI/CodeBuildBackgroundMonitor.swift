#if os(iOS)
import BackgroundTasks
import Foundation
import OrbitCore

@MainActor protocol CodeBuildBackgroundMonitoring: AnyObject {
    var isRunning: Bool { get }
    func start(title: String)
    func update(stage: String, completed: Int64, total: Int64)
    func finish(success: Bool, after delivery: Task<Void, Never>?)
}

/// Keeps polling the Mac after the short UIApplication background window ends.
@MainActor final class CodeBuildBackgroundMonitor: CodeBuildBackgroundMonitoring {
    private let scheduler = BGTaskScheduler.shared
    private var identifier: String?
    private var task: BGContinuedProcessingTask?
    private var pendingResult: Bool?
    private var stage = ""
    private var completed: Int64 = 0
    private var total: Int64 = 1
    var isRunning: Bool { task != nil }

    func start(title: String) {
        if let identifier { finish(id: identifier, success: false) }
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let id = bundleID + ".install-status." + UUID().uuidString
        let title = String(title.prefix(180))
        stage = "Starting on your Mac…"
        completed = 0
        total = 1
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let continued = task as? BGContinuedProcessingTask, self.identifier == id else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.task = continued
                continued.expirationHandler = { [weak self, weak continued] in
                    Task { @MainActor in
                        guard let self, self.identifier == id else { return }
                        if self.pendingResult == nil {
                            continued?.updateTitle("Monitoring ended", subtitle: "Open Orbit for the latest status.")
                        }
                        OrbitDiagnostics.shared.record("build_activity", "continued_monitoring_expired")
                        self.finish(id: id, success: false)
                    }
                }
                self.updateTask()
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

    func update(stage: String, completed: Int64, total: Int64) {
        self.stage = stage
        self.completed = completed
        self.total = total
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
        if task.progress.totalUnitCount != total { task.progress.totalUnitCount = total }
        if task.progress.completedUnitCount != completed { task.progress.completedUnitCount = completed }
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
#endif
