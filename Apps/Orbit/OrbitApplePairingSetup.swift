#if ORBIT_LOCAL_TUNNEL
import UIKit
import OrbitCore
import OrbitRefresh

@MainActor
final class OrbitApplePairingSetup {
    private var advertisement: NetService?
    private var cancelled = false
    private var work: Task<Void, Never>?
    private weak var controller: UIViewController?
    private weak var alert: UIAlertController?

    init(controller: UIViewController) { self.controller = controller }

    func start(connection: OrbitPhoneConnection) {
        work = Task {
            await run(connection: connection)
            work = nil
        }
    }

    private func run(connection: OrbitPhoneConnection) async {
        let background = UIApplication.shared.beginBackgroundTask(withName: "Pair Apple installation") { [weak self] in
            Task { @MainActor in self?.cancel() }
        }
        defer {
            advertisement?.stop()
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            let binding = try await connection.installBinding()
            try await OrbitLocalTunnel.connect()
            let port = await OrbitLocalTunnel.remotePairingPort()
            try await CodeModernAppleInstall.shared.pair(expectedDevice: binding.deviceID, port: port,
                onReady: { [weak self] identifier, port, records in
                    Task { @MainActor in self?.publish(identifier: identifier, port: port, records: records) }
                }, onPin: { [weak self] pin in
                    Task { @MainActor in
                        guard let self, !self.cancelled else { return }
                        self.alert?.message = "Enter this code in Developer Mode, then return to Orbit.\n\n" + pin
                    }
                })
            if !cancelled { complete(message: "Apple installation is set up.") }
        } catch {
            if !cancelled { complete(message: error.localizedDescription) }
        }
    }

    private func publish(identifier: String, port: UInt16, records: [String: String]) {
        guard !cancelled else { return }
        let service = NetService(domain: "local.", type: "_remotepairing-pairable-host._tcp.", name: identifier, port: Int32(port))
        service.setTXTRecord(NetService.data(fromTXTRecord: records.mapValues { Data($0.utf8) }))
        advertisement = service
        service.publish()
        let progress = UIAlertController(title: "Pair Apple Installation",
            message: "In Settings → Privacy & Security → Developer Mode, select Orbit. Return here for the code when asked.",
            preferredStyle: .alert)
        progress.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.cancel() })
        alert = progress
        controller?.present(progress, animated: true)
    }

    private func complete(message: String) {
        let result = UIAlertController(title: "Apple Installation", message: message, preferredStyle: .alert)
        result.addAction(UIAlertAction(title: "Done", style: .cancel))
        if let alert {
            alert.message = nil
            alert.dismiss(animated: true) { [weak controller] in controller?.present(result, animated: true) }
        } else {
            controller?.present(result, animated: true)
        }
    }

    private func cancel() {
        cancelled = true
        work?.cancel()
        advertisement?.stop()
        alert?.message = nil
        alert?.dismiss(animated: true)
    }
}
#endif
