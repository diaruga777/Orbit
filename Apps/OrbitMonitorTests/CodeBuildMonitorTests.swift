import XCTest
import OrbitCore
@testable import OrbitUI

@MainActor final class CodeBuildMonitorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    override func setUp() {
        super.setUp()
        suite = "OrbitMonitorTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }
    private func monitor(_ activity: BuildActivity, peer: @escaping () -> String = { "mac" },
                         isActive: @escaping () -> Bool = { true },
                         status: ((String) async throws -> CodeJob)? = nil) -> CodeBuildMonitor {
        CodeBuildMonitor(client: CodeClient { _ in throw CodeFailure("No transport in this test") },
            defaults: defaults, peerID: peer, status: status, activity: activity, isActive: isActive, pollAutomatically: false)
    }

    func testActivityCountsObservedWorkThroughCompilationAndInstallation() {
        let activity = BuildActivity(), monitor = monitor(activity)
        var job = CodeJob(id: "reader", title: "Build & Install · Reader")
        job.progress = CodeJobProgress(stage: "Compiling", start: 0.1, end: 0.7, estimatedSeconds: 100)
        job.progress?.activeTasks = 4
        monitor.observe(job)
        let initialFraction = monitor.fraction
        XCTAssertEqual(activity.state?.progress, initialFraction)
        job.progress?.completedTasks = 3
        job.progress?.activeTasks = 1
        monitor.accept(job)
        let compiling = monitor.fraction
        XCTAssertGreaterThan(compiling, initialFraction)
        XCTAssertEqual(activity.state?.progress, compiling)
        monitor.accept(job)
        XCTAssertEqual(activity.state?.progress, compiling)

        job.builtAt = Date()
        job.progress = CodeJobProgress(stage: "Installing on your phone…", start: 0.8, end: 0.93, estimatedSeconds: 40)
        monitor.accept(job)
        XCTAssertEqual(activity.state?.phase, .running)
        XCTAssertEqual(activity.state?.stage, "Installing on your phone…")
        XCTAssertGreaterThan(monitor.fraction, compiling)
        XCTAssertLessThan(monitor.fraction, 1)
        XCTAssertEqual(activity.state?.progress, monitor.fraction)

        job.state = .succeeded
        job.includesLocalChanges = true
        monitor.accept(job)
        XCTAssertEqual(activity.state?.phase, .succeeded)
        XCTAssertEqual(activity.state?.stage, "Installed on your phone\nIncludes uncommitted changes.")
        XCTAssertEqual(activity.state?.progress, 1)
        XCTAssertEqual(activity.starts, ["reader"])
    }

    private func expire(_ task: StatusTask) async {
        let completed = expectation(description: "iOS task released on expiration")
        task.onComplete = { completed.fulfill() }
        task.expirationHandler?()
        await fulfillment(of: [completed], timeout: 3)
    }

    func testContinuedTaskTracksFreshRepliesAndExpiresWithoutFailingInstall() async {
        let activity = BuildActivity(), background = CodeBuildBackgroundMonitor(), task = StatusTask()
        var active = true, reachable = true
        var install = CodeJob(id: "reader", title: "Build & Install · Reader")
        install.builtAt = Date()
        install.progress = CodeJobProgress(stage: "Installing on your phone…", start: 0.8, end: 0.93, estimatedSeconds: 40)
        let monitor = CodeBuildMonitor(client: CodeClient { _ in throw CodeFailure("No transport") },
            defaults: defaults, peerID: { "mac" }, status: { _ in
                guard reachable else { throw CodeFailure("Offline") }
                return install
            }, activity: activity, background: background, isActive: { active }, pollAutomatically: false)
        background.attach(task, id: "check")
        monitor.observe(install)
        active = false
        monitor.monitoringExpired()
        let original = activity.state?.progress
        for _ in 0..<90 {
            let before = task.progress.fractionCompleted
            await monitor.tick()
            XCTAssertGreaterThan(task.progress.fractionCompleted, before)
            XCTAssertFalse(task.progress.isFinished)
            XCTAssertEqual(activity.state?.progress, original)
        }
        reachable = false
        await monitor.tick()
        monitor.observe(install)
        XCTAssertEqual(task.progress.completedUnitCount, 90)
        await expire(task)
        XCTAssertEqual(task.results, [true])
        XCTAssertEqual(task.title, "Check Orbit for updates")
        XCTAssertEqual(activity.state?.phase, .running)
        XCTAssertEqual(defaults.string(forKey: "Code.activeJob.mac"), install.id)
        active = true
        reachable = true
        install.state = .succeeded
        await monitor.tick()
        XCTAssertEqual(activity.state?.phase, .succeeded)
        XCTAssertEqual(activity.starts, [install.id])
        XCTAssertEqual(task.results, [true])
    }

    func testExpirationPreservesPendingResultDuringActivityDelivery() async {
        for success in [true, false] {
            let background = CodeBuildBackgroundMonitor(), task = StatusTask()
            background.attach(task, id: "check")
            background.update(stage: "Result", polled: true, finished: success)
            XCTAssertEqual(task.progress.isFinished, success)
            let delivery = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
            background.finish(success: success, after: delivery)
            await expire(task)
            XCTAssertEqual(task.results, [success])
            XCTAssertEqual(task.title, "Reader")
            delivery.cancel()
            await delivery.value
            XCTAssertEqual(task.results, [success])
        }
    }

    func testBackgroundMonitoringExpirationKeepsUnconfirmedInstallRunning() async {
        let activity = BuildActivity()
        var active = true
        var install = CodeJob(id: "reader", title: "Build & Install · Reader")
        install.builtAt = Date()
        install.progress = CodeJobProgress(stage: "Installing on your phone…", start: 0.8, end: 0.93, estimatedSeconds: 40)
        let finished = expectation(description: "Foreground poll delivers confirmed install")
        let monitor = monitor(activity, isActive: { active }, status: { _ in install })
        monitor.observe(install)
        monitor.leavingForeground()
        active = false
        monitor.monitoringExpired()
        XCTAssertEqual(activity.state?.phase, .running)
        XCTAssertEqual(activity.state?.stage, "Installing on your phone…")
        XCTAssertEqual(monitor.job?.state, .running)

        install.state = .succeeded
        activity.onReport = { if $0.phase == .succeeded { finished.fulfill() } }
        active = true
        monitor.activated()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(activity.starts, ["reader"])
        XCTAssertEqual(activity.state?.stage, "Installed on your phone")
    }

    func testConfirmedResultCanFinishWhileBackgrounded() async {
        for state in [CodeJob.State.succeeded, .failed, .cancelled] {
            let activity = BuildActivity()
            var active = true
            let polled = expectation(description: "Polling began")
            let finished = expectation(description: "The Mac confirmed the result")
            var reply: CheckedContinuation<CodeJob, Never>?
            let monitor = monitor(activity, isActive: { active }, status: { _ in
                await withCheckedContinuation { reply = $0; polled.fulfill() }
            })
            let job = CodeJob(id: state.rawValue, title: "Build")
            monitor.observe(job)
            monitor.activated()
            await fulfillment(of: [polled], timeout: 3)
            monitor.leavingForeground()
            active = false
            activity.onReport = { if $0.phase != .running { finished.fulfill() } }
            reply?.resume(returning: CodeJob(id: job.id, title: job.title, state: state))
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(activity.state?.phase.rawValue, state.rawValue)
        }
    }

    func testInstallFinishesAfterShortBackgroundWindowExpires() async throws {
        let activity = BuildActivity(), background = BuildBackgroundMonitor()
        let reported = expectation(description: "Confirmed install is sent to the Live Activity")
        let delivered = expectation(description: "Background monitoring ends after ActivityKit delivery")
        var active = true
        var install = CodeJob(id: "reader", title: "Build & Install · Reader")
        install.builtAt = Date()
        install.progress = CodeJobProgress(stage: "Installing on your phone…", start: 0.8, end: 0.93, estimatedSeconds: 40)
        let monitor = CodeBuildMonitor(client: CodeClient { _ in throw CodeFailure("No transport in this test") },
            defaults: defaults, peerID: { "mac" }, status: { _ in install }, activity: activity,
            background: background, isActive: { active })

        try monitor.begin(title: install.title, phoneInstall: true)
        monitor.accept(install)
        monitor.endStarting(peer: "mac")
        monitor.leavingForeground()
        active = false
        monitor.monitoringExpired()
        XCTAssertTrue(background.isRunning)
        XCTAssertEqual(background.stage, "Installing on your phone…")

        var completeDelivery: CheckedContinuation<Void, Never>?
        activity.delivery = {
            await withCheckedContinuation { continuation in
                completeDelivery = continuation
                reported.fulfill()
            }
        }
        background.onFinish = { success in
            XCTAssertTrue(success)
            delivered.fulfill()
        }
        install.state = .succeeded
        await fulfillment(of: [reported], timeout: 5)
        XCTAssertEqual(activity.state?.phase, .succeeded)
        XCTAssertEqual(activity.state?.stage, "Installed on your phone")
        XCTAssertEqual(activity.state?.progress, 1)
        XCTAssertEqual(defaults.string(forKey: "Code.activeJob.mac"), install.id)
        XCTAssertTrue(background.isRunning)
        completeDelivery?.resume()
        await fulfillment(of: [delivered], timeout: 5)
        XCTAssertFalse(background.isRunning)
    }

    func testReconnectUpdatesActivityWithoutFailingTheJob() async {
        let activity = BuildActivity()
        let paused = expectation(description: "Connection status is reported")
        activity.onReport = { if $0.stage.contains("Progress paused") { paused.fulfill() } }
        let monitor = monitor(activity, status: { _ in throw CodeFailure("Fixture unreachable") })
        monitor.observe(CodeJob(id: "running", title: "Build"))
        monitor.activated()
        await fulfillment(of: [paused], timeout: 3)
        XCTAssertEqual(activity.state?.phase, .running)
        XCTAssertEqual(monitor.job?.state, .running)
    }

    func testStartupCreatesNoActivityUntilTheMacAcceptsAJob() throws {
        let activity = BuildActivity(), monitor = monitor(activity)
        try monitor.begin(title: "Build Orbit")
        XCTAssertTrue(activity.starts.isEmpty)
        monitor.activated()
        XCTAssertTrue(activity.starts.isEmpty)
        monitor.accept(CodeJob(id: "accepted", title: "Build Orbit"))
        monitor.endStarting(peer: "mac")
        monitor.observe(CodeJob(id: "accepted", title: "Build Orbit"))
        monitor.activated()
        XCTAssertEqual(activity.starts, ["accepted"])
    }

    func testInterruptedStartupCanReattachWithoutAFailedStartupActivity() throws {
        let activity = BuildActivity(), monitor = monitor(activity)
        try monitor.begin(title: "Build Orbit")
        monitor.endStarting(peer: "mac")
        XCTAssertNil(activity.state)
        monitor.observe(CodeJob(id: "accepted", title: "Build Orbit"))
        XCTAssertEqual(activity.starts, ["accepted"])
        XCTAssertEqual(activity.state?.phase, .running)
    }

    func testRelaunchReconcilesTheExistingActivityWithTheMacResult() async {
        let activity = BuildActivity()
        let job = CodeJob(id: "running", title: "Build")
        monitor(activity).observe(job)
        let finished = expectation(description: "Restored monitor reports the existing job's outcome")
        let restored = monitor(activity, status: { id in CodeJob(id: id, title: "Build", state: .succeeded) })
        activity.onReport = { if $0.phase == .succeeded { finished.fulfill() } }
        restored.activated()
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(activity.kept, job.id)
        XCTAssertEqual(activity.starts, ["running"])
        XCTAssertEqual(restored.job?.state, .succeeded)
    }

    func testRelaunchDoesNotRequestAnotherActivityForTheSameRunningJob() {
        let activity = BuildActivity()
        let job = CodeJob(id: "running", title: "Build")
        monitor(activity).observe(job)
        let restored = monitor(activity)
        for _ in 0..<3 { restored.observe(job); restored.activated() }
        XCTAssertEqual(activity.starts, ["running"])
        XCTAssertEqual(restored.job?.state, .running)
    }

    func testFailureTakesPrecedenceOverAnOldHandoff() {
        let activity = BuildActivity(), monitor = monitor(activity)
        var job = CodeJob(id: "self", title: "Build Orbit")
        monitor.observe(job)
        job.state = .failed
        job.installHandoff = CodeInstallHandoff(acknowledged: true)
        monitor.accept(job)
        XCTAssertEqual(activity.state?.phase, .failed)
    }

    func testSelfInstallWaitsForActivityEndBeforeAcknowledgement() async {
        let activity = BuildActivity()
        var ended = false
        let acknowledged = expectation(description: "Handoff is acknowledged after activity ends")
        activity.delivery = {
            await Task.yield()
            ended = true
        }
        let monitor = CodeBuildMonitor(client: CodeClient { _ in
            await MainActor.run {
                XCTAssertTrue(ended)
                XCTAssertEqual(activity.state?.phase, .handoff)
                acknowledged.fulfill()
            }
            throw CodeFailure("Lost acknowledgement reply")
        }, defaults: defaults, peerID: { "mac" }, activity: activity, isActive: { true }, pollAutomatically: false)
        var job = CodeJob(id: "self", title: "Build Orbit")
        monitor.observe(job)
        job.installHandoff = CodeInstallHandoff()
        monitor.accept(job)
        await fulfillment(of: [acknowledged], timeout: 3)
        XCTAssertEqual(activity.starts, ["self"])
        XCTAssertEqual(monitor.job?.state, .running)
    }

    func testLateRunningSnapshotCannotReplaceConfirmedResult() {
        let activity = BuildActivity(), monitor = monitor(activity)
        let job = CodeJob(id: "reader", title: "Build")
        monitor.observe(job)
        var result = job
        result.state = .succeeded
        monitor.accept(result)
        monitor.observe(job)
        XCTAssertEqual(activity.state?.phase, .succeeded)
        XCTAssertEqual(monitor.job?.state, .succeeded)
    }

    func testHandoffTimeoutExplainsRecoveryWhileRetainingTheMacJob() {
        let activity = BuildActivity(), monitor = monitor(activity)
        let target = CodeOvernightTarget(peerID: "mac", deviceID: "fixture",
            project: CodeProject(path: "/Fixture/App.xcodeproj", scheme: "App"), branch: "main", generation: "fixture")
        var retained = CodeOvernightJob(requestID: "request", invocationID: "fixture", target: target)
        retained.state = .waitingForPhone
        retained.error = CodeOvernightError(.interrupted, stage: "handoff",
            recovery: "The build finished, but the update couldn’t start installing. Reopen Orbit and try the build again.")
        monitor.observe(retained.monitoring())
        XCTAssertEqual(monitor.backgroundMessage, retained.error?.recovery)
        XCTAssertEqual(activity.state?.phase, .running)
    }

    func testActivityAttemptIsScopedToThePairedMac() {
        let activity = BuildActivity()
        var peer = "mac-one"
        let monitor = monitor(activity, peer: { peer })
        monitor.observe(CodeJob(id: "first", title: "Build"))
        peer = "mac-two"
        monitor.activated()
        XCTAssertNil(activity.kept)
        XCTAssertNil(monitor.job)
        monitor.observe(CodeJob(id: "second", title: "Build"))
        XCTAssertEqual(activity.starts, ["first", "second"])
    }
}

@MainActor private final class BuildActivity: CodeBuildActivityReporting {
    typealias State = CodeBuildActivityAttributes.ContentState
    var starts: [String] = []
    var state: State?
    var kept: String?
    var onReport: ((State) -> Void)?
    var delivery: (() async -> Void)?

    func report(_ state: State, jobID: String, title: String, start: Bool) -> Task<Void, Never>? {
        if start { starts.append(jobID) }
        self.state = state
        onReport?(state)
        guard state.phase != .running, let delivery else { return nil }
        return Task { await delivery() }
    }

    func removeActivities(except jobID: String?) {
        kept = jobID
    }
}

@MainActor private final class BuildBackgroundMonitor: CodeBuildBackgroundMonitoring {
    private(set) var isRunning = false
    private(set) var stage = ""
    var onFinish: ((Bool) -> Void)?

    func start(title: String) { isRunning = true }
    func update(stage: String, polled: Bool, finished: Bool) { self.stage = stage }
    func finish(success: Bool, after delivery: Task<Void, Never>?) {
        guard isRunning else { return }
        Task {
            await delivery?.value
            isRunning = false
            onFinish?(success)
        }
    }
}

private final class StatusTask: CodeBuildStatusTask {
    let progress = Progress(totalUnitCount: 1)
    var title = "Reader"
    var subtitle = ""
    var expirationHandler: (() -> Void)?
    var onComplete: (() -> Void)?
    var results: [Bool] = []
    func updateTitle(_ title: String, subtitle: String) {
        self.title = title
        self.subtitle = subtitle
    }
    func setTaskCompleted(success: Bool) { results.append(success); onComplete?() }
}
