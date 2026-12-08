import XCTest
import BasaltBottleKit
import BasaltManagerKit

final class OpenVRAutoSetupTests: XCTestCase {
    private static let vtolVR = "667970"
    private static let electrician = "3256020"

    func testTargetOnlyForACatalogGameThatNeedsSetupWithOneDLL() {
        let one = [URL(fileURLWithPath: "/Users/ada/Game/openvr_api.dll")]
        let two = one + [URL(fileURLWithPath: "/Users/ada/Game/Other/openvr_api.dll")]
        let badges: [OpenVRBadgeState] = [.installed, .needsSetup, .none, .openXR]
        for badge in badges {
            XCTAssertEqual(OpenVRAutoSetup.target(needsOpenVR: true, badge: badge, targets: one),
                           badge == .needsSetup ? one[0] : nil, "\(badge)")
            XCTAssertNil(OpenVRAutoSetup.target(needsOpenVR: false, badge: badge, targets: one), "\(badge)")
            XCTAssertNil(OpenVRAutoSetup.target(needsOpenVR: true, badge: badge, targets: two), "\(badge)")
            XCTAssertNil(OpenVRAutoSetup.target(needsOpenVR: true, badge: badge, targets: []), "\(badge)")
        }
    }

    func testOnlySteamProfilesOfCatalogGamesThatNeedOpenVRQualify() {
        func profile(_ source: LaunchSource, arguments: [String] = [],
                     environment: [String: String] = [:]) -> LaunchProfile {
            LaunchProfile(name: "game", bottleName: "Test", source: source,
                          executable: #"C:\Program Files (x86)\Steam\steam.exe"#,
                          arguments: arguments, environment: environment)
        }
        XCTAssertTrue(OpenVRAutoSetup.catalogGameNeedsOpenVR(profile(.steam, arguments: ["-applaunch", Self.vtolVR])))
        XCTAssertTrue(OpenVRAutoSetup.catalogGameNeedsOpenVR(
            profile(.steam, environment: ["SteamAppId": Self.vtolVR])))
        XCTAssertFalse(OpenVRAutoSetup.catalogGameNeedsOpenVR(
            profile(.steam, arguments: ["-applaunch", Self.electrician])))
        XCTAssertFalse(OpenVRAutoSetup.catalogGameNeedsOpenVR(profile(.steam, arguments: ["-applaunch", "424242"])))
        XCTAssertFalse(OpenVRAutoSetup.catalogGameNeedsOpenVR(profile(.direct, arguments: ["-applaunch", Self.vtolVR])))
        XCTAssertFalse(OpenVRAutoSetup.catalogGameNeedsOpenVR(profile(.steam)))
    }

    func testSetsUpTheBundledBuildForACatalogGameThatNeedsOpenVR() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        let valve = peDLL(marker: 1)
        try valve.write(to: dll)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .needsSetup)

        XCTAssertEqual(try autoSetup(manager), .installed)

        XCTAssertEqual(try Data(contentsOf: dll), try Data(contentsOf: manager.bundledOpenCompositeURL))
        XCTAssertEqual(try Data(contentsOf: dll.appendingPathExtension("basalt-original")), valve)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dll.deletingLastPathComponent().appendingPathComponent("opencomposite.ini").path))
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .installed)
        XCTAssertNil(try autoSetup(manager))
    }

    func testLeavesAGameThatDoesNotNeedOpenVRAlone() throws {
        let (manager, dll) = try fixture(appID: Self.electrician)
        try peDLL(marker: 1).write(to: dll)
        XCTAssertNil(try autoSetup(manager))
        try assertUntouched(dll, manager: manager)
    }

    func testLeavesAGameOutsideTheCatalogAlone() throws {
        let (manager, dll) = try fixture(appID: "424242")
        try peDLL(marker: 1).write(to: dll)
        XCTAssertNil(try autoSetup(manager))
        try assertUntouched(dll, manager: manager)
    }

    func testLeavesAGameThatUsesItsOwnOpenXRAlone() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        let root = dll.deletingLastPathComponent().deletingLastPathComponent()
        try Data().write(to: root.appendingPathComponent("Game.exe"))
        let data = root.appendingPathComponent("Game_Data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("xrsdk-pre-init-library=UnityOpenXR\n".utf8)
            .write(to: data.appendingPathComponent("boot.config"))
        XCTAssertNil(try autoSetup(manager))
        try assertUntouched(dll, manager: manager)
    }

    func testLeavesAGameWithTwoOpenVRDLLsAlone() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        let second = dll.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Other/openvr_api.dll")
        try FileManager.default.createDirectory(at: second.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try peDLL(marker: 1).write(to: dll)
        try peDLL(marker: 2).write(to: second)
        XCTAssertNil(try autoSetup(manager))
        try assertUntouched(dll, manager: manager)
        XCTAssertEqual(try Data(contentsOf: second), peDLL(marker: 2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.appendingPathExtension("basalt-original").path))
    }

    func testLeavesAGameAlreadySetUpAlone() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        let installed = try Data(contentsOf: manager.bundledOpenCompositeURL)
        try installed.write(to: dll)
        XCTAssertNil(try autoSetup(manager))
        XCTAssertEqual(try Data(contentsOf: dll), installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dll.appendingPathExtension("basalt-original").path))
    }

    func testLeavesADLLThatSteamRestoredToTheRepairAtPlay() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        let backup = dll.appendingPathExtension("basalt-original")
        try peDLL(marker: 1).write(to: dll)
        try peDLL(marker: 1).write(to: backup)
        XCTAssertNil(try autoSetup(manager))
        XCTAssertEqual(try Data(contentsOf: dll), peDLL(marker: 1))
    }

    func testLeavesA32BitGameAlone() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(x64: false, marker: 1).write(to: dll)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .needsSetup)
        XCTAssertNil(try autoSetup(manager))
        XCTAssertEqual(try Data(contentsOf: dll), peDLL(x64: false, marker: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dll.appendingPathExtension("basalt-original").path))
    }

    func testSetsUpOpenCompositeAsTheRuntimeWhenTheGameNeedsIt() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        let prefix = URL(fileURLWithPath: try manager.loadBottle("Test").prefixPath)
        try FileManager.default.createDirectory(at: prefix.appendingPathComponent("drive_c/users/steamuser"),
                                                withIntermediateDirectories: true)
        let valve = openVRPE(exported: "VRControlPanel")
        try valve.write(to: dll)
        try openVRPE(imported: "VRControlPanel", additionalImports: ["VR_GetGenericInterface", "VR_InitInternal2"])
            .write(to: dll.deletingLastPathComponent().appendingPathComponent("vr.dll"))
        try (openVRPE(exported: "VR_InitInternal") + Data("OCOVR OpenComposite".utf8))
            .write(to: manager.bundledOpenCompositeURL)

        XCTAssertEqual(try autoSetup(manager), .installedAsRuntime)

        XCTAssertEqual(try manager.loadProfile("game").openCompositeRuntimeArchitecture, .x64)
        XCTAssertEqual(try Data(contentsOf: dll), valve)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .installed)
    }

    func testLeavesAProfileAlreadyInRuntimeModeToTheRepairAtPlay() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        var profile = try manager.loadProfile("game")
        profile.openCompositeRuntimeArchitecture = .x64
        try manager.saveProfile(profile)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .needsSetup)
        XCTAssertNil(try autoSetup(manager))
        try assertUntouched(dll, manager: manager)
    }

    func testLeavesAProfileWithoutAGameFolderAlone() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        var profile = try manager.loadProfile("game")
        profile.gameRoot = nil
        try manager.saveProfile(profile)
        XCTAssertNil(try autoSetup(manager))
        try assertUntouched(dll, manager: manager)
    }

    func testPlayRespectsOpenVRSupportTurnedOffUntilItIsTurnedOnByHand() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        let valve = peDLL(marker: 1)
        try valve.write(to: dll)
        XCTAssertEqual(try autoSetup(manager), .installed)

        try OpenVRAutoSetup.uninstall(profileName: "game", targetDLL: dll, manager: manager)
        XCTAssertEqual(try manager.loadProfile("game").openVRSupportTurnedOff, true)
        XCTAssertEqual(try Data(contentsOf: dll), valve)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .needsSetup)
        XCTAssertNil(try autoSetup(manager))
        XCTAssertEqual(try Data(contentsOf: dll), valve)

        XCTAssertEqual(try OpenVRAutoSetup.install(profileName: "game", targetDLL: dll, manager: manager), dll)
        XCTAssertNil(try manager.loadProfile("game").openVRSupportTurnedOff)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .installed)
    }

    func testAProfileSavedBeforeTheChoiceExistedIsSetUpAsBefore() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        let saved: [String: Any] = [
            "formatVersion": 1, "name": "game", "bottleName": "Test", "source": "steam",
            "executable": #"C:\Program Files (x86)\Steam\steam.exe"#, "arguments": ["-applaunch", Self.vtolVR],
            "environment": [String: String](), "gameRoot": #"C:\Games\Test"#,
        ]
        try JSONSerialization.data(withJSONObject: saved).write(to: manager.paths.profileFile("game"))
        XCTAssertNil(try manager.loadProfile("game").openVRSupportTurnedOff)
        XCTAssertEqual(try autoSetup(manager), .installed)
        XCTAssertFalse(try String(contentsOf: manager.paths.profileFile("game"), encoding: .utf8)
            .contains("openVRSupportTurnedOff"))
    }

    func testAddingACatalogGameThatNeedsOpenVRSetsItUp() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        XCTAssertEqual(OpenVRAutoSetup.afterAdding(try manager.loadProfile("game"), manager: manager),
                       .setUp(.installed))
        XCTAssertEqual(try Data(contentsOf: dll), try Data(contentsOf: manager.bundledOpenCompositeURL))
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .installed)
        XCTAssertEqual(OpenVRAutoSetup.afterAdding(try manager.loadProfile("game"), manager: manager), .nothing)
    }

    func testAddingAGameOutsideTheCatalogOrThroughItsOwnOpenXRDoesNothing() throws {
        for appID in ["424242", Self.electrician] {
            let (manager, dll) = try fixture(appID: appID)
            try peDLL(marker: 1).write(to: dll)
            XCTAssertEqual(OpenVRAutoSetup.afterAdding(try manager.loadProfile("game"), manager: manager), .nothing)
            try assertUntouched(dll, manager: manager)
        }
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        let root = dll.deletingLastPathComponent().deletingLastPathComponent()
        try Data().write(to: root.appendingPathComponent("Game.exe"))
        let data = root.appendingPathComponent("Game_Data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("xrsdk-pre-init-library=UnityOpenXR\n".utf8).write(to: data.appendingPathComponent("boot.config"))
        XCTAssertEqual(OpenVRAutoSetup.afterAdding(try manager.loadProfile("game"), manager: manager), .nothing)
        try assertUntouched(dll, manager: manager)
    }

    func testAFailedSetupWhileAddingKeepsTheProfileAndLeavesItToPlay() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        try FileManager.default.removeItem(at: manager.bundledOpenCompositeURL)
        let profile = try manager.loadProfile("game")
        guard case .failed = OpenVRAutoSetup.afterAdding(profile, manager: manager) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(try manager.loadProfile("game"), profile)
        try assertUntouched(dll, manager: manager)
        XCTAssertEqual(try OpenVRBadgeState.inspect(profileName: "game", manager: manager), .needsSetup)
    }

    func testAddingRespectsOpenVRSupportTurnedOff() throws {
        let (manager, dll) = try fixture(appID: Self.vtolVR)
        try peDLL(marker: 1).write(to: dll)
        var profile = try manager.loadProfile("game")
        profile.openVRSupportTurnedOff = true
        try manager.saveProfile(profile)
        XCTAssertEqual(OpenVRAutoSetup.afterAdding(profile, manager: manager), .nothing)
        try assertUntouched(dll, manager: manager)
    }

    private func autoSetup(_ manager: BottleManager) throws -> OpenVRAutoSetup.Outcome? {
        try OpenVRAutoSetup.run(profileName: "game",
                                badge: try OpenVRBadgeState.inspect(profileName: "game", manager: manager),
                                manager: manager)
    }

    private func openVRPE(imported: String? = nil, exported: String? = nil,
                          additionalImports: [String] = []) -> Data {
        var bytes = Data(repeating: 0, count: 0x600)
        func put(_ offset: Int, _ value: UInt64, _ width: Int = 4) {
            for index in 0..<width {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
            }
        }
        func string(_ offset: Int, _ value: String) {
            bytes.replaceSubrange(offset..<(offset + value.utf8.count), with: value.utf8)
        }
        let optional = 0x58
        let directory = optional + 112
        let section = directory + 16 * 8
        put(0, 0x5a4d, 2)
        put(0x3c, 0x40)
        put(0x40, 0x4550)
        put(0x44, 0x8664, 2)
        put(0x46, 1, 2)
        put(0x54, UInt64(section - optional), 2)
        put(0x56, 0x2000, 2)
        put(optional, 0x20b, 2)
        put(optional + 60, 0x200)
        put(directory - 4, 16)
        put(section + 8, 0x500)
        put(section + 12, 0x1000)
        put(section + 16, 0x400)
        put(section + 20, 0x200)
        put(directory + 8, 0x1000)
        put(directory + 12, 40)
        put(0x200, 0x1100)
        put(0x20c, 0x10a0)
        put(0x210, 0x1100)
        string(0x2a0, "OpenVR_API.DLL")
        put(0x300, (UInt64(1) << 63) | 27, 8)
        if let imported {
            put(0x308, 0x13c0, 8)
            string(0x5c2, imported)
        } else {
            string(0x342, "VRControlPanel")
        }
        for (index, symbol) in additionalImports.enumerated() {
            let name = 0x400 + index * 0x30
            put(0x300 + (index + 2) * 8, UInt64(0x1000 + name - 0x200), 8)
            string(name + 2, symbol)
        }
        if let exported {
            put(directory, 0x1060)
            put(directory + 4, 40)
            put(0x260 + 24, 1)
            put(0x260 + 32, 0x1180)
            put(0x380, 0x11a0)
            string(0x3a0, exported)
        }
        return bytes
    }

    private func assertUntouched(_ dll: URL, manager: BottleManager,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: dll), peDLL(marker: 1), file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dll.appendingPathExtension("basalt-original").path),
                       file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dll.deletingLastPathComponent().appendingPathComponent("opencomposite.ini").path),
            file: file, line: line)
    }

    private func peDLL(x64: Bool = true, marker: UInt8 = 0) -> Data {
        var bytes = [UInt8](repeating: 0, count: 128)
        bytes[0] = 0x4d; bytes[1] = 0x5a; bytes[0x3c] = 64
        bytes[64] = 0x50; bytes[65] = 0x45
        bytes[68] = x64 ? 0x64 : 0x4c; bytes[69] = x64 ? 0x86 : 0x01
        bytes[84] = 2; bytes[87] = 0x20
        bytes[88] = 0x0b; bytes[89] = x64 ? 0x02 : 0x01
        bytes[127] = marker
        return Data(bytes)
    }

    private func fixture(appID: String) throws -> (BottleManager, URL) {
        let repo = try temporaryDirectory()
        let root = repo.appendingPathComponent("data")
        let directory = root.appendingPathComponent("Bottles/Test")
        let prefix = directory.appendingPathComponent("prefix")
        let engineRoot = directory.appendingPathComponent("engine")
        let wine = engineRoot.appendingPathComponent("bin/wine")
        let engine = BottleEngine(id: "fixture", kind: .pinned, wineBinary: wine,
            wineserverBinary: engineRoot.appendingPathComponent("bin/wineserver"),
            root: engineRoot, supportsBasaltDXMT: true)
        let bottle = ManagedBottle(name: "Test", engine: engine, prefix: prefix,
                                   engineRoot: engineRoot, wineBinary: wine)
        let dll = prefix.appendingPathComponent("drive_c/Games/Test/Plugins/openvr_api.dll")
        try FileManager.default.createDirectory(at: dll.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wine.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(bottle).write(to: directory.appendingPathComponent("bottle.json"))
        let manager = BottleManager(root: root, repoRoot: repo)
        try FileManager.default.createDirectory(at: manager.bundledOpenCompositeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try (peDLL(marker: 9) + Data("OCOVR OpenComposite".utf8)).write(to: manager.bundledOpenCompositeURL)
        try manager.saveProfile(LaunchProfile(name: "game", bottleName: "Test", source: .steam,
            executable: #"C:\Program Files (x86)\Steam\steam.exe"#, arguments: ["-applaunch", appID],
            gameRoot: #"C:\Games\Test"#))
        return (manager, dll)
    }
}
