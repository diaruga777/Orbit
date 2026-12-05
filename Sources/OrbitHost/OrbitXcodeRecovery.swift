import Foundation
import OrbitCore

public enum OrbitXcodeRecovery {
    public static let storageMessage = "Your Mac ran out of space. Free up space, then try again."

    public static func ranOutOfSpace(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["no space left on device", "not enough disk space", "not enough free space",
                "insufficient disk space", "disk is full", "enospc",
                "nscocoaerrordomain code=640", "nsposixerrordomain code=28"].contains(where: text.contains)
    }

    /// Publish only fixed labels and a validated percentage. The terminal may
    /// display account prompts and sensitive information even with echo off.
    public static func installerProgress(_ line: String) -> (CodeXcodeUpdate.Phase, String, Double?)? {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = line.firstMatch(of: #/^\([0-9]+\/[0-9]+\) Downloading Xcode [0-9.]+(?:: ([0-9]{1,3})%)?/#) {
            let fraction = match.1.flatMap { Double($0) }.flatMap { $0 <= 100 ? $0 / 100 : nil }
            return (.downloading, "Downloading Xcode…", fraction)
        }
        if line.firstMatch(of: #/^(?:\([0-9]+/[0-9]+\) )?(Unarchiving|Extracting Xcode|Moving Xcode|Checking security assessment|Finishing installation)/#) != nil {
            return (.installing, "Installing Xcode…", nil)
        }
        return nil
    }
}
