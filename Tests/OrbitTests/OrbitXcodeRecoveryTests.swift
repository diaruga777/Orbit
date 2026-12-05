import XCTest
import OrbitCore
@testable import OrbitHost
@testable import OrbitMac

final class OrbitXcodeRecoveryTests: XCTestCase {
    func testSpecificMismatchAndUnrelatedFailures() {
        let device: [String: Any] = ["identifier": "paired", "platform": "com.apple.platform.iphoneos",
            "simulator": false, "operatingSystemVersion": "27.3 (24C5049b)"]
        XCTAssertTrue(CodeDeviceSupport.matchesDevice(device, id: "paired"))
        XCTAssertFalse(CodeDeviceSupport.matchesDevice(device, id: "different"))
        let issue = CodeDeviceSupport.compatibility(device: device,
            commandDiagnostic: "iOS 27.3 is not supported by this version of Xcode.",
            sdk: "27.2", xcodeVersion: "27.2")
        XCTAssertEqual(issue, CodeXcodeCompatibility(iOSVersion: "27.3", xcodeVersion: "27.2"))
        XCTAssertNil(CodeDeviceSupport.compatibility(device: device, commandDiagnostic: "CoreDevice status 4016",
            sdk: "27.2", xcodeVersion: "27.2", allowMajorVersionEvidence: true))
        XCTAssertNil(CodeDeviceSupport.compatibility(device: device, commandDiagnostic: "Developer Mode is disabled",
            sdk: "26.6", xcodeVersion: "26.6"))
        XCTAssertNotNil(CodeDeviceSupport.compatibility(device: device, commandDiagnostic: "CoreDevice status 4016",
            sdk: "26.6", xcodeVersion: "26.6", allowMajorVersionEvidence: true))
        XCTAssertNil(CodeDeviceSupport.compatibility(device: nil,
            commandDiagnostic: "iOS 27.2 is not installed. Install the platform in Xcode Settings.",
            sdk: "26.6", xcodeVersion: "26.6", allowMajorVersionEvidence: true))
    }

    func testStableReleaseMustSupportBothMacAndPhone() throws {
        let data = Data("""
        [
          {"requires":"15.6","version":{"number":"26.2","release":{"release":true}},"sdks":{"iOS":[{"number":"26.2"}]}},
          {"requires":"15.6","version":{"number":"26.3.0","release":{"release":true}},"sdks":{"iOS":[{"number":"26.3"}]}},
          {"requires":"26.0","version":{"number":"26.4","release":{"release":true}},"sdks":{"iOS":[{"number":"26.4"}]}},
          {"requires":"15.6","version":{"number":"26.5","release":{"beta":2}},"sdks":{"iOS":[{"number":"26.5"}]}}
        ]
        """.utf8)
        XCTAssertEqual(try OrbitSetup.recommendedXcode(in: data, macOSVersion: "15.6",
            for: CodeXcodeCompatibility(iOSVersion: "26.3.1", xcodeVersion: "26.2")), "26.3.0")
        XCTAssertThrowsError(try OrbitSetup.recommendedXcode(in: data, macOSVersion: "15.6",
            for: CodeXcodeCompatibility(iOSVersion: "26.4", xcodeVersion: "26.3")))
        XCTAssertEqual(CodeXcodeCompatibility.compareVersions("26.3", "26.3.0"), .orderedSame)
    }

    func testInstallerProgressPublishesNoPromptTextAndRecognizesDiskFull() {
        XCTAssertNil(OrbitXcodeRecovery.installerProgress("Apple Account: fixture@example.test"))
        let progress = OrbitXcodeRecovery.installerProgress("(1/6) Downloading Xcode 26.5: 42%")
        XCTAssertEqual(progress?.0, .downloading)
        XCTAssertEqual(progress?.2, 0.42)
        XCTAssertEqual(OrbitXcodeRecovery.installerProgress("Unarchiving Xcode (This can take a while)")?.0, .installing)
        XCTAssertTrue(OrbitXcodeRecovery.ranOutOfSpace("xip: error: No space left on device"))
        XCTAssertFalse(OrbitXcodeRecovery.ranOutOfSpace("Apple Account authentication failed"))
    }

    func testPairedPhoneCanRequestButOnlyMacCanStartAndReportProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CodeOvernightStore(root: directory.appendingPathComponent("Builds/Overnight"))
        let project = CodeProject(path: "/unused/Fixture.xcodeproj", scheme: "Fixture")
        var target = OrbitTarget(name: "Fixture", project: project, deviceID: "phone")
        let binding = CodeOvernightTarget(peerID: "orbit-mac", deviceID: target.deviceID, project: project, branch: "main", generation: target.id)
        let issue = CodeXcodeCompatibility(iOSVersion: "27.3", xcodeVersion: "27.2")
        var job = CodeOvernightJob(requestID: "request", invocationID: "invocation", target: binding)
        job.state = .failed
        job.error = CodeOvernightError(.transport, stage: "identity", recovery: issue.localizedDescription)
        job.error?.xcodeCompatibility = issue
        try store.save(job)
        target.jobID = job.id; target.lastJobID = job.id; target.jobKind = "retained"
        try JSONEncoder().encode([target]).write(to: directory.appendingPathComponent("targets.json"))
        var config = OrbitConfiguration(); config.trustedPeers = ["paired"]
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("config.json"))
        let host = try OrbitHost(root: directory)
        await host.tick()

        func rpc(_ method: String, peer: String = "paired") async throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: ["method": method, "params": ["id": target.id]])
            let reply = await host.handle(request, peer: peer)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        }
        let rejected = try await rpc("xcode_update_request", peer: "unpaired")
        XCTAssertNotNil(rejected["error"])
        let reply = try await rpc("xcode_update_request")
        let awaiting = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(awaiting["phase"] as? String, "awaitingMac")
        let denied = try await rpc("xcode_update_start")
        XCTAssertNotNil(denied["error"])
        let id = try XCTUnwrap(awaiting["id"] as? String)
        var update = try await host.beginXcodeUpdate(id)
        let duringUpdate = try await rpc("build")
        XCTAssertNotNil(duringUpdate["error"])
        update.phase = .lowStorage; update.message = OrbitXcodeRecovery.storageMessage
        await host.publishXcodeUpdate(update)
        let status = try await rpc("xcode_update_status")["result"] as? [String: Any]
        XCTAssertEqual(status?["phase"] as? String, "lowStorage")
        XCTAssertEqual(status?["message"] as? String, OrbitXcodeRecovery.storageMessage)
    }
}
