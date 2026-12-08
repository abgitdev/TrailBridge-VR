import XCTest
@testable import BasaltBottleKit

final class VTOLVRModLoaderTests: XCTestCase {
    private let gameFiles = ["VTOLVR.exe", "VTOLVR_Data/", "UnityCrashHandler64.exe"]
    private let doorstop = ["winhttp.dll", "doorstop_config.ini"]

    func testDoorstopBesideVTOLVRIsTheModLoader() throws {
        let steam = try SteamPrefix(test: self)
        let plain = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        XCTAssertFalse(VTOLVRModLoader.isInstalled(besideGame: plain.appendingPathComponent("VTOLVR.exe")))

        try SteamPrefix.create(["winhttp.dll"], in: plain)
        XCTAssertFalse(VTOLVRModLoader.isInstalled(besideGame: plain.appendingPathComponent("VTOLVR.exe")),
                       "winhttp.dll alone is not the Mod Loader")

        try SteamPrefix.create(["DOORSTOP_CONFIG.INI"], in: plain)
        XCTAssertTrue(VTOLVRModLoader.isInstalled(besideGame: plain.appendingPathComponent("vtolvr.EXE")))
        XCTAssertFalse(VTOLVRModLoader.isInstalled(
            besideGame: plain.appendingPathComponent("UnityCrashHandler64.exe")))

        let other = try steam.install(appID: "1", folder: "GORN 2", files: ["GORN2.exe"] + doorstop)
        XCTAssertFalse(VTOLVRModLoader.isInstalled(besideGame: other.appendingPathComponent("GORN2.exe")),
                       "another game with Doorstop gets nothing")
    }

    func testProfilesOfferModsOnlyWhenTheModLoaderIsInTheirGameFolder() throws {
        let steam = try SteamPrefix(test: self)
        let install = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let manager = try steam.manager(bottleName: "Steam")
        try manager.saveProfile(vtolProfile())
        try manager.saveProfile(LaunchProfile(
            name: "vtol-direct", bottleName: "Steam", source: .direct,
            executable: #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR\VTOLVR.exe"#))
        XCTAssertFalse(manager.hasVTOLVRModLoader(profileName: "vtol"))
        XCTAssertFalse(manager.hasVTOLVRModLoader(profileName: "vtol-direct"))

        try SteamPrefix.create(doorstop, in: install)
        XCTAssertTrue(manager.hasVTOLVRModLoader(profileName: "vtol"))
        XCTAssertTrue(manager.hasVTOLVRModLoader(profileName: "vtol-direct"))
        XCTAssertFalse(manager.hasVTOLVRModLoader(profileName: "missing"))
    }

    func testModdedLaunchAddsArgumentsAndOverrideForThisLaunchOnly() throws {
        let steam = try SteamPrefix(test: self)
        _ = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles + doorstop)
        let manager = try steam.manager(bottleName: "Steam")
        try manager.saveProfile(vtolProfile(environment: ["WINEDLLOVERRIDES": "d3d11=n"]))
        let saved = try manager.loadProfile("vtol")
        let control = steam.root.appendingPathComponent("control")
        try Data("123 token".utf8).write(to: control)
        let executable = #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR\VTOLVR.exe"#

        let modded = try manager.profileLaunchCommand(
            "vtol", controlFile: control,
            additionalArguments: VTOLVRModLoader.gameArguments,
            additionalDLLOverrides: VTOLVRModLoader.dllOverrides)
        XCTAssertEqual(modded.arguments, [executable, "-screen-fullscreen", "0", "--doorstop-enabled", "true"])
        XCTAssertEqual(modded.environment["WINEDLLOVERRIDES"], "d3d11=n;winhttp=n,b;winemenubuilder.exe=d")
        XCTAssertEqual(modded.environment["SteamAppId"], "667970")
        XCTAssertEqual(modded.environment["DXMT_BASALT_ARRAY_INDEX_FROM_ANY_SHADER"], "1")
        XCTAssertEqual(try manager.loadProfile("vtol"), saved)

        let plain = try manager.profileLaunchCommand("vtol", controlFile: control)
        XCTAssertEqual(plain.arguments, [executable, "-screen-fullscreen", "0"])
        XCTAssertEqual(plain.environment["WINEDLLOVERRIDES"], "d3d11=n;winemenubuilder.exe=d")

        try manager.saveProfile(vtolProfile())
        let bare = try manager.profileLaunchCommand(
            "vtol", controlFile: control, additionalDLLOverrides: VTOLVRModLoader.dllOverrides)
        XCTAssertEqual(bare.environment["WINEDLLOVERRIDES"], "winhttp=n,b;winemenubuilder.exe=d")
    }

    func testTheModLoaderOverrideComesAfterTheProfilesOwnWinhttpEntry() throws {
        let steam = try SteamPrefix(test: self)
        _ = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles + doorstop)
        let manager = try steam.manager(bottleName: "Steam")
        try manager.saveProfile(vtolProfile(environment: ["WINEDLLOVERRIDES": "winhttp=b"]))
        let control = steam.root.appendingPathComponent("control")
        try Data("123 token".utf8).write(to: control)

        let modded = try manager.profileLaunchCommand(
            "vtol", controlFile: control, additionalDLLOverrides: VTOLVRModLoader.dllOverrides)

        XCTAssertEqual(modded.environment["WINEDLLOVERRIDES"], "winhttp=b;winhttp=n,b;winemenubuilder.exe=d")
    }

    func testADirectVTOLVRProfileGetsTheSameAdditions() throws {
        let steam = try SteamPrefix(test: self)
        let install = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles + doorstop)
        let manager = try steam.manager(bottleName: "Steam")
        let executable = #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR\VTOLVR.exe"#
        try manager.saveProfile(LaunchProfile(
            name: "vtol-direct", bottleName: "Steam", source: .direct,
            executable: executable, arguments: ["-screen-fullscreen", "0"],
            workingDirectory: install.path))
        let control = steam.root.appendingPathComponent("control")
        try Data("123 token".utf8).write(to: control)

        XCTAssertTrue(manager.hasVTOLVRModLoader(profileName: "vtol-direct"))
        let modded = try manager.profileLaunchCommand(
            "vtol-direct", controlFile: control,
            additionalArguments: VTOLVRModLoader.gameArguments,
            additionalDLLOverrides: VTOLVRModLoader.dllOverrides)

        XCTAssertNil(modded.steamLaunch)
        XCTAssertEqual(modded.arguments, [executable, "-screen-fullscreen", "0", "--doorstop-enabled", "true"])
        XCTAssertEqual(modded.environment["WINEDLLOVERRIDES"], "winhttp=n,b;winemenubuilder.exe=d")
    }

    func testTheLogNamesWhatTheLaunchAdds() {
        XCTAssertEqual(VTOLVRModLoader.launchAdditions, "--doorstop-enabled true; WINEDLLOVERRIDES winhttp=n,b")
    }

    private func vtolProfile(environment: [String: String] = [:]) -> LaunchProfile {
        LaunchProfile(
            name: "vtol", bottleName: "Steam", source: .steam,
            executable: #"C:\Program Files (x86)\Steam\steam.exe"#,
            arguments: ["-applaunch", "667970", "-screen-fullscreen", "0"],
            environment: environment,
            gameRoot: #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR"#)
    }
}
