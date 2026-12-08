import Foundation

public enum RetiredOpenCompositeDownload {
    static let architectures: Set<String> = ["x64", "x86"]
    static let dllName = "openvr_api.dll"
    static let finderFile = ".DS_Store"

    public static func remove(fromDataRoot root: URL, fileManager: FileManager = .default) {
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        guard kind(of: downloads, fileManager) == .typeDirectory else { return }
        let folder = downloads.appendingPathComponent("OpenComposite")
        switch kind(of: folder, fileManager) {
        case .typeSymbolicLink?:
            try? fileManager.removeItem(at: folder)
        case .typeDirectory? where holdsOnlyTheOldDownload(folder, fileManager):
            try? fileManager.removeItem(at: folder)
        default:
            return
        }
    }

    private static func holdsOnlyTheOldDownload(_ folder: URL, _ fileManager: FileManager) -> Bool {
        guard let names = entries(of: folder, fileManager), !names.isEmpty else { return false }
        return names.allSatisfy { name in
            let subfolder = folder.appendingPathComponent(name)
            return architectures.contains(name)
                && kind(of: subfolder, fileManager) == .typeDirectory
                && entries(of: subfolder, fileManager) == [dllName]
                && kind(of: subfolder.appendingPathComponent(dllName), fileManager) == .typeRegular
        }
    }

    private static func entries(of folder: URL, _ fileManager: FileManager) -> [String]? {
        guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return nil }
        var kept = [String]()
        for name in names {
            guard name == finderFile else {
                kept.append(name)
                continue
            }
            guard kind(of: folder.appendingPathComponent(name), fileManager) == .typeRegular else { return nil }
        }
        return kept
    }

    private static func kind(of url: URL, _ fileManager: FileManager) -> FileAttributeType? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }
}
