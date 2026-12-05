import Foundation
import OrbitCore

extension CodeDeviceSupport {
    /// Match device-support diagnostics only. An unavailable destination, generic
    /// DDI error, or CoreDevice usage assertion alone can also mean a disconnect.
    static func reportsXcodeTooOld(_ output: String) -> Bool {
        output.lowercased().components(separatedBy: .newlines).contains { line in
            let deviceOS = ["ios", "ipados", "operating system", "os version", "device support"].contains(where: line.contains)
            return deviceOS && [
                "not supported by this version of xcode", "not supported by this xcode",
                "not supported by the installed version of xcode",
                "requires a newer version of xcode", "requires a newer xcode", "a newer version of xcode may be required",
                "newer than the maximum", "newer than the version supported by xcode",
                "update xcode to support", "xcode is too old", "xcode does not support this device",
                "xcode does not support this version", "xcode doesn’t support this device"
            ].contains(where: line.contains)
        }
    }

    static func matchesDevice(_ device: [String: Any], id: String) -> Bool {
        device["identifier"] as? String == id &&
            device["platform"] as? String == "com.apple.platform.iphoneos" &&
            device["simulator"] as? Bool == false && device["ignored"] as? Bool != true
    }

    static func compatibility(device: [String: Any]?, commandDiagnostic: String, sdk: String?,
                              xcodeVersion: String?, allowMajorVersionEvidence: Bool = false) -> CodeXcodeCompatibility? {
        let error = device?["error"] as? [String: Any] ?? [:]
        let reasons = ["description", "failureReason", "recoverySuggestion"].compactMap { error[$0] as? String }
        let reportedOS = commandDiagnostic.firstMatch(of: #/\b(?:iOS|iPadOS) ([0-9]{1,3}(?:\.[0-9]{1,3}){1,2})\b/#).map { String($0.1) }
        let iOS = CodeXcodeCompatibility.version(in: device?["operatingSystemVersion"] as? String)
        let osMajor = iOS?.split(separator: ".").first.flatMap { Int($0) }
        let sdkMajor = sdk?.split(separator: ".").first.flatMap { Int($0) }
        let newerMajor = osMajor.flatMap { os in sdkMajor.map { os > $0 } } ?? false
        let deviceSupportError = reasons.contains { reason in
            let text = reason.lowercased()
            return text.contains("developer disk image") || text.contains("device support files")
        }
        guard reportsXcodeTooOld(commandDiagnostic) || reportsXcodeTooOld(reasons.joined(separator: " ")) ||
                (newerMajor && (allowMajorVersionEvidence || deviceSupportError)) else { return nil }
        return CodeXcodeCompatibility(iOSVersion: iOS ?? reportedOS, xcodeVersion: xcodeVersion)
    }

    static func checkCompatibility(deviceID: String, root: URL, process: CodeProcess,
                                   diagnostic: String = "", allowMajorVersionEvidence: Bool = false) async -> CodeXcodeCompatibility? {
        let output = root.appendingPathComponent(UUID().uuidString + ".phone-check")
        defer { try? FileManager.default.removeItem(at: output) }
        let status = try? await process.run("/usr/bin/xcrun", ["xcdevice", "list", "--timeout", "3"],
                                           directory: root.path, log: output, timeout: 15)
        let device: [String: Any]?
        if status == 0, let data = try? Data(contentsOf: output),
           let devices = (try? parseJSONOutput(data)) as? [[String: Any]] {
            device = devices.first { matchesDevice($0, id: deviceID) }
        } else { device = nil }
        let directory = try? CodeXcodeTools.developerDirectory()
        let app = directory.map { URL(fileURLWithPath: $0).deletingLastPathComponent().deletingLastPathComponent() }
        let xcode = CodeXcodeCompatibility.version(in: app.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String })
        // Use the actual installed iPhoneOS SDK version. A newer minor or
        // patch alone does not establish that the device is unsupported.
        var sdk: String?
        if let directory, device?["operatingSystemVersion"] != nil,
           !reportsXcodeTooOld(diagnostic), allowMajorVersionEvidence || device?["error"] != nil {
            let path = URL(fileURLWithPath: directory).appendingPathComponent("Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.plist")
            if let data = try? Data(contentsOf: path),
               let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
                sdk = CodeXcodeCompatibility.version(in: plist["Version"] as? String)
            }
        }
        return compatibility(device: device, commandDiagnostic: diagnostic, sdk: sdk,
                             xcodeVersion: xcode, allowMajorVersionEvidence: allowMajorVersionEvidence)
    }
}
