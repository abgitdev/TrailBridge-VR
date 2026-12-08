import Foundation
import BasaltBottleKit

extension VTOLVRModLoader.SetupError {
    public var logLine: String {
        switch self {
        case .notInstalled:
            return L10n.string(.modelVTOLVRModsNotInstalled)
        case .foreignFile(let name):
            return L10n.string(.modelVTOLVRModsForeignFile, name)
        case .writeFailed(let name, let reason):
            return L10n.string(.modelVTOLVRModsWriteFailed, name, reason)
        }
    }
}

extension VTOLVRModLoader.Setup {
    public var logLines: [String] {
        var lines = [String]()
        if !written.isEmpty {
            lines.append(L10n.string(.modelVTOLVRModsPrepared, written.joined(separator: ", ")))
        }
        if case .writeFailed(let name, let reason)? = gamePathFailure {
            lines.append(L10n.string(.modelVTOLVRModsGamePathFailed, name, reason))
        }
        if removedLogs > 0 {
            lines.append(L10n.string(.modelVTOLVRModsLogsRemoved, String(removedLogs)))
        }
        return lines
    }
}
