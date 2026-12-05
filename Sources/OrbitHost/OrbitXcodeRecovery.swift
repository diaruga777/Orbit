import Foundation
import OrbitCore

public enum OrbitXcodeRecovery {
    // The archive and expanded app can coexist while xcodes is unpacking.
    public static let minimumFreeBytes: Int64 = 45_000_000_000
    public static let storageMessage = "Your Mac is low on space. Free at least 45 GB for the download and installation, then try again."

    public static func hasInstallSpace() -> Bool {
        let locations = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser,
                         FileManager.default.temporaryDirectory]
        return locations.allSatisfy { location in
            let available = try? location.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            return available.map { Int64($0) >= minimumFreeBytes } ?? true
        }
    }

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
