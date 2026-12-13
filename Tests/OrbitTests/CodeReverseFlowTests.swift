import XCTest
import CryptoKit
import IrohLib
import Darwin
import OrbitRefresh
@testable import OrbitCore
@testable import OrbitMac
@testable import OrbitTransport

final class CodeReverseFlowTests: XCTestCase {
    private func fixture(clock: ReverseClock = ReverseClock()) -> (CodeReverseFlowHub, P256.Signing.PrivateKey, CodeEndpointBinding) {
        let key = P256.Signing.PrivateKey()
        let binding = CodeEndpointBinding(id: UUID().uuidString, accountPeerID: "account", deviceID: "physical-A", publicKey: key.publicKey.x963Representation)
        let hub = CodeReverseFlowHub(lookup: { id, peer in
            guard id == binding.id, peer == binding.accountPeerID else { throw CodeFailure("revoked") }; return binding
        }, uptime: { clock.now })
        return (hub, key, binding)
    }
    private func sign(_ data: Data, key: P256.Signing.PrivateKey) throws -> Data {
        try key.signature(for: Data("orbit-install-endpoint-v1\u{0}".utf8) + data).derRepresentation
    }
    private func ready(_ hub: CodeReverseFlowHub, key: P256.Signing.PrivateKey, binding: CodeEndpointBinding, generation: String = "g", provider: CodeInstallProvider = .local, signedBuild: Bool? = nil) async throws -> CodeReverseReadiness {
        var control = CodeReverseControl(); control.bindingID = binding.id; control.generation = generation; control.provider = provider; control.signedBuild = signedBuild
        let bytes = try await hub.begin(control, peer: "account")
        control.sessionID = try JSONDecoder().decode(CodeReverseChallenge.self, from: bytes).id; control.signature = try sign(bytes, key: key)
        return try await hub.finish(control, peer: "account")
    }
    private func demand(_ hub: CodeReverseFlowHub, ready: CodeReverseReadiness, firstSequence: UInt64 = 1, attempts: UInt64 = 100) async throws -> CodeReverseFlowDemand {
        var control = CodeReverseControl(); control.sessionID = ready.id; control.token = ready.token; control.generation = ready.generation
        for i in firstSequence..<(firstSequence + attempts) {
            control.sequence = i
            if let flow = try await hub.poll(control, peer: "account").first { return flow }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw CodeFailure("No demand")
    }
    func testLateFlowProofRenewsEnrollmentButPollTokenAloneCannot() async throws {
        let clock = ReverseClock()
        let (hub, key, binding) = fixture(clock: clock)
        let value = try await ready(hub, key: key, binding: binding)
        var control = CodeReverseControl()
        control.sessionID = value.id
        control.generation = value.generation
        control.token = value.token
        for instant in stride(from: 50, through: 850, by: 50) {
            clock.now = Double(instant)
            control.sequence += 1
            _ = try await hub.poll(control, peer: "account")
        }
        clock.now = 890
        let pending = Task { try await hub.open(readiness: value, service: .afc, port: 32100) }
        defer { pending.cancel() }
        let flow = try await demand(hub, ready: value, firstSequence: 100)
        let (mac, phone) = ReverseTestStream.pair()
        defer { mac.close(); phone.close() }
        let serving = Task {
            try await CodeReversePhoneFlow.serve(demand: flow, readiness: value, accountPeerID: "account", macPeerID: "mac",
                identityKey: key.publicKey.x963Representation, sign: { try self.sign($0, key: key) }, stream: phone,
                available: {}, openEndpoint: { _, _ in ReverseEchoSocket() })
        }
        defer { serving.cancel() }
        let first = try await CodeInstallFrame.read(from: mac)
        try await hub.accept(JSONDecoder().decode(CodeReverseStreamProof.self, from: first.payload), stream: mac, peer: "account")
        let socket = try await pending.value
        defer { socket.close() }
        clock.now = 915
        let current = try await hub.readiness(deviceID: binding.deviceID)
        XCTAssertEqual(current, value)
        try await socket.write(Data([42]))
        let echoed = try await socket.read(maximum: 1)
        XCTAssertEqual(echoed, Data([42]))
        control.sequence = 1000
        for instant in stride(from: 930, through: 1780, by: 50) {
            clock.now = Double(instant)
            control.sequence += 1
            _ = try await hub.poll(control, peer: "account")
        }
        clock.now = 1791
        do { _ = try await hub.readiness(deviceID: binding.deviceID); XCTFail("Polls extended the hard deadline") }
        catch {}
    }

    func testInterruptedPollKeepsUploadAndReceiptStreamAlive() async throws {
        let (hub, key, binding) = fixture()
        let (mac, phone) = ReverseTestStream.pair()
        defer { mac.close(); phone.close() }
        let duringUpload = expectation(description: "Poll lost during upload")
        let afterHandoff = expectation(description: "Poll lost after handoff")
        let recovered = expectation(description: "Poll recovered")
        let client = CodeClient { bytes in
            let request = try JSONDecoder().decode(CodeRequest.self, from: bytes)
            var response = CodeResponse()
            switch request.operation {
            case .endpointStatus: response.endpointBindings = [binding]
            case .endpointReadyBegin: response.reverseChallenge = try await hub.begin(XCTUnwrap(request.reverse), peer: "account")
            case .endpointReadyFinish: response.reverseReadiness = try await hub.finish(XCTUnwrap(request.reverse), peer: "account")
            case .endpointPoll:
                var control = try XCTUnwrap(request.reverse)
                XCTAssertEqual(control.waitForDemand, true)
                if control.sequence > 1 { control.waitForDemand = false }
                response.reverseFlows = try await hub.poll(control, peer: "account")
                switch control.sequence {
                case 2: duringUpload.fulfill(); throw CodePollInterrupted()
                case 3: afterHandoff.fulfill(); throw CodePollInterrupted()
                case 4: recovered.fulfill()
                default: break
                }
            case .endpointStop: await hub.stop(try XCTUnwrap(request.reverse), peer: "account")
            default: throw CodeFailure("Unexpected control request")
            }
            return try JSONEncoder().encode(response)
        }
        let socket = ReverseEchoSocket()
        let runtime = CodePhoneReverseRuntime(client: client, identity: CodeInstallEndpointIdentity(key: key),
            accountPeerID: "account", macPeerID: "mac", generation: "g", provider: .dumbpipe, signedBuild: true,
            dial: { phone }, available: {}, prepareEndpoint: { { _, _ in socket } })
        _ = try await runtime.start()
        let value = try await hub.readiness(deviceID: binding.deviceID)
        try await Task.sleep(for: .milliseconds(100))
        let pending = Task { try await hub.open(readiness: value, service: .signedBuild, port: 0) }
        defer { pending.cancel() }
        let safety = Task { try await Task.sleep(for: .seconds(8)); mac.close() }
        defer { safety.cancel() }
        let frame = try await CodeInstallFrame.read(from: mac)
        try await hub.accept(JSONDecoder().decode(CodeReverseStreamProof.self, from: frame.payload), stream: mac, peer: "account")
        let stream = try await pending.value
        defer { stream.close() }
        try await stream.write(Data([1]))
        await fulfillment(of: [duringUpload], timeout: 3)
        try await stream.write(Data([2]))
        try await stream.halfClose()
        await fulfillment(of: [afterHandoff, recovered], timeout: 5)
        var receipt = Data()
        while let bytes = try await stream.read(maximum: 20) { receipt.append(bytes) }
        XCTAssertEqual(receipt, Data([1, 2]))
        let active = await runtime.isActive
        XCTAssertTrue(active)
        await runtime.stop()
    }

    func testDumbpipePhysicalKeyProofForwardsOpaqueBytesWithHalfCloseAndRejectsReplay() async throws {
        let (hub, key, binding) = fixture(); let ready = try await ready(hub, key: key, binding: binding, provider: .dumbpipe)
        XCTAssertEqual(ready.provider, .dumbpipe)
        let pending = Task { try await hub.open(readiness: ready, service: .afc, port: 32100) }
        let demand = try await demand(hub, ready: ready)
        let (mac, phone) = ReverseTestStream.pair(); let echo = ReverseEchoSocket()
        let serving = Task {
            try await CodeReversePhoneFlow.serve(demand: demand, readiness: ready, accountPeerID: "account", macPeerID: "mac",
                identityKey: key.publicKey.x963Representation, sign: { try self.sign($0, key: key) }, stream: phone,
                available: {}, openEndpoint: { service, port in XCTAssertEqual(service, .afc); XCTAssertEqual(port, 32100); return echo })
        }
        let first = try await CodeInstallFrame.read(from: mac)
        XCTAssertEqual(first.kind, .reverseProof)
        let proof = try JSONDecoder().decode(CodeReverseStreamProof.self, from: first.payload)
        try await hub.accept(proof, stream: mac, peer: "account")
        let socket = try await pending.value
        let payload = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0) })
        try await socket.write(payload)
        var output = Data()
        while output.count < payload.count { output.append(try await socket.read(maximum: 257) ?? Data()) }
        XCTAssertEqual(output, payload)
        try await socket.halfClose(); let end = try await socket.read(maximum: 10); XCTAssertNil(end)
        try await serving.value; socket.close()
        let replay = ReverseTestStream.pair()
        do { try await hub.accept(proof, stream: replay.0, peer: "account"); XCTFail("replayed physical proof") } catch {}
        replay.0.close(); replay.1.close()
    }
    func testSignedBuildFlowsThroughEnrolledPhoneAndRequiresExactAppleReadback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let artifacts = try CodeArtifactStore(root: root.appendingPathComponent("Artifacts"))
        let artifactID = UUID().uuidString
        let app = try artifacts.appURL(artifactID)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("synthetic app".utf8).write(to: app.appendingPathComponent("fixture"))
        let (digest, size) = try CodeArtifactStore.digest(app)
        let (hub, key, binding) = fixture()
        let project = CodeProject(path: "/fixture/App.xcodeproj", scheme: "Fixture")
        let target = CodeOvernightTarget(peerID: "account", deviceID: binding.deviceID, project: project, branch: "main", generation: "g")
        let artifact = CodeBuildArtifact(id: artifactID, jobID: UUID().uuidString, target: target,
            bundleID: "org.fixture.app", version: "1.0", build: "42", commit: "", digest: digest, signingAuthority: "", byteCount: size)
        let ready = try await ready(hub, key: key, binding: binding, provider: .dumbpipe, signedBuild: true)
        do {
            _ = try await hub.open(readiness: ready, service: .lockdown, port: 62078)
            XCTFail("A signed-build lease cannot open a legacy Apple socket.")
        } catch {}
        let installer = CodePhoneSignedBuildInstaller(hub: hub, artifacts: artifacts.root, exportRoot: root.appendingPathComponent("Export"))
        let options = EndpointOptions(preset: presetMinimal(), alpns: [OrbitDumbpipe.alpn])
        let macEndpoint = try await Endpoint.bind(options: options)
        let phoneEndpoint = try await Endpoint.bind(options: options)
        defer {
            Task { try? await phoneEndpoint.close(); try? await macEndpoint.close() }
        }
        for returnedBuild in ["42", "41"] {
            let recorded = expectation(description: "Recorded route before handoff")
            let pending = Task {
                await installer.install(artifact, readiness: ready, recordRoute: { route in
                    XCTAssertEqual(route.sessionID, ready.id)
                    recorded.fulfill()
                })
            }
            defer { pending.cancel() }
            let flow = try await demand(hub, ready: ready, firstSequence: returnedBuild == "42" ? 1 : 5001, attempts: 5000)
            XCTAssertEqual(flow.service, .signedBuild)
            XCTAssertEqual(flow.port, 0)
            let accepting = Task {
                let candidate = await macEndpoint.acceptNext()
                let inbound = try await XCTUnwrap(candidate).accept().connect()
                let mac = OrbitInstallStream(authenticatedStream: OrbitIrohStream(connection: inbound, stream: try await inbound.acceptBi()))
                let frame = try await CodeInstallFrame.read(from: mac)
                let proof = try JSONDecoder().decode(CodeReverseStreamProof.self, from: frame.payload)
                try await hub.accept(proof, stream: mac, peer: "account")
            }
            defer { accepting.cancel() }
            let outbound = try await phoneEndpoint.connect(addr: macEndpoint.addr(), alpn: OrbitDumbpipe.alpn)
            let phone = OrbitInstallStream(authenticatedStream: OrbitIrohStream(connection: outbound, stream: try await outbound.openBi()))
            defer { phone.close() }
            let serving = Task {
                try await CodeReversePhoneFlow.serve(demand: flow, readiness: ready, accountPeerID: "account", macPeerID: "mac",
                    identityKey: key.publicKey.x963Representation, sign: { try self.sign($0, key: key) }, stream: phone,
                    available: {}, openEndpoint: { _, _ in
                        try CodePhoneSignedBuildSocket(root: root.appendingPathComponent("Receive")) { offer, archive in
                            XCTAssertEqual(offer.artifactID, artifactID)
                            XCTAssertGreaterThan((try? Data(contentsOf: archive).count) ?? 0, Int(size))
                            return CodeSignedBuildReply(.installed, revision: [
                                "CFBundleIdentifier": artifact.bundleID, "CFBundleShortVersionString": artifact.version,
                                "CFBundleVersion": returnedBuild,
                            ])
                        }
                    })
            }
            defer { serving.cancel() }
            try await accepting.value
            let result = await pending.value
            XCTAssertEqual(result.state, returnedBuild == "42" ? .succeeded : .unknownCompletion)
            try await serving.value
            await fulfillment(of: [recorded], timeout: 1)
        }
    }
    func testEndpointOpeningDoesNotShareTheGrantDeadline() async throws {
        let (hub, key, binding) = fixture()
        let ready = try await ready(hub, key: key, binding: binding)
        let pending = Task { try await hub.open(readiness: ready, service: .lockdown, port: 62078) }
        let demand = try await demand(hub, ready: ready)
        let (mac, phone) = ReverseTestStream.pair()
        defer { mac.close(); phone.close(); pending.cancel() }
        let serving = Task {
            try await CodeReversePhoneFlow.serve(demand: demand, readiness: ready, accountPeerID: "account", macPeerID: "mac",
                identityKey: key.publicKey.x963Representation, sign: { try self.sign($0, key: key) }, stream: phone,
                available: {}, openEndpoint: { _, _ in
                    try await Task.sleep(for: .milliseconds(5200))
                    return ReverseEchoSocket()
                })
        }
        defer { serving.cancel() }
        let frame = try await CodeInstallFrame.read(from: mac)
        let proof = try JSONDecoder().decode(CodeReverseStreamProof.self, from: frame.payload)
        try await hub.accept(proof, stream: mac, peer: "account")
        let socket = try await pending.value
        try await socket.halfClose()
        _ = try await socket.read(maximum: 1)
        try await serving.value
        socket.close()
    }

    func testAuthorizedPhoneDoesNotAdvertiseReadinessWhenItsAppleServiceIsUnreachable() async throws {
        let (_, key, binding) = fixture()
        let client = CodeClient { request in
            let operation = try JSONDecoder().decode(CodeRequest.self, from: request).operation
            XCTAssertEqual(operation, .endpointStatus)
            var response = CodeResponse(); response.endpointBindings = [binding]
            return try JSONEncoder().encode(response)
        }
        let runtime = CodePhoneReverseRuntime(client: client, identity: CodeInstallEndpointIdentity(key: key),
            accountPeerID: "account", macPeerID: "mac", generation: "g", provider: .dumbpipe,
            dial: { XCTFail("Readiness must precede a stream"); throw CancellationError() },
            available: {}, prepareEndpoint: { throw CodeFailure("Apple service unavailable") })
        do {
            _ = try await runtime.start()
            XCTFail("The enrolled phone could not reach the Apple service")
        } catch { XCTAssertEqual(error.localizedDescription, "Apple service unavailable") }
        let active = await runtime.isActive
        XCTAssertFalse(active)
    }

    func testLocalAppleRoutesOnlyUseAddressesAssignedToPhoneWiFi() {
        typealias Address = OrbitLocalAppleRoute.Address
        let routes = OrbitLocalAppleRoute.candidates(addresses: [
            Address(interface: "en0", host: "10.7.1.1", ipv4: true),
            Address(interface: "utun0", host: "100.100.1.2", ipv4: true),
            Address(interface: "lo0", host: "127.0.0.1", ipv4: true),
            Address(interface: "utun1", host: "10.7.1.1", ipv4: true),
            Address(interface: "en0", host: "fe80::123%en0", ipv4: false),
        ])
        XCTAssertEqual(routes.map(\.address.interface), ["en0", "en0"])
        XCTAssertEqual(routes.map(\.address.host), ["10.7.1.1", "fe80::123%en0"])
        XCTAssertTrue(OrbitLocalAppleRoute.candidates(addresses: [
            Address(interface: "utun1", host: "10.7.1.1", ipv4: true)
        ]).isEmpty)
    }

    func testDifferentPhoneKeyCannotOpenAppleSocketEvenWithSharedAccount() async throws {
        let (hub, key, binding) = fixture(); let ready = try await ready(hub, key: key, binding: binding)
        let pending = Task { try await hub.open(readiness: ready, service: .installation, port: 32101) }
        let demand = try await demand(hub, ready: ready); let other = P256.Signing.PrivateKey()
        let pair = ReverseTestStream.pair()
        let proof = CodeReverseStreamProof(flowID: demand.id, sessionID: ready.id, signature: try sign(demand.challenge, key: other))
        do { try await hub.accept(proof, stream: pair.0, peer: "account"); XCTFail("accepted another physical key") } catch {}
        do { _ = try await pending.value; XCTFail("opened flow") } catch {}
        pair.0.close(); pair.1.close()
    }
    func testReadinessRejectsWrongAccountSignatureRenewalReplayAndMonotonicExpiry() async throws {
        let clock = ReverseClock(); let (hub, key, binding) = fixture(clock: clock)
        var control = CodeReverseControl(); control.bindingID = binding.id; control.generation = "g"
        do { _ = try await hub.begin(control, peer: "another-account"); XCTFail("wrong account") } catch {}
        let bytes = try await hub.begin(control, peer: "account")
        control.sessionID = try JSONDecoder().decode(CodeReverseChallenge.self, from: bytes).id
        control.signature = try sign(bytes, key: P256.Signing.PrivateKey())
        do { _ = try await hub.finish(control, peer: "account"); XCTFail("wrong key") } catch {}
        clock.now = 31
        control.signature = try sign(bytes, key: key)
        do { _ = try await hub.finish(control, peer: "account"); XCTFail("expired readiness challenge") } catch {}
        let ready = try await ready(hub, key: key, binding: binding)
        control.sessionID = ready.id; control.generation = ready.generation; control.token = ready.token; control.sequence = 1
        _ = try await hub.poll(control, peer: "account")
        do { _ = try await hub.poll(control, peer: "account"); XCTFail("renewal replay") } catch {}
        clock.now = 92
        do { _ = try await hub.readiness(deviceID: binding.deviceID); XCTFail("expired readiness") } catch {}
    }
    func testRevocationCancelsPendingFlowAndOldGenerationCannotReopen() async throws {
        let (hub, key, binding) = fixture(); let old = try await ready(hub, key: key, binding: binding)
        let pending = Task { try await hub.open(readiness: old, service: .lockdown, port: 62078) }
        _ = try await demand(hub, ready: old)
        await hub.revoke(bindingID: binding.id)
        do { _ = try await pending.value; XCTFail("revoked pending flow") } catch {}
        let fresh = try await ready(hub, key: key, binding: binding, generation: "new")
        XCTAssertNotEqual(fresh.id, old.id)
        do { _ = try await hub.open(readiness: old, service: .afc, port: 32100); XCTFail("old generation") } catch {}
        do { _ = try await hub.open(readiness: fresh, service: .lockdown, port: 80); XCTFail("arbitrary port") } catch {}
    }
    private func unix(_ path: String) throws -> CodeUnixStream {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CodeFailure("socket") }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard result == 0 else { Darwin.close(fd); throw CodeFailure("connect") }
        return CodeUnixStream(fd: fd)
    }
    private func brokerRequest(token: String, fullClose: Bool = false) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: ["version": 1, "token": token, "service": "afc", "port": 32100, "fullCloseOnEOF": fullClose])
        var result = Data([76, 67, 65, 49]); let n = UInt32(body.count)
        result.append(contentsOf: [UInt8(n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
        result.append(body); return result
    }
    func testPrivateUnixBrokerConnectsHelperToProvenPhoneAndCleansUp() async throws {
        let (hub, key, binding) = fixture(); let ready = try await ready(hub, key: key, binding: binding)
        let broker = try CodeUnixAppleBroker(hub: hub, readiness: ready)
        defer { broker.close() }
        let socketMode = try FileManager.default.attributesOfItem(atPath: broker.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(socketMode?.intValue, 0o600)
        let helper = try unix(broker.path); defer { helper.close() }
        try await helper.write(brokerRequest(token: broker.token))
        let acknowledged = Task { try await helper.read(exactly: 1) }
        let demand = try await demand(hub, ready: ready)
        let pair = ReverseTestStream.pair()
        let serving = Task {
            try await CodeReversePhoneFlow.serve(demand: demand, readiness: ready, accountPeerID: "account", macPeerID: "mac",
                identityKey: key.publicKey.x963Representation, sign: { try self.sign($0, key: key) }, stream: pair.1,
                available: {}, openEndpoint: { _, _ in ReverseEchoSocket() })
        }
        let frame = try await CodeInstallFrame.read(from: pair.0)
        try await hub.accept(JSONDecoder().decode(CodeReverseStreamProof.self, from: frame.payload), stream: pair.0, peer: "account")
        let ack = try await acknowledged.value; XCTAssertEqual(ack, Data([1]))
        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        try await helper.write(payload); let echoed = try await helper.read(exactly: payload.count); XCTAssertEqual(echoed, payload)
        try await helper.halfClose(); let eof = try await helper.read(maximum: 1); XCTAssertNil(eof)
        try await serving.value
        broker.close(); XCTAssertFalse(FileManager.default.fileExists(atPath: broker.directory.path))
    }
    func testFullHelperExitClosesAFlowWhoseAppleSocketNeverSendsEOF() async throws {
        let (hub, key, binding) = fixture(); let ready = try await ready(hub, key: key, binding: binding)
        let broker = try CodeUnixAppleBroker(hub: hub, readiness: ready); defer { broker.close() }
        let helper = try unix(broker.path); defer { helper.close() }
        try await helper.write(brokerRequest(token: broker.token, fullClose: true))
        let demand = try await demand(hub, ready: ready)
        let pair = ReverseTestStream.pair(); let completed = expectation(description: "full close terminates the phone proxy")
        let serving = Task {
            do {
                try await CodeReversePhoneFlow.serve(demand: demand, readiness: ready, accountPeerID: "account", macPeerID: "mac",
                    identityKey: key.publicKey.x963Representation, sign: { try self.sign($0, key: key) }, stream: pair.1,
                    available: {}, openEndpoint: { _, _ in ReverseNeverEndingSocket() })
            } catch {}
            completed.fulfill()
        }
        let frame = try await CodeInstallFrame.read(from: pair.0)
        try await hub.accept(JSONDecoder().decode(CodeReverseStreamProof.self, from: frame.payload), stream: pair.0, peer: "account")
        _ = try await helper.read(exactly: 1); helper.close()
        await fulfillment(of: [completed], timeout: 2)
        serving.cancel(); broker.close()
    }
    func testPrivateUnixBrokerRejectsWrongTokenWithoutDemandingPhoneFlow() async throws {
        let (hub, key, binding) = fixture(); let ready = try await ready(hub, key: key, binding: binding)
        let broker = try CodeUnixAppleBroker(hub: hub, readiness: ready); defer { broker.close() }
        let helper = try unix(broker.path); defer { helper.close() }
        try await helper.write(brokerRequest(token: String(repeating: "x", count: 64)))
        do { _ = try await helper.read(exactly: 1); XCTFail("accepted invalid private token") } catch {}
        var control = CodeReverseControl(); control.sessionID = ready.id; control.generation = ready.generation; control.token = ready.token; control.sequence = 1
        let flows = try await hub.poll(control, peer: "account"); XCTAssertTrue(flows.isEmpty)
    }
    func testFramedSocketRejectsReplayedRenewalAndExpiresBlockedReads() async throws {
        let pair = ReverseTestStream.pair(); let clock = ReverseClock()
        let socket = CodeReverseFramedSocket(stream: pair.0, uptime: { clock.now }, released: {})
        let renewal = try JSONEncoder().encode(CodeReverseRenewal(sequence: 1))
        try await pair.1.write(CodeInstallFrame(.renew, payload: renewal).encoded())
        try await pair.1.write(CodeInstallFrame(.renew, payload: renewal).encoded())
        do { _ = try await socket.read(maximum: 1); XCTFail("replayed stream renewal") } catch {}
        socket.close()
        let second = ReverseTestStream.pair()
        let expiring = CodeReverseFramedSocket(stream: second.0, uptime: { clock.now }, released: {})
        let blocked = Task { try await expiring.read(maximum: 10) }
        clock.now = 61
        do { _ = try await blocked.value; XCTFail("expired stream") } catch {}
        expiring.close(); second.1.close()
    }
}
private final class ReverseClock: @unchecked Sendable {
    private let lock = NSLock(); private var value: TimeInterval = 0
    var now: TimeInterval { get { lock.lock(); defer { lock.unlock() }; return value } set { lock.lock(); value = newValue; lock.unlock() } }
}
private actor ReverseTestBuffer {
    var data = Data(); var closed = false
    func append(_ bytes: Data) throws { if closed { throw CodeFailure("closed") }; data.append(bytes) }
    func close() { closed = true }
    func read(_ size: Int, partial: Bool = false) async throws -> Data? {
        if size == 0 { return Data() }
        while (partial ? data.isEmpty : data.count < size) && !closed { try await Task.sleep(for: .milliseconds(1)) }
        if data.isEmpty && closed { return nil }
        if !partial && data.count < size { throw CodeFailure("closed") }
        let result = Data(data.prefix(min(size, data.count))); data.removeFirst(result.count); return result
    }
}
private final class ReverseTestStream: CodeInstallStream, @unchecked Sendable {
    let input: ReverseTestBuffer, output: ReverseTestBuffer
    init(_ input: ReverseTestBuffer, _ output: ReverseTestBuffer) { self.input = input; self.output = output }
    static func pair() -> (ReverseTestStream, ReverseTestStream) { let a = ReverseTestBuffer(), b = ReverseTestBuffer(); return (ReverseTestStream(a, b), ReverseTestStream(b, a)) }
    func read(exactly count: Int) async throws -> Data { guard let data = try await input.read(count) else { throw CodeFailure("closed") }; return data }
    func write(_ data: Data) async throws { try await output.append(data) }
    func close() { Task { await input.close(); await output.close() } }
}
private final class ReverseEchoSocket: CodeDeviceFlowSocket, @unchecked Sendable {
    let buffer = ReverseTestBuffer()
    func read(maximum: Int) async throws -> Data? { try await buffer.read(maximum, partial: true) }
    func write(_ data: Data) async throws { try await buffer.append(data) }
    func halfClose() async throws { await buffer.close() }
    func close() { Task { await buffer.close() } }
}

private final class ReverseNeverEndingSocket: CodeDeviceFlowSocket, @unchecked Sendable {
    let buffer = ReverseTestBuffer()
    func read(maximum: Int) async throws -> Data? { try await buffer.read(maximum, partial: true) }
    func write(_ data: Data) async throws {}
    func halfClose() async throws {}
    func close() { Task { await buffer.close() } }
}
