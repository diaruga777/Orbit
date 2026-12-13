import Foundation
import Network
import OrbitWire

/// Only reorder currently advertised candidates. A remembered route cannot
/// introduce an address or pin, or override an explicit transport choice.
public final class OrbitRoutePreference: @unchecked Sendable {
    public typealias Candidate = OrbitConnectionRoutes.Candidate
    private let lock = NSLock()
    private var last: Candidate?
    private let monitor = NWPathMonitor()

    public init() {
        monitor.pathUpdateHandler = { [weak self] _ in
            self?.reset()
            Task { await OrbitDumbpipe.shared.networkChanged() }
        }
        monitor.start(queue: DispatchQueue(label: "orbit.route"))
    }
    deinit { monitor.cancel() }

    public func reset() { lock.withLock { last = nil } }
    public func succeeded(_ candidate: Candidate) { lock.withLock { last = candidate } }
    public func failed(_ candidate: Candidate) {
        lock.withLock { if last == candidate { last = nil } }
    }
    public func ordered(_ routes: [Candidate]) -> [Candidate] {
        Self.order(routes, preferred: lock.withLock { last })
    }

    static func order(_ routes: [Candidate], preferred: Candidate?) -> [Candidate] {
        var result = routes
        if let preferred, let index = result.firstIndex(of: preferred) {
            result.insert(result.remove(at: index), at: 0)
        }
        // Bound the LAN delay before remote routes without losing any fallback.
        var triedLAN = false
        var deferred: [Candidate] = []
        let first = result.filter {
            guard case .tcp = $0.address else { return true }
            if triedLAN { deferred.append($0); return false }
            triedLAN = true
            return true
        }
        return first + deferred
    }
}
