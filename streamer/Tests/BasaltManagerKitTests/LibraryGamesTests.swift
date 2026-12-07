import BasaltBottleKit
import Foundation
import XCTest
@testable import BasaltManagerKit

final class LibraryGamesTests: XCTestCase {
    func testEachBottleKeepsItsOwnCardForTheSameAppID() {
        let first = steamGame(in: "First")
        let second = steamGame(in: "Second")
        let firstProfile = profile("First profile", in: first.bottleName)
        let secondProfile = LaunchProfile(
            name: "Second profile", bottleName: second.bottleName, source: .steam,
            executable: #"C:\Games\Game.exe"#, environment: ["SteamGameId": second.appID])
        let library = LibraryGames(
            steamGames: [first, second], detectedGames: [detected(firstProfile), detected(secondProfile)],
            profiles: [secondProfile, firstProfile], instances: [])

        XCTAssertEqual(library.steam.map(\.game), [first, second])
        XCTAssertEqual(library.steam.map(\.profiles), [[firstProfile], [secondProfile]])
        XCTAssertTrue(library.standalone.isEmpty)
        XCTAssertEqual(library.count, 2)
    }

    func testMissingSteamInstallDoesNotAbsorbProfileIntoAnotherBottleOrTitle() {
        let installed = steamGame(in: "First", appID: "100")
        let elsewhere = profile("Elsewhere", in: "Second")
        let uninstalled = profile("Uninstalled", in: "First", appID: "200")
        let standalone = [detected(elsewhere), detected(uninstalled)]
        let library = LibraryGames(steamGames: [installed], detectedGames: standalone,
                                   profiles: [elsewhere, uninstalled], instances: [])

        XCTAssertEqual(library.steam.map(\.profiles), [[]])
        XCTAssertEqual(library.standalone, standalone)
        XCTAssertEqual(library.count, 3)
    }

    func testDirectFolderProfileStaysIndependent() {
        let installed = steamGame(in: "First")
        let direct = LaunchProfile(
            name: "Direct", bottleName: installed.bottleName, source: .direct,
            executable: #"C:\Games\Game.exe"#, environment: ["SteamAppId": installed.appID])
        let standalone = detected(direct)
        let library = LibraryGames(steamGames: [installed], detectedGames: [standalone],
                                   profiles: [direct], instances: [])

        XCTAssertEqual(library.steam.map(\.profiles), [[]])
        XCTAssertEqual(library.standalone, [standalone])
        XCTAssertEqual(library.count, 2)
    }

    func testUnprofiledSteamExecutableDiscoveredInsideInstallationKeepsOneCard() {
        let installed = steamGame(in: "First")
        let executable = installed.installDirectory.appendingPathComponent("Beat Saber.exe")
        let detected = DetectedGame(title: installed.name, bottleName: installed.bottleName, source: .steam,
                                    executable: #"C:\Steam\Beat Saber.exe"#, hostExecutable: executable,
                                    profileName: nil)
        let library = LibraryGames(steamGames: [installed], detectedGames: [detected],
                                   profiles: [], instances: [])

        XCTAssertEqual(library.steam.map(\.game), [installed])
        XCTAssertTrue(library.standalone.isEmpty)
        XCTAssertEqual(library.count, 1)
    }

    func testMergedCardKeepsEveryProfileAndIsVisibleWithVROnlyFilter() {
        let installed = steamGame(in: "First")
        let unprofiled = steamGame(in: "Second")
        let first = profile("First profile", in: installed.bottleName)
        let alternate = LaunchProfile(
            name: "Alternate", bottleName: installed.bottleName, source: .steam,
            executable: #"C:\Games\Game.exe"#)
        let library = LibraryGames(
            steamGames: [installed, unprofiled],
            detectedGames: [detected(first), detected(alternate, host: installed.installDirectory.appendingPathComponent("Game.exe"))],
            profiles: [first, alternate], instances: [])

        let visible = library.visibleSteam(showTools: false, vrOnly: true)
        XCTAssertEqual(visible.map(\.game), [installed])
        XCTAssertEqual(visible.map(\.profiles), [[first, alternate]])
        XCTAssertTrue(library.standalone.isEmpty)
        XCTAssertEqual(library.count, 2)
    }

    private func steamGame(in bottleName: String, appID: String = "100") -> SteamGame {
        let prefix = URL(fileURLWithPath: "/Users/ada/Bottles/\(bottleName)/prefix")
        let steam = prefix.appendingPathComponent("drive_c/Steam")
        return SteamGame(
            appID: appID, name: "Game",
            bottle: DiscoveredBottle(name: bottleName, origin: .managed, prefix: prefix),
            installDirectory: steam.appendingPathComponent("steamapps/common/Game"),
            steamExecutable: steam.appendingPathComponent("steam.exe"),
            artwork: nil, sizeOnDisk: 42, lastPlayed: nil)
    }

    private func profile(_ name: String, in bottle: String, appID: String = "100") -> LaunchProfile {
        LaunchProfile(name: name, bottleName: bottle, source: .steam,
                      executable: #"C:\Steam\steam.exe"#, arguments: ["-applaunch", appID])
    }

    private func detected(_ profile: LaunchProfile, host: URL? = nil) -> DetectedGame {
        DetectedGame(title: "Game", bottleName: profile.bottleName, source: profile.source,
                     executable: profile.executable, hostExecutable: host, profileName: profile.name)
    }
}
