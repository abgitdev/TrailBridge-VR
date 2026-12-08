import Foundation

public enum VTOLVRModLoader {
    static let programName = "VTOLVR.exe"
    static let doorstopFiles = ["winhttp.dll", "doorstop_config.ini"]
    public static let gameArguments = ["--doorstop-enabled", "true"]
    public static let dllOverrides = ["winhttp=n,b"]
    public static let launchAdditions = gameArguments.joined(separator: " ")
        + "; WINEDLLOVERRIDES " + dllOverrides.joined(separator: ";")

    public static func isInstalled(besideGame executable: URL, fileManager: FileManager = .default) -> Bool {
        guard executable.lastPathComponent.caseInsensitiveCompare(programName) == .orderedSame,
              let names = try? fileManager.contentsOfDirectory(
                atPath: executable.deletingLastPathComponent().path) else { return false }
        let present = Set(names.map { $0.lowercased() })
        return doorstopFiles.allSatisfy { present.contains($0) }
    }
}
