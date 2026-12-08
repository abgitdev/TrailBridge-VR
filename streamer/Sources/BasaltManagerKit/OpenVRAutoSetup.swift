import Foundation
import BasaltBottleKit

public enum OpenVRAutoSetup {
    public enum Outcome: Equatable, Sendable {
        case installed, installedAsRuntime
    }

    public enum Adding: Equatable, Sendable {
        case nothing, setUp(Outcome), failed(String)
    }

    public static func afterAdding(_ profile: LaunchProfile, manager: BottleManager) -> Adding {
        guard catalogGameNeedsOpenVR(profile) else { return .nothing }
        do {
            let badge = try OpenVRBadgeState.inspect(profileName: profile.name, manager: manager)
            return try run(profileName: profile.name, badge: badge, manager: manager).map(Adding.setUp) ?? .nothing
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public static func target(needsOpenVR: Bool, badge: OpenVRBadgeState, targets: [URL]) -> URL? {
        guard needsOpenVR, badge == .needsSetup, targets.count == 1 else { return nil }
        return targets[0]
    }

    public static func catalogGameNeedsOpenVR(_ profile: LaunchProfile) -> Bool {
        guard profile.source == .steam else { return false }
        let appID: String?
        if let index = profile.arguments.firstIndex(of: "-applaunch"),
           profile.arguments.indices.contains(index + 1) {
            appID = profile.arguments[index + 1]
        } else {
            appID = profile.environment["SteamAppId"] ?? profile.environment["SteamGameId"]
        }
        guard let appID else { return false }
        return SteamCatalogGame.verified.contains { $0.appID == appID && $0.needsOpenVR }
    }

    public static func run(profileName: String, badge: OpenVRBadgeState, manager: BottleManager,
                           fileManager: FileManager = .default) throws -> Outcome? {
        guard badge == .needsSetup else { return nil }
        let profile = try manager.loadProfile(profileName)
        guard catalogGameNeedsOpenVR(profile), profile.openCompositeRuntimeArchitecture == nil,
              profile.openVRSupportTurnedOff != true,
              let dll = target(needsOpenVR: true, badge: badge,
                               targets: try manager.openVRTargets(profileName: profileName)),
              !fileManager.fileExists(atPath: dll.appendingPathExtension("basalt-original").path),
              (try? OpenCompositeArchitecture.dllArchitecture(in: Data(contentsOf: dll))) == .x64
        else { return nil }
        let installed = try manager.installOpenComposite(profileName: profileName, targetDLL: dll)
        return installed.standardizedFileURL == dll.standardizedFileURL ? .installed : .installedAsRuntime
    }

    public static func install(profileName: String, targetDLL: URL, manager: BottleManager) throws -> URL {
        let installed = try manager.installOpenComposite(profileName: profileName, targetDLL: targetDLL)
        var profile = try manager.loadProfile(profileName)
        if profile.openVRSupportTurnedOff != nil {
            profile.openVRSupportTurnedOff = nil
            try manager.saveProfile(profile)
        }
        return installed
    }

    public static func uninstall(profileName: String, targetDLL: URL?, manager: BottleManager) throws {
        try manager.uninstallOpenComposite(profileName: profileName, targetDLL: targetDLL)
        var profile = try manager.loadProfile(profileName)
        profile.openVRSupportTurnedOff = true
        try manager.saveProfile(profile)
    }
}
