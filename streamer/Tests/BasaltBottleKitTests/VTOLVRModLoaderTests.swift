import XCTest
@testable import BasaltBottleKit

final class VTOLVRModLoaderTests: XCTestCase {
    private let gameFiles = ["VTOLVR.exe", "VTOLVR_Data/", "UnityCrashHandler64.exe"]
    private let loaderFiles = ["Managed/Mod Loader.dll", "Managed/0Harmony.dll", "Manager/Mod Manager.exe"]
    private let proxy = Data("doorstop-winhttp".utf8)
    private let loaderRoot = #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR Mod Loader"#
    private let gameFolder = #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR"#

    func testTheModLoaderInTheGamesSteamLibraryOffersBothActions() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let executable = game.appendingPathComponent("VTOLVR.exe")
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Offer())

        let loader = try installModLoader(in: steam, files: ["Managed/Mod Loader.dll"])
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix),
                       VTOLVRModLoader.Offer(playWithMods: true, modManager: false))

        try SteamPrefix.create(["Manager/Mod Manager.exe"], in: loader)
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: game.appendingPathComponent("vtolvr.EXE"), prefix: steam.prefix),
                       VTOLVRModLoader.Offer(playWithMods: true, modManager: true))
        XCTAssertEqual(VTOLVRModLoader.offer(
            forGame: game.appendingPathComponent("UnityCrashHandler64.exe"), prefix: steam.prefix),
            VTOLVRModLoader.Offer())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: game.path)
            .allSatisfy { !["winhttp.dll", "doorstop_config.ini", "modloaderpath.txt"].contains($0) },
            "finding the Mod Loader writes nothing")
    }

    func testAnUnfinishedOrIncompleteModLoaderOffersNothing() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let executable = game.appendingPathComponent("VTOLVR.exe")

        let loader = try installModLoader(in: steam, stateFlags: "1026")
        XCTAssertFalse(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix).playWithMods,
                       "an update in progress")
        _ = try installModLoader(in: steam, stateFlags: "6")
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Offer(),
                       "an update required")

        _ = try installModLoader(in: steam)
        try FileManager.default.removeItem(at: loader.appendingPathComponent("Managed/Mod Loader.dll"))
        XCTAssertFalse(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix).playWithMods,
                       "no Mod Loader.dll")

        try SteamPrefix.create(["Managed/Mod Loader.dll"], in: loader)
        try FileManager.default.removeItem(at: loader.appendingPathComponent("winhttp.dll"))
        XCTAssertFalse(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix).playWithMods,
                       "no Doorstop to copy")
    }

    func testTheModLoaderMustShareTheGamesSteamLibrary() throws {
        let steam = try SteamPrefix(test: self)
        let other = steam.prefix.appendingPathComponent("drive_c/SteamLibrary", isDirectory: true)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles, library: other)
        _ = try installModLoader(in: steam)

        XCTAssertEqual(VTOLVRModLoader.offer(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix),
                       VTOLVRModLoader.Offer())
        XCTAssertThrowsError(try VTOLVRModLoader.prepare(
            forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)) {
            XCTAssertEqual($0 as? VTOLVRModLoader.SetupError, .notInstalled)
        }
    }

    func testPlayWithModsWritesWhatTheModManagerWrites() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)

        let setup = try VTOLVRModLoader.prepare(
            forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(setup.written, ["doorstop_config.ini", "winhttp.dll", "modloaderpath.txt", "vtolvrpath.txt"])
        XCTAssertNil(setup.gamePathFailure)
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("winhttp.dll")), proxy)
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("doorstop_config.ini")),
                       Data(expectedConfig(managed: loaderRoot + #"\Managed"#).utf8))
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("modloaderpath.txt"), encoding: .utf8),
                       loaderRoot)
        XCTAssertEqual(try String(contentsOf: loader.appendingPathComponent("vtolvrpath.txt"), encoding: .utf8),
                       gameFolder)
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix),
                       VTOLVRModLoader.Offer(playWithMods: true, modManager: true))
    }

    func testASecondPlayWithModsRewritesNothing() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let executable = game.appendingPathComponent("VTOLVR.exe")
        _ = try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix)
        let files = ["winhttp.dll", "doorstop_config.ini", "modloaderpath.txt"].map(game.appendingPathComponent)
            + [loader.appendingPathComponent("vtolvrpath.txt")]
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        for file in files {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }

        XCTAssertEqual(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Setup())

        for file in files {
            let date = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
            XCTAssertEqual(date, old, file.lastPathComponent)
        }
    }

    func testTheModLoadersOwnFilesAreRefreshedWhenTheyDiffer() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        _ = try installModLoader(in: steam)
        try Data("old".utf8).write(to: game.appendingPathComponent("winhttp.dll"))
        try Data(expectedConfig(managed: #"C:\Games\VTOL VR\@Mod Loader\Managed"#)
            .replacingOccurrences(of: "enabled=false", with: "enabled=true").utf8)
            .write(to: game.appendingPathComponent("Doorstop_Config.ini"))

        let written = try VTOLVRModLoader.prepare(
            forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix).written

        XCTAssertEqual(written, ["Doorstop_Config.ini", "winhttp.dll", "modloaderpath.txt", "vtolvrpath.txt"])
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("winhttp.dll")), proxy)
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("Doorstop_Config.ini")),
                       Data(expectedConfig(managed: loaderRoot + #"\Managed"#).utf8))
    }

    func testAFailurePartWayLeavesTheConfigFirstAndTheNextRunRecovers() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles + ["winhttp.dll/blocker"])
        let loader = try installModLoader(in: steam)
        let executable = game.appendingPathComponent("VTOLVR.exe")

        XCTAssertThrowsError(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix)) {
            XCTAssertEqual(failedFile($0), "winhttp.dll")
        }
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("doorstop_config.ini")),
                       Data(expectedConfig(managed: loaderRoot + #"\Managed"#).utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("modloaderpath.txt").path))

        try FileManager.default.removeItem(at: game.appendingPathComponent("winhttp.dll"))
        try Data("older-winhttp".utf8).write(to: game.appendingPathComponent("winhttp.dll"))
        let updated = Data("updated-winhttp".utf8)
        try updated.write(to: loader.appendingPathComponent("winhttp.dll"))

        let setup = try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix)

        XCTAssertEqual(setup.written, ["winhttp.dll", "modloaderpath.txt", "vtolvrpath.txt"])
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("winhttp.dll")), updated)
    }

    func testTheModManagersPathFileStopsOnlyTheModManager() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        try SteamPrefix.create(["vtolvrpath.txt/blocker"], in: loader)
        let executable = game.appendingPathComponent("VTOLVR.exe")

        let setup = try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix)

        XCTAssertEqual(setup.written, ["doorstop_config.ini", "winhttp.dll", "modloaderpath.txt"])
        XCTAssertEqual(setup.gamePathFailure.flatMap { failedFile($0) }, "vtolvrpath.txt")
        XCTAssertThrowsError(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix, forModManager: true)) {
            XCTAssertEqual(failedFile($0), "vtolvrpath.txt")
        }
    }

    func testALibraryOutsideDriveCWritesItsZPathIntoEveryFile() throws {
        let steam = try SteamPrefix(test: self)
        let library = steam.root.appendingPathComponent("External Library", isDirectory: true)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles, library: library)
        let loader = try installModLoader(in: steam, library: library)
        let windows = { (url: URL) in "Z:" + url.standardizedFileURL.path.replacingOccurrences(of: "/", with: #"\"#) }
        let root = windows(loader)
        XCTAssertTrue(root.hasPrefix(#"Z:\"#) && root.hasSuffix(#"\External Library\steamapps\common\VTOL VR Mod Loader"#))

        _ = try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("doorstop_config.ini")),
                       Data(expectedConfig(managed: root + #"\Managed"#).utf8))
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("modloaderpath.txt"), encoding: .utf8), root)
        XCTAssertEqual(try String(contentsOf: loader.appendingPathComponent("vtolvrpath.txt"), encoding: .utf8),
                       windows(game))
    }

    func testALinkedFileInTheGameFolderIsReplacedNotWrittenThrough() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        _ = try installModLoader(in: steam)
        try Data(expectedConfig(managed: loaderRoot + #"\Managed"#).utf8)
            .write(to: game.appendingPathComponent("doorstop_config.ini"))
        let outside = steam.root.appendingPathComponent("outside.dll")
        try proxy.write(to: outside)
        let link = game.appendingPathComponent("winhttp.dll")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let setup = try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(setup.written, ["winhttp.dll", "modloaderpath.txt", "vtolvrpath.txt"])
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType,
                       .typeRegular)
        XCTAssertEqual(try Data(contentsOf: link), proxy)
        XCTAssertEqual(try Data(contentsOf: outside), proxy)
        try Data("changed".utf8).write(to: link)
        XCTAssertEqual(try Data(contentsOf: outside), proxy)
    }

    func testPreparingKeepsTheFiveNewestLogsOfEachLogFolder() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let gameLogs = try logs(prefix: "GameLog_", count: 8, in: loader.appendingPathComponent("Logs"))
        let queryLogs = try logs(prefix: "Log_", count: 8, in: loader.appendingPathComponent("SteamQueries/Logs"))
        let managerLogs = try logs(prefix: "Log_", count: 6, in: loader.appendingPathComponent("Manager/Logs"))
        let others = ["Logs/Log_1.txt", "Logs/GameLog_notes.txt", "Logs/GameLog_2.log", "Logs/GameLog_3.txt/",
                      "Logs/keep.txt", "SteamQueries/Logs/GameLog_4.txt", "Manager/Logs/Log_.txt"]
        try SteamPrefix.create(others, in: loader)
        for other in others {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1)],
                ofItemAtPath: loader.appendingPathComponent(other).path)
        }

        let setup = try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(setup.removedLogs, 7)
        XCTAssertEqual(existing(gameLogs), Array(gameLogs.prefix(5)))
        XCTAssertEqual(existing(queryLogs), Array(queryLogs.prefix(5)))
        XCTAssertEqual(existing(managerLogs), Array(managerLogs.prefix(5)))
        XCTAssertTrue(others.allSatisfy { FileManager.default.fileExists(atPath: loader.appendingPathComponent($0).path) })
        XCTAssertEqual(setup.written, ["doorstop_config.ini", "winhttp.dll", "modloaderpath.txt", "vtolvrpath.txt"])
        XCTAssertEqual(try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"),
                                                   prefix: steam.prefix).removedLogs, 0)
    }

    func testLogsOfTheSameAgeKeepTheHigherNumber() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let folder = loader.appendingPathComponent("Logs", isDirectory: true)
        let newer = try logs(prefix: "GameLog_", count: 4, in: folder)
        let same = Date(timeIntervalSince1970: 1_000_000_000)
        let tied = ["GameLog_9.txt", "GameLog_10.txt"].map { folder.appendingPathComponent($0) }
        for file in tied {
            try Data("log".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: same], ofItemAtPath: file.path)
        }

        let setup = try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(setup.removedLogs, 1)
        XCTAssertEqual(existing(newer), newer)
        XCTAssertEqual(existing(tied), [tied[1]])
    }

    func testTrimmingLeavesLinkedLogsAndLinkedFoldersAlone() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let gameLogs = try logs(prefix: "GameLog_", count: 8, in: loader.appendingPathComponent("Logs"))
        let outsideLog = steam.root.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outsideLog)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                              ofItemAtPath: outsideLog.path)
        let linkedLog = loader.appendingPathComponent("Logs/GameLog_1.txt")
        try FileManager.default.createSymbolicLink(at: linkedLog, withDestinationURL: outsideLog)
        let outsideFolder = steam.root.appendingPathComponent("Outside Logs", isDirectory: true)
        let outsideLogs = try logs(prefix: "Log_", count: 8, in: outsideFolder)
        try SteamPrefix.create(["Manager/"], in: loader)
        try FileManager.default.createSymbolicLink(
            at: loader.appendingPathComponent("Manager/Logs"), withDestinationURL: outsideFolder)
        let linkedQueries = steam.root.appendingPathComponent("Linked Queries", isDirectory: true)
        let queryLogs = try logs(prefix: "Log_", count: 8, in: linkedQueries.appendingPathComponent("Logs"))
        try FileManager.default.createSymbolicLink(
            at: loader.appendingPathComponent("SteamQueries"), withDestinationURL: linkedQueries)

        let setup = try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(setup.removedLogs, 3)
        XCTAssertEqual(existing(gameLogs), Array(gameLogs.prefix(5)))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linkedLog.path), outsideLog.path)
        XCTAssertEqual(try Data(contentsOf: outsideLog), Data("outside".utf8))
        XCTAssertEqual(existing(outsideLogs), outsideLogs)
        XCTAssertEqual(existing(queryLogs), queryLogs)
    }

    func testMissingOrEmptyLogFoldersAreFine() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let executable = game.appendingPathComponent("VTOLVR.exe")

        XCTAssertEqual(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix).removedLogs, 0)
        try SteamPrefix.create(["Logs/", "SteamQueries/Logs/"], in: loader)
        try Data().write(to: loader.appendingPathComponent("Manager/Logs"))
        XCTAssertEqual(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Setup())
    }

    func testAFailedTrimLeavesTheLaunchAsItIs() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let folder = loader.appendingPathComponent("Logs", isDirectory: true)
        let gameLogs = try logs(prefix: "GameLog_", count: 8, in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        let setup = try VTOLVRModLoader.prepare(forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)

        XCTAssertEqual(setup, VTOLVRModLoader.Setup(
            written: ["doorstop_config.ini", "winhttp.dll", "modloaderpath.txt", "vtolvrpath.txt"]))
        XCTAssertEqual(existing(gameLogs), gameLogs)
    }

    func testAnotherToolsDoorstopIsLeftAloneAndBlocksTheModdedLaunch() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let executable = game.appendingPathComponent("VTOLVR.exe")
        let foreign = Data("[General]\r\nenabled=true\r\ntarget_assembly=BepInEx\\core\\BepInEx.Preloader.dll\r\n".utf8)
        let foreignProxy = Data("bepinex-winhttp".utf8)
        try foreign.write(to: game.appendingPathComponent("doorstop_config.ini"))
        try foreignProxy.write(to: game.appendingPathComponent("winhttp.dll"))

        XCTAssertTrue(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix).playWithMods)
        XCTAssertThrowsError(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix)) {
            XCTAssertEqual($0 as? VTOLVRModLoader.SetupError, .foreignFile("doorstop_config.ini"))
        }

        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("doorstop_config.ini")), foreign)
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("winhttp.dll")), foreignProxy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("modloaderpath.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: loader.appendingPathComponent("vtolvrpath.txt").path))
    }

    func testAnotherWinhttpWithoutAConfigBlocksTheModdedLaunch() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        _ = try installModLoader(in: steam)
        let other = Data("other-winhttp".utf8)
        try other.write(to: game.appendingPathComponent("winhttp.dll"))

        XCTAssertThrowsError(try VTOLVRModLoader.prepare(
            forGame: game.appendingPathComponent("VTOLVR.exe"), prefix: steam.prefix)) {
            XCTAssertEqual($0 as? VTOLVRModLoader.SetupError, .foreignFile("winhttp.dll"))
        }
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("winhttp.dll")), other)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: game.appendingPathComponent("doorstop_config.ini").path))
    }

    func testRemovingTheModLoaderHidesTheActionAgain() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let manager = try steam.manager(bottleName: "Steam")
        try manager.saveProfile(vtolProfile())
        XCTAssertEqual(manager.vtolVRModOffer(profileName: "vtol"),
                       VTOLVRModLoader.Offer(playWithMods: true, modManager: true))
        _ = try manager.prepareVTOLVRMods(profileName: "vtol")

        try FileManager.default.removeItem(at: loader)
        try FileManager.default.removeItem(
            at: steam.steam.appendingPathComponent("steamapps/appmanifest_3018410.acf"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: game.appendingPathComponent("doorstop_config.ini").path))
        XCTAssertEqual(manager.vtolVRModOffer(profileName: "vtol"), VTOLVRModLoader.Offer())
        XCTAssertThrowsError(try manager.prepareVTOLVRMods(profileName: "vtol")) {
            XCTAssertEqual($0 as? VTOLVRModLoader.SetupError, .notInstalled)
        }
    }

    func testDoorstopFilesTheModManagerSetUpElsewhereStillOfferMods() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(
            appID: "667970", folder: "VTOL VR", files: gameFiles + ["@Mod Loader/Managed/Mod Loader.dll"])
        let executable = game.appendingPathComponent("VTOLVR.exe")
        try Data("old".utf8).write(to: game.appendingPathComponent("winhttp.dll"))
        let config = Data(expectedConfig(managed: gameFolder + #"\@Mod Loader\Managed"#).utf8)
        try config.write(to: game.appendingPathComponent("doorstop_config.ini"))

        XCTAssertEqual(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix),
                       VTOLVRModLoader.Offer(playWithMods: true, modManager: false))
        XCTAssertEqual(try VTOLVRModLoader.prepare(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Setup())
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("doorstop_config.ini")), config)

        try FileManager.default.removeItem(at: game.appendingPathComponent("@Mod Loader"))
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Offer())
        try SteamPrefix.create(["winhttp.dll", "doorstop_config.ini"], in: game)
        XCTAssertEqual(VTOLVRModLoader.offer(forGame: executable, prefix: steam.prefix), VTOLVRModLoader.Offer(),
                       "Doorstop files without the Mod Loader's assembly")
    }

    func testPlainPlayWritesNothing() throws {
        let steam = try SteamPrefix(test: self)
        let game = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        let loader = try installModLoader(in: steam)
        let manager = try steam.manager(bottleName: "Steam")
        try manager.saveProfile(vtolProfile())
        let control = steam.root.appendingPathComponent("control")
        try Data("123 token".utf8).write(to: control)
        let before = try snapshot(game, loader)

        XCTAssertTrue(manager.vtolVRModOffer(profileName: "vtol").playWithMods)
        let plain = try manager.profileLaunchCommand("vtol", controlFile: control)

        XCTAssertEqual(plain.arguments, [#"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR\VTOLVR.exe"#,
                                         "-screen-fullscreen", "0"])
        XCTAssertEqual(plain.environment["WINEDLLOVERRIDES"], "winemenubuilder.exe=d")
        XCTAssertEqual(try snapshot(game, loader), before)
    }

    func testProfilesOfOtherGamesOfferNothing() throws {
        let steam = try SteamPrefix(test: self)
        _ = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        _ = try installModLoader(in: steam)
        let manager = try steam.manager(bottleName: "Steam")
        _ = try steam.install(appID: "1", folder: "GORN 2", files: ["GORN2.exe"])
        try manager.saveProfile(LaunchProfile(
            name: "gorn", bottleName: "Steam", source: .direct,
            executable: #"C:\Program Files (x86)\Steam\steamapps\common\GORN 2\GORN2.exe"#))
        try manager.saveProfile(LaunchProfile(
            name: "vtol-direct", bottleName: "Steam", source: .direct,
            executable: #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR\VTOLVR.exe"#))

        XCTAssertEqual(manager.vtolVRModOffer(profileName: "gorn"), VTOLVRModLoader.Offer())
        XCTAssertEqual(manager.vtolVRModOffer(profileName: "missing"), VTOLVRModLoader.Offer())
        XCTAssertTrue(manager.vtolVRModOffer(profileName: "vtol-direct").playWithMods)
        XCTAssertThrowsError(try manager.prepareVTOLVRMods(profileName: "gorn")) {
            XCTAssertEqual($0 as? VTOLVRModLoader.SetupError, .notInstalled)
        }
    }

    func testModdedLaunchAddsArgumentsAndOverrideForThisLaunchOnly() throws {
        let steam = try SteamPrefix(test: self)
        _ = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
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
        _ = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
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
        let install = try steam.install(appID: "667970", folder: "VTOL VR", files: gameFiles)
        _ = try installModLoader(in: steam)
        let manager = try steam.manager(bottleName: "Steam")
        let executable = #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR\VTOLVR.exe"#
        try manager.saveProfile(LaunchProfile(
            name: "vtol-direct", bottleName: "Steam", source: .direct,
            executable: executable, arguments: ["-screen-fullscreen", "0"],
            workingDirectory: install.path))
        let control = steam.root.appendingPathComponent("control")
        try Data("123 token".utf8).write(to: control)

        XCTAssertTrue(manager.vtolVRModOffer(profileName: "vtol-direct").playWithMods)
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

    private func installModLoader(in steam: SteamPrefix, stateFlags: String = "4",
                                  files: [String]? = nil, library: URL? = nil) throws -> URL {
        let steamApps = (library ?? steam.steam).appendingPathComponent("steamapps", isDirectory: true)
        try Data("""
        "AppState"
        {
        \t"appid"\t\t"3018410"
        \t"name"\t\t"VTOL VR Mod Loader"
        \t"StateFlags"\t\t"\(stateFlags)"
        \t"installdir"\t\t"VTOL VR Mod Loader"
        }

        """.utf8).write(to: steamApps.appendingPathComponent("appmanifest_3018410.acf"))
        let root = steamApps.appendingPathComponent("common/VTOL VR Mod Loader", isDirectory: true)
        try SteamPrefix.create(files ?? loaderFiles, in: root)
        try proxy.write(to: root.appendingPathComponent("winhttp.dll"))
        return root
    }

    private func logs(prefix: String, count: Int, in folder: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let order = [3, 7, 0, 5, 1, 6, 2, 4, 8, 9].filter { $0 < count }
        var files = [URL]()
        for (index, age) in order.enumerated() {
            let file = folder.appendingPathComponent("\(prefix)\(639_000_000 + index * 7).txt")
            try Data("log".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 2_000_000_000 - Double(age) * 3600)],
                ofItemAtPath: file.path)
            files.append(file)
        }
        return files.enumerated().sorted { order[$0.offset] < order[$1.offset] }.map(\.element)
    }

    private func existing(_ files: [URL]) -> [URL] {
        files.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func failedFile(_ error: Error) -> String? {
        guard case .writeFailed(let name, _)? = error as? VTOLVRModLoader.SetupError else { return nil }
        return name
    }

    private func snapshot(_ folders: URL...) throws -> [String: Data] {
        var files = [String: Data]()
        for folder in folders {
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                let url = folder.appendingPathComponent(name)
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue {
                    files[url.path] = try Data(contentsOf: url)
                }
            }
        }
        return files
    }

    private func vtolProfile(environment: [String: String] = [:]) -> LaunchProfile {
        LaunchProfile(
            name: "vtol", bottleName: "Steam", source: .steam,
            executable: #"C:\Program Files (x86)\Steam\steam.exe"#,
            arguments: ["-applaunch", "667970", "-screen-fullscreen", "0"],
            environment: environment,
            gameRoot: #"C:\Program Files (x86)\Steam\steamapps\common\VTOL VR"#)
    }

    private func expectedConfig(managed: String) -> String {
        [
            "# General options for Unity Doorstop",
            "[General]",
            "",
            "# Enable Doorstop?",
            "enabled=false",
            "",
            "# Path to the assembly to load and execute",
            "# NOTE: The entrypoint must be of format `static void Doorstop.Entrypoint.Start()`",
            "target_assembly=" + managed + #"\Mod Loader.dll"#,
            "",
            #"# If true, Unity's output log is redirected to <current folder>\output_log.txt"#,
            "redirect_output_log=false",
            "",
            "# If enabled, DOORSTOP_DISABLE env var value is ignored",
            "# USE THIS ONLY WHEN ASKED TO OR YOU KNOW WHAT THIS MEANS",
            "ignore_disable_switch=false",
            "",
            "",
            "# Options specific to running under Unity Mono runtime",
            "[UnityMono]",
            "",
            "# Overrides default Mono DLL search path",
            "# Sometimes it is needed to instruct Mono to seek its assemblies from a different path",
            "# (e.g. mscorlib is stripped in original game)",
            "# This option causes Mono to seek mscorlib and core libraries from a different folder before Managed",
            "# Original Managed folder is added as a secondary folder in the search path",
            "dll_search_path_override=" + managed,
            "",
            "# If true, Mono debugger server will be enabled",
            "debug_enabled=false",
            "",
            "# When debug_enabled is true, specifies the address to use for the debugger server",
            "debug_address=127.0.0.1:10000",
            "",
            "# If true and debug_enabled is true, Mono debugger server will suspend the game execution until a debugger is attached",
            "debug_suspend=false",
            "",
            "# Options sepcific to running under Il2Cpp runtime",
            "[Il2Cpp]",
            "",
            "# Path to coreclr.dll that contains the CoreCLR runtime",
            "coreclr_path=",
            "",
            "# Path to the directory containing the managed core libraries for CoreCLR (mscorlib, System, etc.)",
            "corlib_dir=",
        ].joined(separator: "\r\n")
    }
}
