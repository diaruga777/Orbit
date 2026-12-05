import SwiftUI
import OrbitCore

struct OrbitXcodeRecoverySheet: View {
    let issue: CodeXcodeCompatibility
    let exchange: @MainActor (Bool) async throws -> CodeXcodeUpdate?
    @Environment(\.dismiss) private var dismiss
    @State private var update: CodeXcodeUpdate?
    @State private var requestError: String?
    @State private var connectionError: String?
    @State private var requesting = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(issue.localizedDescription, systemImage: "exclamationmark.triangle")
                }
                Section {
                    if let update {
                        if let progress = update.downloadProgress, update.phase == .downloading {
                            ProgressView(value: progress) { Text(update.message) }
                        } else if update.phase.isWorking {
                            ProgressView(update.message)
                        } else {
                            Text(update.message)
                        }
                    } else {
                        Text("Request the update here. On your Mac, approve it in Orbit and complete any sign-in or administrator prompts.")
                    }
                    if let requestError { Text(requestError).foregroundStyle(.red) }
                    if let connectionError { Text(connectionError).foregroundStyle(.secondary) }
                    if update?.phase.isWorking != true && update?.phase != .awaitingMac && update?.phase != .ready {
                        Button(update == nil ? "Request Xcode Update" : "Request Again") { requestUpdate() }
                            .disabled(requesting)
                            .accessibilityIdentifier("OrbitRequestXcodeUpdate")
                    }
                }
            }
            .navigationTitle("Xcode Update Needed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                while !Task.isCancelled {
                    if !requesting { await refresh() }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private func refresh() async {
        do {
            let status = try await exchange(false)
            guard !Task.isCancelled, !requesting else { return }
            update = status; connectionError = nil
        } catch {
            if !Task.isCancelled { connectionError = "Couldn’t check the update. Reconnecting to your Mac…" }
        }
    }

    private func requestUpdate() {
        guard !requesting else { return }
        requesting = true; requestError = nil
        Task {
            defer { requesting = false }
            do { update = try await exchange(true); connectionError = nil }
            catch { requestError = error.localizedDescription }
        }
    }
}
