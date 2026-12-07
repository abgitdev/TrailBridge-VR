import Foundation

public enum UnityVRStartup {
    public static func bootConfig(for executable: URL) -> URL {
        let stem = executable.deletingPathExtension().lastPathComponent
        return executable.deletingLastPathComponent().appendingPathComponent("\(stem)_Data/boot.config")
    }

    public static func usesOpenXR(executable: URL, in root: URL,
                                  fileManager: FileManager = .default) -> Bool {
        let config = bootConfig(for: executable)
        guard executable.pathExtension.lowercased() == "exe",
              (try? GameCompatibilityFix.requireNoLinks(
                below: root.standardizedFileURL, upTo: config, fileManager: fileManager)) != nil,
              (try? config.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let file = try? FileHandle(forReadingFrom: config) else { return false }
        defer { try? file.close() }
        let limit = 64 * 1024
        guard let bytes = try? file.read(upToCount: limit + 1), bytes.count <= limit,
              let content = String(data: bytes, encoding: .utf8) else { return false }
        let libraries = content.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2,
                  pair[0].trimmingCharacters(in: .whitespaces) == "xrsdk-pre-init-library"
            else { return nil }
            return pair[1].trimmingCharacters(in: .whitespaces)
        }
        return libraries == ["UnityOpenXR"]
    }
}
