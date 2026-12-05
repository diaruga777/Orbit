import Foundation
import SwiftUI

/// A private, interactive pseudo-terminal for the upstream installer. No terminal
/// transcript or responses are written to setup state, diagnostics or build logs.
@MainActor final class OrbitToolInstaller: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var output = ""
    @Published private(set) var succeeded = false
    @Published var response = ""
    private(set) var cancelled = false
    private var process: Process?
    private var input: Pipe?
    private var responses: [String] = []

    func start(xcodeVersion: String?) {
        if let xcodeVersion {
            guard xcodeVersion.count < 16, xcodeVersion.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else { return }
            start(script: Self.installScript.replacingOccurrences(of: "--latest", with: xcodeVersion))
        } else {
            start(script: Self.installScript.replacingOccurrences(of: "xcodes install --latest --select", with: "print 'Xcode tools changed. Check again and restart setup.'; exit 1"))
        }
    }
    func startRecovery(version: String, existingDeveloperDirectory: String?) {
        start(script: Self.recoveryScript, arguments: [version, existingDeveloperDirectory ?? ""])
    }

    // Internal injection is used only by the synthetic terminal probe.
    func start(script: String, arguments: [String] = []) {
        guard !running else { return }
        output = "Preparing Mac tools…\n"; succeeded = false; cancelled = false; responses = []
        let task = Process(), input = Pipe(), stream = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        task.arguments = ["-q", "/dev/null", "/bin/zsh", "-c", script, "orbit-tool-installer"] + arguments
        task.standardInput = input; task.standardOutput = stream; task.standardError = stream
        // Inherited CI credentials must never reach the interactive installer.
        var environment = ProcessInfo.processInfo.environment
        for key in ["XCODES_PASSWORD", "XCODES_USERNAME", "XCODES_DIRECTORY", "FASTLANE_SESSION",
                    "SUDO_ASKPASS", "CI", "NONINTERACTIVE"] { environment.removeValue(forKey: key) }
        if !arguments.isEmpty { environment.removeValue(forKey: "DEVELOPER_DIR") }
        task.environment = environment
        let (chunks, continuation) = AsyncStream.makeStream(of: Data.self)
        stream.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; continuation.finish() }
            else { continuation.yield(data) }
        }
        do {
            try task.run()
            process = task; self.input = input; running = true
            Task { @MainActor in
                // Drain output before reporting completion so short failures,
                // including disk-full errors, are available to the caller.
                for await chunk in chunks { receive(chunk) }
                while task.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
                succeeded = task.terminationStatus == 0
                output += succeeded ? "\nMac tools installed.\n" : "\nInstallation stopped. You can try again.\n"
                response = ""; responses = []; process = nil; self.input = nil
                running = false
            }
        } catch {
            stream.fileHandleForReading.readabilityHandler = nil; continuation.finish()
            output = "Couldn’t start the installer. " + error.localizedDescription
        }
    }
    private func receive(_ data: Data) {
        var text = String(decoding: data, as: UTF8.self)
        text = text.replacingOccurrences(of: "\u{001B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        var transcript = output + text
        for value in responses where !value.isEmpty { transcript = transcript.replacingOccurrences(of: value, with: "••••") }
        output = String(transcript.suffix(16000))
    }
    func send() {
        guard running, !response.contains("\n"), !response.contains("\r") else { return }
        let value = response; response = ""
        if !value.isEmpty { responses.append(value) }
        // Terminal echo is disabled in the installer before any prompt.
        try? input?.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8))
    }
    func cancel() {
        guard running else { return }
        cancelled = true
        try? input?.fileHandleForWriting.write(contentsOf: Data([3]))
    }

    private static let homebrewSetup = #"""
    prepare_homebrew() {
      if ! command -v brew >/dev/null; then
        print 'Installing Homebrew. Approve its prompts below.'
        installer=$(/usr/bin/mktemp /tmp/orbit-homebrew.XXXXXX)
        trap '/bin/rm -f "$installer"' EXIT
        /usr/bin/curl --fail --location --proto '=https' --tlsv1.2 https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh -o "$installer"
        /bin/bash "$installer"
      fi
    }

    """#

    private static let recoveryScript = homebrewSetup + "\n" + #"""
    set -e -o pipefail
    stty -echo
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    if [[ -n "$2" ]]; then
      print '(2/2) Finishing installation'
      sudo /usr/bin/env "DEVELOPER_DIR=$2" /usr/bin/xcodebuild -runFirstLaunch
    else
      if ! command -v xcodes >/dev/null; then
        prepare_homebrew
        brew install xcodesorg/made/xcodes
      fi
      print 'Reply here if xcodes asks for Apple sign-in or Mac approval.'
      xcodes install "$1" --directory /Applications
    fi
    """#

    static let installScript = homebrewSetup + "\n" + #"""
    set -e -o pipefail
    stty -echo
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    needs_xcode=0
    /usr/bin/xcrun --sdk iphoneos --show-sdk-version 2>/dev/null | /usr/bin/awk -F. 'NR==1 {ok=($1 >= 26)} END {exit !ok}' || needs_xcode=1
    needs_python=0
    /usr/bin/python3 --version >/dev/null 2>&1 || needs_python=1
    if [[ "$needs_xcode" == 1 || "$needs_python" == 1 ]]; then
      prepare_homebrew
      if [[ "$needs_xcode" == 1 ]]; then
        brew install xcodesorg/made/xcodes
        print 'Sign in to Apple below when xcodes asks. Your password stays in your Keychain.'
        xcodes install --latest --select
      fi
      if [[ "$needs_python" == 1 ]]; then
        brew install python
      fi
    fi
    print 'Finishing Xcode setup. macOS may ask for your Mac password.'
    sudo /usr/bin/xcodebuild -runFirstLaunch
    /usr/bin/xcodebuild -downloadPlatform iOS
    /usr/bin/xcodebuild -checkFirstLaunchStatus
    /usr/bin/xcrun --sdk iphoneos --show-sdk-version
    python3 --version
    """#
}
