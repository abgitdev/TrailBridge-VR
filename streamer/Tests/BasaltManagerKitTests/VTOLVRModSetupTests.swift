import XCTest
@testable import BasaltManagerKit
import BasaltBottleKit

final class VTOLVRModSetupTests: XCTestCase {
    private var previousLanguage = AppLanguage.en

    override func setUp() {
        super.setUp()
        previousLanguage = L10n.language
        L10n.language = .en
    }

    override func tearDown() {
        L10n.language = previousLanguage
        super.tearDown()
    }

    func testEachSetupFailureIsOneSessionLogLineThatNamesTheFile() {
        let notInstalled = VTOLVRModLoader.SetupError.notInstalled.logLine
        let foreign = VTOLVRModLoader.SetupError.foreignFile("doorstop_config.ini").logLine
        let failed = VTOLVRModLoader.SetupError.writeFailed("winhttp.dll", "The disk is full.").logLine

        for line in [notInstalled, foreign, failed] {
            XCTAssertTrue(line.hasPrefix("Nothing was started: "), line)
            XCTAssertTrue(line.hasSuffix("\n"), line)
            XCTAssertEqual(line.filter { $0 == "\n" }.count, 1, line)
        }
        XCTAssertTrue(notInstalled.contains("Install it through Steam"))
        XCTAssertTrue(foreign.contains("doorstop_config.ini in the VTOL VR folder"))
        XCTAssertTrue(failed.contains("winhttp.dll could not be set up (The disk is full.)"))
    }

    func testASetupLogsWhatItWroteAndAModManagerPathItCouldNotWrite() {
        XCTAssertEqual(VTOLVRModLoader.Setup().logLines, [])
        let lines = VTOLVRModLoader.Setup(
            written: ["doorstop_config.ini", "winhttp.dll"],
            gamePathFailure: .writeFailed("vtolvrpath.txt", "Permission denied")).logLines

        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.first, "Set up VTOL VR Mod Loader's files as its Mod Manager does: doorstop_config.ini, winhttp.dll\n")
        XCTAssertTrue(lines.last?.hasPrefix("Could not write vtolvrpath.txt in VTOL VR Mod Loader's folder (Permission denied)") == true)
        XCTAssertTrue(lines.last?.contains("still starts with the Mod Loader enabled") == true)
        XCTAssertEqual(VTOLVRModLoader.Setup(removedLogs: 7).logLines,
                       ["Old VTOL VR Mod Loader log files removed: 7.\n"])
    }
}
