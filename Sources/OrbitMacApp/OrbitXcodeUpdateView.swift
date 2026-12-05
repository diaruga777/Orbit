import SwiftUI
import OrbitCore
import OrbitHost
import OrbitMac

@MainActor final class OrbitXcodeUpdateModel: ObservableObject {
    let installer = OrbitToolInstaller()
    @Published private(set) var status: CodeXcodeUpdate?
    @Published private(set) var busy = false
    @Published private(set) var error: String?

    func refresh(_ host: OrbitHost) async {
        status = await host.xcodeUpdate
    }

    func approve(_ host: OrbitHost) {
        guard !busy, let status else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                var update = try await host.beginXcodeUpdate(status.id)
                await publish(update, to: host)
                await recover(&update, on: host)
            } catch {
                self.error = error.localizedDescription
                await refresh(host)
            }
        }
    }

    func dismissRequest(_ host: OrbitHost) {
        guard !busy, let status, status.phase == .awaitingMac else { return }
        Task {
            await host.cancelXcodeUpdateRequest(status.id)
            await refresh(host)
        }
    }

    private func publish(_ update: CodeXcodeUpdate, to host: OrbitHost) async {
        await host.publishXcodeUpdate(update)
        status = await host.xcodeUpdate
    }

    private func recover(_ update: inout CodeXcodeUpdate, on host: OrbitHost) async {
        do {
            let release = try await OrbitSetup(root: host.root).recommendedXcodeRelease(for: update.issue)
            let version = release.version
            update.version = version
            var app = Self.installedXcode(release)
            var needsSetup = true
            if let app {
                try await Self.verifySignature(app)
                needsSetup = (try? await Self.checkFirstLaunch(app)) == nil
            } else if !OrbitXcodeRecovery.hasInstallSpace() {
                update.phase = .lowStorage; update.message = OrbitXcodeRecovery.storageMessage
                await publish(update, to: host)
                return
            }
            if needsSetup {
                update.message = "Check Orbit on your Mac for sign-in or installation prompts."
                await publish(update, to: host)
                installer.startRecovery(version: version, existingDeveloperDirectory: app.map(Self.developerDirectory))
                while installer.running {
                    if let progress = installer.output.components(separatedBy: .newlines).reversed().compactMap(OrbitXcodeRecovery.installerProgress).first {
                        update.phase = progress.0; update.message = progress.1; update.downloadProgress = progress.2
                        await publish(update, to: host)
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                if installer.cancelled && !installer.succeeded {
                    update.phase = .cancelled; update.message = "Xcode update cancelled on your Mac."
                    await publish(update, to: host)
                    return
                }
                guard installer.succeeded else {
                    if OrbitXcodeRecovery.ranOutOfSpace(installer.output) {
                        update.phase = .lowStorage; update.message = OrbitXcodeRecovery.storageMessage
                        await publish(update, to: host)
                        return
                    }
                    throw CodeFailure("Xcode installation stopped. Check the installer on your Mac or download Xcode from Apple.")
                }
                app = Self.installedXcode(release)
            }
            update.phase = .verifying; update.message = "Checking the new Xcode and iOS tools…"; update.downloadProgress = nil
            await publish(update, to: host)
            guard let app else { throw CodeFailure("Orbit couldn’t find the installed Xcode in Applications.") }
            try await Self.verify(app, for: update.issue)
            CodeXcodeTools.useRecoveredXcode(app)
            update.phase = .ready; update.message = "Orbit is using Xcode \(version). Return to Apps to retry the build."
        } catch {
            update.phase = .failed
            update.message = (error as? CodeFailure)?.localizedDescription ?? "Couldn’t verify Xcode. Open it on your Mac, finish setup and try again."
        }
        update.downloadProgress = nil
        await publish(update, to: host)
    }

    private static func installedXcode(_ release: OrbitSetup.XcodeRelease) -> URL? {
        let folder = URL(fileURLWithPath: "/Applications")
        let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return apps.first { app in
            guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "com.apple.dt.Xcode",
                  let number = CodeXcodeCompatibility.version(in: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String),
                  CodeXcodeCompatibility.compareVersions(number, release.version) == .orderedSame else { return false }
            // An installed beta can share the stable release’s marketing version.
            let versionFile = app.appendingPathComponent("Contents/version.plist")
            guard let build = release.build,
                  let data = try? Data(contentsOf: versionFile),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return false }
            return plist["ProductBuildVersion"] as? String == build
        }
    }

    private static func developerDirectory(_ app: URL) -> String {
        app.appendingPathComponent("Contents/Developer").path
    }
    private static func checkFirstLaunch(_ app: URL) async throws {
        _ = try await OrbitCommand.run("/usr/bin/xcodebuild", ["-checkFirstLaunchStatus"], developerDirectory: developerDirectory(app))
    }
    private static func verifySignature(_ app: URL) async throws {
        do {
            _ = try await OrbitCommand.run("/usr/bin/codesign", ["--verify", "--strict", "-R", #"=anchor apple and identifier "com.apple.dt.Xcode""#, app.path])
        } catch { throw CodeFailure("Xcode’s Apple signature couldn’t be verified. Download a fresh copy from Apple.") }
    }
    private static func verify(_ app: URL, for issue: CodeXcodeCompatibility) async throws {
        try await verifySignature(app)
        // Keep raw diagnostics local to the installer. Publish a short recovery
        // message if the bundle, first launch or iPhone SDK cannot be verified.
        do {
            try await checkFirstLaunch(app)
            let data = try await OrbitCommand.run("/usr/bin/xcrun", ["--sdk", "iphoneos", "--show-sdk-version"], developerDirectory: developerDirectory(app))
            guard let sdk = CodeXcodeCompatibility.version(in: String(decoding: data, as: UTF8.self)),
                  issue.minimumSDK.map({ CodeXcodeCompatibility.compareVersions(sdk, $0) != .orderedAscending }) ?? true else {
                throw CodeFailure("Missing required iPhone SDK.")
            }
        } catch {
            throw CodeFailure("Open the new Xcode and finish its setup, including the iOS components, then try again.")
        }
    }
}

struct OrbitXcodeUpdateView: View {
    @ObservedObject var model: OrbitXcodeUpdateModel
    let host: OrbitHost
    var body: some View {
        if let status = model.status {
            VStack(alignment: .leading, spacing: 8) {
                Label("Xcode Update", systemImage: "hammer").font(.headline)
                if status.phase == .awaitingMac {
                    Text(status.issue.localizedDescription)
                    Text("Install a compatible Xcode alongside your current copy. Complete any sign-in or administrator prompts here on your Mac.")
                    HStack {
                        Button("Install Xcode") { model.approve(host) }.buttonStyle(.borderedProminent)
                        Button("Cancel Request") { model.dismissRequest(host) }
                    }.disabled(model.busy)
                } else {
                    Text(status.message)
                    if !status.phase.isWorking && status.phase != .ready {
                        HStack {
                            Button("Try Again") { model.approve(host) }.disabled(model.busy)
                            Link("Apple Xcode Downloads", destination: URL(string: "https://developer.apple.com/download/all/?q=Xcode")!)
                            if status.phase == .lowStorage {
                                Link("Storage Settings", destination: URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!)
                            }
                        }
                    }
                }
                if let error = model.error { Text(error).foregroundStyle(.red) }
                OrbitXcodeInstallerStatus(installer: model.installer, busy: model.busy)
            }
            .padding().frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct OrbitXcodeInstallerStatus: View {
    @ObservedObject var installer: OrbitToolInstaller
    let busy: Bool
    var body: some View {
        if busy && !installer.running { ProgressView().controlSize(.small) }
        if !installer.output.isEmpty {
            OrbitToolInstallerConsole(installer: installer)
            if installer.running { Button("Cancel", action: installer.cancel) }
        }
    }
}
