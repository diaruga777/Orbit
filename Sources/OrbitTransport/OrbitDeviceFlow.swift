import Foundation
import Network
import Darwin
import OrbitCore
import OrbitWire

/// Dedicated authenticated stream adapter. The caller opens a fresh Go/TLS
/// stream (direct or explicit relay); no frames enter a live BEP connection.
public final class OrbitInstallStream: CodeInstallStream, @unchecked Sendable {
    private let stream: any BEPByteStream
    public init(authenticatedStream: any BEPByteStream) { stream = authenticatedStream }
    public func read(exactly count: Int) async throws -> Data {
        guard (0...CodeInstallFrame.maximumPayload).contains(count) else { throw CodeFailure("Device flow read exceeds its limit.") }
        return try await stream.read(exactly: count)
    }
    public func write(_ data: Data) async throws {
        guard data.count <= CodeInstallFrame.maximumPayload + 10 else { throw CodeFailure("Device flow write exceeds its limit.") }
        try await stream.write(data)
    }
    public func close() { stream.close() }
}

/// This registry must be populated from the current phone's observed Apple
/// services after endpoint enrollment. It is not a general host/port dialer.
public struct OrbitLocalAppleService: Sendable {
    public let id: String
    public let numericHost: String
    public let port: UInt16
    public init(id: String, numericHost: String, port: UInt16) {
        self.id = id; self.numericHost = numericHost; self.port = port
    }
}
public actor OrbitLocalAppleServices {
    private var endpoints: [String: OrbitLocalAppleService] = [:]
    public init() {}
    public func replace(verifiedEndpoints: [OrbitLocalAppleService]) throws {
        guard verifiedEndpoints.count <= 16, Set(verifiedEndpoints.map(\.id)).count == verifiedEndpoints.count,
              verifiedEndpoints.allSatisfy({ !$0.id.isEmpty && $0.port > 0 && Self.owns($0.numericHost) }) else { throw CodeFailure("A device service does not belong to this phone.") }
        endpoints = Dictionary(uniqueKeysWithValues: verifiedEndpoints.map { ($0.id, $0) })
    }
    public func clear() { endpoints.removeAll() }
    public func open(_ id: String) async throws -> any CodeDeviceFlowSocket {
        guard let endpoint = endpoints[id], Self.owns(endpoint.numericHost) else { throw CodeFailure("The phone’s development service changed. Reconnect before installing.") }
        return try await OrbitDeviceSocket.connect(host: endpoint.numericHost, port: endpoint.port)
    }
    private static func owns(_ host: String) -> Bool {
        OrbitLocalAppleRoute.addresses().contains { $0.host == host }
    }
}

/// A phone-local route selected before advertising readiness. It is reused for
/// all Apple services in that session. The paired Mac supplies only the typed port.
public struct OrbitLocalAppleRoute: Equatable, Sendable {
    struct Address: Equatable, Sendable {
        let interface: String
        let host: String
        let ipv4: Bool
    }

    let address: Address
    public static func verified() async throws -> Self {
        try await OrbitInstallNetwork.requireWiFi()
        for route in candidates(addresses: addresses()) {
            try Task.checkCancellation()
            if let probe = try? await route.connect(port: 62078, timeout: 2) {
                probe.close()
                return route
            }
        }
        try Task.checkCancellation()
        throw CodeFailure("Orbit can’t reach the Apple install service on this iPhone. Connect it to Xcode by cable or on the same Wi-Fi to finish installing.")
    }

    static func candidates(addresses: [Address]) -> [Self] {
        let wifi = addresses.filter { ["en0", "en1"].contains($0.interface) }
        return (wifi.filter(\.ipv4) + wifi.filter { !$0.ipv4 }).prefix(4).map { Self(address: $0) }
    }

    public func open(_ service: CodeAppleStreamService, port: UInt16) async throws -> any CodeDeviceFlowSocket {
        guard service != .signedBuild, service.permits(port: port) else { throw CodeFailure("Unexpected Apple service port.") }
        return try await connect(port: port, timeout: 4)
    }

    private func connect(port: UInt16, timeout: TimeInterval) async throws -> OrbitDeviceSocket {
        guard Self.addresses().contains(address) else {
            throw CodeFailure("The phone’s Apple install route changed.")
        }
        return try await OrbitDeviceSocket.connect(host: address.host, port: port, timeout: timeout)
    }

    public static func ownsWiFiAddress(_ socketAddress: Data) -> Bool {
        guard (MemoryLayout<sockaddr_in>.size...MemoryLayout<sockaddr_in6>.size).contains(socketAddress.count) else { return false }
        return socketAddress.withUnsafeBytes { bytes in
            var storage = sockaddr_storage()
            withUnsafeMutableBytes(of: &storage) { $0[0..<bytes.count].copyBytes(from: bytes) }
            return withUnsafePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    guard getnameinfo(address, socklen_t(socketAddress.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                        return false
                    }
                    let name = String(cString: host).split(separator: "%").first
                    return candidates(addresses: addresses()).contains { $0.address.host.split(separator: "%").first == name }
                }
            }
        }
    }

    fileprivate static func addresses() -> [Address] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var current = list
        var result: [Address] = []
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard entry.pointee.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.pointee.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &numeric, socklen_t(numeric.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let candidate = Address(interface: String(cString: entry.pointee.ifa_name), host: String(cString: numeric),
                                    ipv4: address.pointee.sa_family == UInt8(AF_INET))
            if !result.contains(candidate) { result.append(candidate) }
        }
        return result
    }
}

private final class OrbitDeviceSocket: CodeDeviceFlowSocket, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "Orbit.Code.DeviceSocket")
    private init(host: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }
    static func connect(host: String, port: UInt16, timeout: TimeInterval = 5) async throws -> OrbitDeviceSocket {
        let socket = OrbitDeviceSocket(host: host, port: port)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let completion = DeviceSocketCompletion()
                socket.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        guard completion.claim() else { return }; socket.connection.stateUpdateHandler = nil
                        continuation.resume()
                    case .failed, .cancelled:
                        guard completion.claim() else { return }; socket.connection.stateUpdateHandler = nil; socket.close()
                        continuation.resume(throwing: CodeFailure("The phone’s development service is unavailable."))
                    default: break
                    }
                }
                socket.connection.start(queue: socket.queue)
                socket.queue.asyncAfter(deadline: .now() + timeout) {
                    guard completion.claim() else { return }; socket.connection.stateUpdateHandler = nil; socket.close()
                    continuation.resume(throwing: CodeFailure("The phone’s development service timed out."))
                }
            }
        } onCancel: { socket.close() }
        try Task.checkCancellation(); return socket
    }
    func read(maximum: Int) async throws -> Data? {
        guard (1...CodeInstallFrame.maximumPayload).contains(maximum) else { throw CodeFailure("Invalid device flow read size.") }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if complete { continuation.resume(returning: nil) }
                else { continuation.resume(throwing: CodeFailure("The phone’s development service stopped responding.")) }
            }
        }
    }
    func write(_ data: Data) async throws {
        guard data.count <= CodeInstallFrame.maximumPayload else { throw CodeFailure("Device flow write exceeds its limit.") }
        try await send(data, complete: false)
    }
    func halfClose() async throws { try await send(nil, complete: true) }
    private func send(_ data: Data?, complete: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: complete ? .finalMessage : .defaultMessage, isComplete: complete, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    func close() { connection.cancel() }
    deinit { connection.cancel() }
}
private final class DeviceSocketCompletion: @unchecked Sendable {
    private let lock = NSLock(); private var completed = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; guard !completed else { return false }; completed = true; return true }
}
