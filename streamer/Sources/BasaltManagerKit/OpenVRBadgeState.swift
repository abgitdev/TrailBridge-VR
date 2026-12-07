import Foundation
import BasaltBottleKit

public enum OpenVRBadgeState: Equatable, Sendable {
    case installed, needsSetup, none, openXR

    public static func inspect(profileName: String, manager: BottleManager) throws -> Self {
        let profile = try manager.loadProfile(profileName)
        let usesOpenXR = manager.usesUnityOpenXR(profileName: profileName)
        if profile.openCompositeRuntimeArchitecture != nil {
            do {
                if try manager.isOpenCompositeRuntimeInstalled(profileName: profileName) { return .installed }
                return usesOpenXR ? .openXR : .needsSetup
            } catch where usesOpenXR {
                return .openXR
            }
        }
        // No game folder means no place to look for OpenVR DLLs. Asking the
        // user to set up OpenVR there would be a false prompt.
        guard profile.gameRoot != nil else { return .none }
        if usesOpenXR {
            let targets = (try? manager.openVRTargets(profileName: profileName)) ?? []
            return targets.contains { (try? manager.isOpenComposite(at: $0)) == true } ? .installed : .openXR
        }
        let targets = try manager.openVRTargets(profileName: profileName)
        for target in targets where try manager.isOpenComposite(at: target) { return .installed }
        return targets.isEmpty ? .none : .needsSetup
    }
}

public struct OpenVRStatusChip: Equatable, Sendable {
    public enum Tint: Equatable, Sendable { case green, orange }

    public let text: String
    public let tint: Tint
    public let showsCheckmark: Bool
    public let help: String?

    public static func presentation(for state: OpenVRBadgeState?) -> Self {
        switch state {
        case .installed:
            return Self(text: "READY · OPENVR", tint: .green, showsCheckmark: true,
                        help: "OpenVR support is on (OpenComposite installed)")
        case .needsSetup:
            return Self(text: "SET UP OPENVR", tint: .orange, showsCheckmark: false,
                        help: "This game uses OpenVR. Click to install OpenVR support.")
        case .some(.none), .openXR, nil:
            return Self(text: "READY", tint: .green, showsCheckmark: true, help: nil)
        }
    }
}
