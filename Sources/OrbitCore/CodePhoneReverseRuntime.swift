import Foundation

/// The RPC adapter emits this only for lost control connections, never for
/// a rejected proof, a changed pairing or a malformed reply.
public struct CodePollInterrupted: Error, Sendable {
    public init() {}
}

/// Scene-independent, bounded phone-side readiness. Control RPCs carry demands
/// and proofs; each Apple flow opens its own phone-initiated authenticated stream.
public actor CodePhoneReverseRuntime {
    private let client: CodeClient
    private let identity: CodeInstallEndpointIdentity
    private let account: String
    private let mac: String
    private let generation: String
    private let provider: CodeInstallProvider
    private let signedBuild: Bool?
    private let dial: @Sendable () async throws -> any CodeInstallStream
    private let available: @Sendable () async throws -> Void
    public typealias OpenEndpoint = @Sendable (CodeAppleStreamService, UInt16) async throws -> any CodeDeviceFlowSocket
    private let prepareEndpoint: @Sendable () async throws -> OpenEndpoint
    private let record: @Sendable (String, Error?) -> Void
    private var readiness: CodeReverseReadiness?
    private var expiry: Task<Void, Never>?
    private var poller: Task<Void, Never>?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var streams: [String: any CodeInstallStream] = [:]
    private var stopped = false
    public init(client: CodeClient, identity: CodeInstallEndpointIdentity, accountPeerID: String, macPeerID: String,
                generation: String, provider: CodeInstallProvider, signedBuild: Bool? = nil,
                dial: @escaping @Sendable () async throws -> any CodeInstallStream,
                available: @escaping @Sendable () async throws -> Void,
                prepareEndpoint: @escaping @Sendable () async throws -> OpenEndpoint,
                record: @escaping @Sendable (String, Error?) -> Void = { _, _ in }) {
        self.client = client; self.identity = identity; account = accountPeerID; mac = macPeerID
        self.generation = generation; self.provider = provider; self.signedBuild = signedBuild; self.dial = dial; self.available = available; self.prepareEndpoint = prepareEndpoint; self.record = record
    }
    public var isActive: Bool { readiness != nil && !stopped }
    @discardableResult public func start() async throws -> Bool {
        guard !stopped, readiness == nil else { throw CodeFailure("Phone readiness already started or ended.") }
        try await available()
        guard let binding = try await client.call(CodeRequest(.endpointStatus)).endpointBindings?.first(where: { $0.publicKey == identity.publicKey }) else { record("notEnrolled", nil); return false }
        let open = try await prepareEndpoint()
        try await available()
        guard !stopped else { throw CancellationError() }
        var control = CodeReverseControl(); control.bindingID = binding.id; control.generation = generation; control.provider = provider; control.signedBuild = signedBuild
        var request = CodeRequest(.endpointReadyBegin); request.reverse = control
        guard let bytes = try await client.call(request).reverseChallenge else { throw CodeFailure("The Mac did not return a readiness challenge.") }
        let challenge = try JSONDecoder().decode(CodeReverseChallenge.self, from: bytes)
        guard challenge.version == 1, challenge.purpose == "readiness", challenge.bindingID == binding.id,
              challenge.accountPeerID == account, challenge.deviceID == binding.deviceID, challenge.generation == generation, challenge.signedBuild == signedBuild else { throw CodeFailure("Phone readiness identity changed.") }
        control.sessionID = challenge.id; control.signature = try identity.sign(challenge: bytes)
        request = CodeRequest(.endpointReadyFinish); request.reverse = control
        guard let value = try await client.call(request).reverseReadiness, value.id == challenge.id,
              value.bindingID == binding.id, value.deviceID == binding.deviceID, value.generation == generation,
              value.provider == provider, value.signedBuild == signedBuild, !stopped else { throw CodeFailure("Phone readiness was not confirmed.") }
        readiness = value; armExpiry(); record("ready", nil)
        poller = Task { await self.poll(value, open: open) }
        return true
    }
    public func stop() {
        guard !stopped else { return }; stopped = true
        expiry?.cancel(); expiry = nil
        poller?.cancel(); poller = nil
        tasks.values.forEach { $0.cancel() }; streams.values.forEach { $0.close() }
        tasks.removeAll(); streams.removeAll()
        if let value = readiness {
            var control = CodeReverseControl(); control.sessionID = value.id; control.token = value.token
            var request = CodeRequest(.endpointStop); request.reverse = control
            let client = client
            Task { _ = try? await client.call(request) }
        }
        readiness = nil; record("stopped", nil)
    }
    private func armExpiry() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(55)) } catch { return }
            await self?.expireIfNeeded()
        }
    }

    private func expireIfNeeded() {
        if !Task.isCancelled { stop() }
    }

    private func poll(_ value: CodeReverseReadiness, open: @escaping OpenEndpoint) async {
        var sequence: UInt64 = 0
        var retrySeconds = 1
        do {
            while !Task.isCancelled && !stopped {
                try await available(); sequence += 1
                var control = CodeReverseControl(); control.sessionID = value.id; control.token = value.token
                control.generation = value.generation; control.sequence = sequence
                var request = CodeRequest(.endpointPoll); request.reverse = control
                request.reverse?.waitForDemand = true
                let demands: [CodeReverseFlowDemand]
                do {
                    guard let flows = try await client.call(request).reverseFlows else { throw CodeFailure("Missing phone readiness reply.") }
                    demands = flows
                } catch is CodePollInterrupted {
                    // The lost request might have advanced the Mac's sequence.
                    // Keep independent streams alive within the original lease.
                    try await Task.sleep(for: .seconds(retrySeconds))
                    retrySeconds = min(8, retrySeconds * 2)
                    continue
                }
                try await available()
                guard !stopped else { return }
                retrySeconds = 1
                armExpiry()
                guard demands.count <= 8 else { throw CodeFailure("Too many Apple service requests.") }
                for demand in demands where tasks[demand.id] == nil && tasks.count < 4 && !stopped {
                    tasks[demand.id] = Task { await self.serve(demand, readiness: value, open: open) }
                }
                // Older Macs return immediately. Avoid a tight loop there too.
                try await Task.sleep(for: demands.isEmpty ? .seconds(2) : .milliseconds(500))
            }
        } catch { record(error is CancellationError ? "cancelled" : "unavailable", error); stop() }
    }
    private func serve(_ demand: CodeReverseFlowDemand, readiness: CodeReverseReadiness, open: @escaping OpenEndpoint) async {
        defer { tasks[demand.id] = nil; streams[demand.id]?.close(); streams[demand.id] = nil }
        do {
            let stream: any CodeInstallStream
            do { stream = try await dial() }
            catch {
                // If the pinned path is gone, renew readiness on a working route.
                stop()
                throw error
            }
            guard !stopped, !Task.isCancelled else { stream.close(); throw CancellationError() }
            streams[demand.id] = stream
            let identity = identity
            try await CodeReversePhoneFlow.serve(demand: demand, readiness: readiness, accountPeerID: account, macPeerID: mac,
                identityKey: identity.publicKey, sign: { try identity.sign(challenge: $0) }, stream: stream, available: available, openEndpoint: open)
            record("flowCompleted", nil)
        } catch { record(error is CancellationError ? "flowCancelled" : "flowUnavailable", error) }
    }
}
