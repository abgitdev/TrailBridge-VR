import XCTest
import BasaltManagerKit

final class PlayStartTests: XCTestCase {
    private let environments = ["vtol-vr", "gunman-contracts"]

    private func decide(_ session: PlayStart.Session, setup: String? = nil, game: String? = "vtol-vr",
                        busy: Bool = false) -> PlayStart {
        PlayStart.decide(session: session, steamSetupEnvironment: setup, environments: environments,
                         gameEnvironment: game, steamBusy: busy)
    }

    private func window(_ environment: String) -> PlayStart.Session {
        .utility(label: PlayStart.steamWindowLabel(environment: environment))
    }

    func testPlayStartsWhenNothingRuns() {
        XCTAssertEqual(decide(.none), .start)
        XCTAssertEqual(decide(.none, game: nil, busy: true), .start)
    }

    func testPlayClosesAnIdleSteamWindowOfTheGamesOwnEnvironmentFirst() {
        XCTAssertEqual(decide(window("vtol-vr")), .closeSteamFirst)
        XCTAssertEqual(PlayStart.steamWindowEnvironment(session: window("vtol-vr"), steamSetupEnvironment: nil,
                                                        environments: environments), "vtol-vr")
    }

    func testPlayWaitsWhileSteamDownloadsOrUpdatesInThatEnvironment() {
        XCTAssertEqual(decide(window("vtol-vr"), busy: true), .unavailable)
    }

    func testPlayWaitsForASteamWindowOfAnotherEnvironment() {
        XCTAssertEqual(decide(window("gunman-contracts")), .unavailable)
        XCTAssertEqual(decide(window("vtol-vr"), game: nil), .unavailable)
        XCTAssertEqual(decide(window("unknown")), .unavailable)
    }

    func testPlayWaitsForSteamSetupInstallerAndUpdate() {
        XCTAssertEqual(decide(window("vtol-vr"), setup: "vtol-vr"), .unavailable)
        XCTAssertNil(PlayStart.steamWindowEnvironment(session: window("vtol-vr"), steamSetupEnvironment: "vtol-vr",
                                                      environments: environments))
        XCTAssertEqual(decide(.utility(label: "Steam Setup"), setup: "vtol-vr"), .unavailable)
        XCTAssertEqual(decide(.utility(label: "Steam is updating in vtol-vr…"), setup: "vtol-vr"), .unavailable)
    }

    func testPlayWaitsForAGameOrAnotherWindowsApp() {
        XCTAssertEqual(decide(.game), .unavailable)
        XCTAssertNil(PlayStart.steamWindowEnvironment(session: .game, steamSetupEnvironment: nil,
                                                      environments: environments))
        XCTAssertEqual(decide(.utility(label: "BSManager")), .unavailable)
    }

    func testAddingAGameOnlyClosesTheIdleSteamWindowInItsOwnEnvironment() {
        func shouldClose(_ session: PlayStart.Session, setup: String? = nil, environment: String? = "vtol-vr",
                         busy: Bool = false, launchedApp: Bool = false) -> Bool {
            PlayStart.shouldCloseSteamWindow(session: session, steamSetupEnvironment: setup,
                                             environments: environments, gameEnvironment: environment,
                                             steamBusy: busy, steamLaunchedApp: launchedApp)
        }

        XCTAssertTrue(shouldClose(window("vtol-vr")))
        XCTAssertFalse(shouldClose(window("vtol-vr"), busy: true))
        XCTAssertFalse(shouldClose(window("vtol-vr"), environment: nil))
        XCTAssertFalse(shouldClose(window("vtol-vr"), launchedApp: true))
        XCTAssertFalse(shouldClose(window("gunman-contracts")))
        XCTAssertFalse(shouldClose(.game))
        XCTAssertFalse(shouldClose(window("vtol-vr"), setup: "vtol-vr"))
        XCTAssertFalse(shouldClose(.utility(label: "Steam Setup"), setup: "vtol-vr"))
        XCTAssertFalse(shouldClose(.utility(label: "Game Installer")))
        XCTAssertFalse(shouldClose(.utility(label: "BSManager")))
        XCTAssertFalse(shouldClose(.none))
    }

    func testSteamIsBusyUnlessEveryAppIsFullyInstalledAndIdle() {
        let installed = "\"AppState\"\n{\n\t\"appid\"\t\t\"10\"\n\t\"StateFlags\"\t\t\"4\"\n}\n"
        let downloading = "\"AppState\"\n{\n\t\"appid\"\t\t\"20\"\n\t\"StateFlags\"\t\t\"1026\"\n}\n"
        let updateQueued = "\"AppState\"\n{\n\t\"appid\"\t\t\"30\"\n\t\"StateFlags\"\t\t\"6\"\n}\n"
        XCTAssertFalse(PlayStart.steamBusy(manifests: []))
        XCTAssertFalse(PlayStart.steamBusy(manifests: [installed]))
        XCTAssertTrue(PlayStart.steamBusy(manifests: [installed, downloading]))
        XCTAssertTrue(PlayStart.steamBusy(manifests: [updateQueued]))
        XCTAssertTrue(PlayStart.steamBusy(manifests: [""]))
    }

    func testReadsTheManifestsOfEveryLibraryInTheEnvironment() throws {
        let prefix = try temporaryDirectory().appendingPathComponent("prefix")
        let steamApps = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps")
        let library = prefix.appendingPathComponent("drive_c/Games/steamapps")
        for folder in [steamApps, library] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("\"libraryfolders\"\n{\n\t\"1\"\n\t{\n\t\t\"path\"\t\t\"C:\\\\Games\"\n\t}\n}\n".utf8)
            .write(to: steamApps.appendingPathComponent("libraryfolders.vdf"))
        try Data("\"AppState\"\n{\n\t\"StateFlags\"\t\t\"4\"\n}\n".utf8)
            .write(to: steamApps.appendingPathComponent("appmanifest_10.acf"))
        XCTAssertFalse(PlayStart.steamBusy(manifests: SteamLibraryDiscovery().manifests(in: prefix)))
        try Data("\"AppState\"\n{\n\t\"StateFlags\"\t\t\"1026\"\n}\n".utf8)
            .write(to: library.appendingPathComponent("appmanifest_20.acf"))
        XCTAssertEqual(SteamLibraryDiscovery().manifests(in: prefix).count, 2)
        XCTAssertTrue(PlayStart.steamBusy(manifests: SteamLibraryDiscovery().manifests(in: prefix)))
    }
}
