#if os(iOS)
import UIKit
import OrbitCore

/// Owns the startup lease and job polling independently of the selected tab or modal.
@MainActor public final class CodeBuildMonitor {
    public static let changed = Notification.Name("CodeBuildMonitor.changed")
    private let client: CodeClient
    private let status: ((String) async throws -> CodeJob)?
    private let defaults: UserDefaults
    private let peerID: () -> String
    private var peer = ""
    private var timer: Timer?
    private var polling = false
    private var acknowledgingInstall = false
    private var installLease: UIBackgroundTaskIdentifier = .invalid
    private var lease: UIBackgroundTaskIdentifier = .invalid
    private var monitoringLease: UIBackgroundTaskIdentifier = .invalid
    private var activityProgress = CodeBuildActivityProgress()
    private var hasConfirmedStatus = false
    private var startingPhoneInstall = false
    private let activity: any CodeBuildActivityReporting
    private let background: any CodeBuildBackgroundMonitoring
    private let isActive: @MainActor () -> Bool
    private var title = "Build"
    private var disconnected = false
    public private(set) var job: CodeJob?
    public private(set) var isStarting = false
    public var becameIdle: (() -> Void)?
    private var activityKey: String { "Code.buildActivityJob." + peer }
    private var handoffKey: String { "Code.installHandoff." + peer }
    private var didHandOff: Bool { job.map { defaults.string(forKey: handoffKey) == $0.id } ?? false }
    private var activeJobKey: String { "Code.activeJob." + peer }
    public var canForwardInBackground: Bool {
        guard peer == peerID() else { return false }
        let hasWindow = background.isRunning || monitoringLease != .invalid || lease != .invalid
        if isStarting { return startingPhoneInstall && hasWindow }
        guard let job, job.shouldMonitorInBackground, !didHandOff else { return false }
        return hasWindow && (job.title.hasPrefix("Build & Install · ") || job.title.hasPrefix("Build & Run · "))
    }
    public var fraction: Double { job.map { activityProgress.fraction(for: $0) } ?? 0 }
    public func fraction(for value: CodeJob) -> Double {
        guard let job, job.id == value.id else { return CodeBuildActivityProgress(value).fraction(for: value) }
        return fraction
    }
    func canSwitchApps(for value: CodeJob) -> Bool {
        if let handoff = value.installHandoff { return handoff.acknowledged }
        return job?.id != value.id || hasConfirmedStatus
    }
    func connectionNotice(for value: CodeJob) -> String? {
        job?.id == value.id && disconnected ? "Reconnecting… Your Mac can keep building while you wait." : nil
    }
    public var stage: String { isStarting ? "Starting on your Mac…" : (job?.progressStage ?? "Build") }
    public var backgroundMessage: String {
        if isStarting { return "Keep Orbit open while the build starts." }
        if let handoff = job?.installHandoff {
            return handoff.acknowledged
                ? "Installing the update. Orbit may close."
                : "Keep Orbit open until the update starts installing."
        }
        if let message = job?.failureMessage { return message }
        if disconnected { return "Reconnecting… Your Mac can keep building while you wait." }
        return "You can leave Orbit. Come back to check progress."
    }

    init(client: CodeClient, defaults: UserDefaults, peerID: @escaping () -> String, status: ((String) async throws -> CodeJob)? = nil, activity: (any CodeBuildActivityReporting)? = nil, background: (any CodeBuildBackgroundMonitoring)? = nil, isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }, pollAutomatically: Bool = true) {
        self.status = status; self.client = client; self.defaults = defaults; self.peerID = peerID
        self.activity = activity ?? CodeBuildLiveActivity(); self.isActive = isActive
        self.background = background ?? CodeBuildBackgroundMonitor()
        NotificationCenter.default.addObserver(self, selector: #selector(activated), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(leavingForeground), name: UIApplication.willResignActiveNotification, object: nil)
        if pollAutomatically { timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        } }
    }
    deinit { timer?.invalidate() }

    public func begin(title: String, phoneInstall: Bool = false) throws {
        guard !isStarting, job?.state != .running else { throw CodeFailure("A build is already running. Wait for it or cancel it first.") }
        self.title = title; peer = peerID(); job = nil; isStarting = true
        startingPhoneInstall = phoneInstall
        activityProgress = CodeBuildActivityProgress(); hasConfirmedStatus = false
        disconnected = false
        defaults.removeObject(forKey: handoffKey)
        lease = UIApplication.shared.beginBackgroundTask(withName: "Start remote build") { [weak self] in
            self?.endLease()
        }
        if phoneInstall, isActive() { background.start(title: title) }
        publish()
    }
    public func endStarting(peer origin: String) {
        guard peer == origin else { return }
        isStarting = false; endLease()
        if job == nil {
            background.finish(success: false, after: nil)
            becameIdle?()
        }
        publish()
    }
    public func accept(_ received: CodeJob) {
        accept(received, polled: false)
    }
    private func accept(_ received: CodeJob, polled: Bool) {
        guard peer == peerID() else { return }
        // A late status reply must not resurrect a completed job.
        if job?.id == received.id, job?.state != .running, received.state == .running { return }
        let value = received.estimatingProgress(from: job)
        CodeBuildCatalog(defaults: defaults).record(value, peer: peer)
        if job?.id != value.id {
            activityProgress = CodeBuildActivityProgress()
            hasConfirmedStatus = false
        }
        job = value; isStarting = false; disconnected = false
        activityProgress.record(value)
        defaults.set(value.id, forKey: activeJobKey)
        if !isActive(), lease != .invalid { leavingForeground() }
        endLease()
        let stage: String
        let phase: CodeBuildActivityAttributes.ContentState.Phase
        switch value.state {
        case .running:
            if value.installHandoff != nil || didHandOff {
                phase = .handoff; stage = "Build complete · Updating Orbit…"
            } else {
                phase = .running
                let detail = value.progressDetail.map { $0 + " · " } ?? ""
                stage = String((detail + value.progressStage).prefix(180))
            }
        case .succeeded:
            phase = .succeeded
            let installed = value.title.hasPrefix("Build & Install · ") || value.title.hasPrefix("Build & Run · ")
            let result = installed ? "Installed on your phone" : "Build completed"
            stage = value.includesLocalChanges == true ? result + "\nIncludes uncommitted changes." : result
        case .failed: phase = .failed; stage = "Build failed"
        case .cancelled: phase = .cancelled; stage = "Build cancelled"
        }
        let delivery = reportActivity(phase, stage: stage, polled: polled)
        publish()
        if value.state != .running { complete(after: delivery) }
        else if value.installHandoff != nil { prepareForInstall(value, after: delivery) }
    }
    /// Reattach status monitoring without starting another Mac build.
    public func observe(_ value: CodeJob) {
        guard !isStarting else { return }
        if job?.id == value.id, peer == peerID() { accept(value) }
        else if job?.state != .running, value.state == .running {
            peer = peerID(); job = nil; title = value.title
            accept(value)
        }
    }
    @discardableResult private func reportActivity(_ phase: CodeBuildActivityAttributes.ContentState.Phase, stage: String, polled: Bool = false) -> Task<Void, Never>? {
        guard let job else { return nil }
        let start = phase == .running && isActive() && defaults.string(forKey: activityKey) != job.id
        if start { defaults.set(job.id, forKey: activityKey) }
        background.update(stage: stage, polled: polled, finished: phase == .succeeded || phase == .handoff)
        let state = CodeBuildActivityAttributes.ContentState(phase: phase, stage: stage, progress: fraction)
        return activity.report(state, jobID: job.id, title: title, start: start)
    }
    @objc func leavingForeground() {
        guard monitoringLease == .invalid, peer == peerID(), job?.shouldMonitorInBackground == true, !didHandOff else { return }
        monitoringLease = UIApplication.shared.beginBackgroundTask(withName: "Check Mac build status") { [weak self] in
            self?.monitoringExpired()
        }
    }
    func monitoringExpired() {
        OrbitDiagnostics.shared.record("build_activity", "monitoring_expired", ["job": job?.id ?? ""])
        // ActivityKit marks the last snapshot stale if suspension prevents further polling.
        endMonitoringLease()
    }
    @objc public func activated() {
        endMonitoringLease()
        let origin = peerID()
        if peer != origin {
            background.finish(success: false, after: nil)
            job = nil; isStarting = false; endLease(); peer = origin
            activity.removeActivities(except: defaults.string(forKey: activeJobKey))
        }
        Task {
            if job == nil, let id = defaults.string(forKey: activeJobKey) {
                if let value = try? await loadStatus(id), origin == peerID(),
                   job == nil, !isStarting, defaults.string(forKey: activeJobKey) == id, value.id == id {
                    title = value.title
                    accept(value)
                }
            }
            await tick()
        }
    }
    func tick() async {
        guard peer == peerID(), let job, job.state == .running, !polling,
              isActive() || background.isRunning || monitoringLease != .invalid || acknowledgingInstall else { return }
        polling = true
        defer { polling = false }
        let origin = peer
        do {
            let value = try await loadStatus(job.id)
            guard origin == peerID(), self.job?.id == job.id, value.id == job.id else { return }
            hasConfirmedStatus = true
            accept(value, polled: true)
        } catch {
            guard origin == peerID(), self.job?.id == job.id, self.job?.state == .running else { return }
            disconnected = true
            if !didHandOff { reportActivity(.running, stage: "Mac unreachable · Progress paused") }
            publish()
        }
    }
    private func loadStatus(_ id: String) async throws -> CodeJob {
        if let status { return try await status(id) }
        var request = CodeRequest(.job); request.jobID = id
        guard let job = try await client.call(request).job else { throw CodeFailure("The Mac returned no build status.") }
        return job
    }
    public func show(_ value: CodeJob, from controller: UIViewController, console: Bool = false, iconPNG: Data? = nil, xcodeRecovery: ((UIViewController, CodeXcodeCompatibility) -> Void)? = nil) {
        observe(value)
        controller.present(UINavigationController(rootViewController: CodeLogController(job: value, showConsole: console, monitor: self, iconPNG: iconPNG, xcodeRecovery: xcodeRecovery)), animated: true)
    }
    private func publish() {
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    private func prepareForInstall(_ value: CodeJob, after delivery: Task<Void, Never>?) {
        guard let handoff = value.installHandoff else { return }
        let origin = peer, id = value.id
        // Persist before acknowledging so the install that replaces this app
        // cannot start another activity after relaunch.
        defaults.set(id, forKey: handoffKey)
        background.finish(success: true, after: delivery)
        if handoff.acknowledged {
            releaseMonitoringLease(after: delivery)
            if !acknowledgingInstall { becameIdle?() }
            return
        }
        guard !acknowledgingInstall else { return }
        acknowledgingInstall = true
        installLease = UIApplication.shared.beginBackgroundTask(withName: "Acknowledge Orbit update") { [weak self] in
            self?.endInstallLease()
        }
        releaseMonitoringLease(after: delivery)
        Task {
            defer { acknowledgingInstall = false; endInstallLease(); becameIdle?() }
            await delivery?.value
            guard origin == peerID(), job?.id == id, job?.state == .running else { return }
            var request = CodeRequest(.acknowledgeInstall); request.jobID = id; request.handoffToken = handoff.token
            do {
                guard let reply = try await client.call(request).job else { throw CodeFailure("Couldn’t start installing the update. Reconnect to your Mac and try again.") }
                guard origin == peerID(), job?.id == id else { return }
                accept(reply)
            } catch {
                guard origin == peerID(), job?.id == id else { return }
                disconnected = true
                NotificationCenter.default.post(name: Self.changed, object: self)
            }
        }
    }
    private func endInstallLease() {
        if installLease != .invalid { UIApplication.shared.endBackgroundTask(installLease); installLease = .invalid }
    }
    private func endLease() {
        if lease != .invalid { UIApplication.shared.endBackgroundTask(lease); lease = .invalid }
    }
    private func endMonitoringLease() {
        if monitoringLease != .invalid {
            UIApplication.shared.endBackgroundTask(monitoringLease)
            monitoringLease = .invalid
        }
    }
    private func releaseMonitoringLease(after delivery: Task<Void, Never>?) {
        guard monitoringLease != .invalid else { return }
        guard let delivery else { endMonitoringLease(); return }
        let current = monitoringLease
        Task {
            await delivery.value
            if monitoringLease == current { endMonitoringLease() }
        }
    }
    private func complete(after delivery: Task<Void, Never>?) {
        let activeKey = activeJobKey, handoffKey = handoffKey, id = job?.id
        background.finish(success: job?.state == .succeeded, after: delivery)
        if let delivery {
            Task {
                // If iOS suspends this app before the activity ends, a later
                // launch can still reconcile the saved job with the Mac.
                await delivery.value
                if defaults.string(forKey: activeKey) == id { defaults.removeObject(forKey: activeKey) }
                if defaults.string(forKey: handoffKey) == id { defaults.removeObject(forKey: handoffKey) }
            }
        } else {
            defaults.removeObject(forKey: activeKey)
            defaults.removeObject(forKey: handoffKey)
        }
        releaseMonitoringLease(after: delivery)
        becameIdle?()
    }
}

/// Keep the sheet and Live Activity on the same observed units when an
/// installation snapshot omits command counts.
struct CodeBuildActivityProgress {
    private var completedCommands = 0
    private let limit = Int.max / 4

    init(_ job: CodeJob? = nil) {
        if let job { record(job) }
    }

    mutating func record(_ job: CodeJob) {
        completedCommands = max(completedCommands, min(limit, job.progress?.completedTasks ?? 0))
    }

    func fraction(for job: CodeJob) -> Double {
        let units = units(for: job)
        return Double(units.completed) / Double(units.total)
    }

    func units(for job: CodeJob) -> (completed: Int64, total: Int64) {
        let active = min(limit, max(0, job.progress?.activeTasks ?? 0))
        let completed = Int64(1 + completedCommands + (job.builtAt == nil ? 0 : 1))
        let total = completed + Int64(active) + 1
        return (job.state == .succeeded ? total : completed, total)
    }
}
#endif
