import XCTest
@testable import BasaltBottleKit

final class RetiredOpenCompositeDownloadTests: XCTestCase {
    private let fileManager = FileManager.default

    func testTheOldDownloadIsRemovedAndOtherDownloadsStay() throws {
        let root = try temporaryDirectory()
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let folder = try oldDownload(in: root, architectures: ["x64", "x86"])
        for path in [".DS_Store", "x64/.DS_Store"] {
            try Data("finder".utf8).write(to: folder.appendingPathComponent(path))
        }
        try fileManager.createDirectory(at: downloads.appendingPathComponent("ALVR"), withIntermediateDirectories: true)
        try Data("archive".utf8).write(to: downloads.appendingPathComponent("wine.tar.xz"))

        RetiredOpenCompositeDownload.remove(fromDataRoot: root)

        XCTAssertFalse(fileManager.fileExists(atPath: folder.path))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: downloads.path).sorted(),
                       ["ALVR", "wine.tar.xz"])
    }

    func testOneArchitectureAloneIsTheOldDownloadToo() throws {
        let root = try temporaryDirectory()
        let folder = try oldDownload(in: root, architectures: ["x86"])

        RetiredOpenCompositeDownload.remove(fromDataRoot: root)

        XCTAssertFalse(fileManager.fileExists(atPath: folder.path))
    }

    func testAnythingElseInsideKeepsTheWholeFolder() throws {
        let cases = ["notes.txt", "x64/readme.txt", "x64/other.dll", "arm64/"]
        for extra in cases {
            let root = try temporaryDirectory()
            let folder = try oldDownload(in: root, architectures: ["x64"])
            let url = folder.appendingPathComponent(extra)
            if extra.hasSuffix("/") {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try Data("mine".utf8).write(to: url)
            }

            RetiredOpenCompositeDownload.remove(fromDataRoot: root)

            XCTAssertTrue(fileManager.fileExists(atPath: url.path), extra)
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("x64/openvr_api.dll"),
                                      encoding: .utf8), "dll", extra)
        }
    }

    func testALinkInsideKeepsTheFolderAndItsTarget() throws {
        let root = try temporaryDirectory()
        let folder = try oldDownload(in: root, architectures: ["x64"])
        let target = root.appendingPathComponent("elsewhere.dll")
        try Data("keep".utf8).write(to: target)
        let link = folder.appendingPathComponent("x86/openvr_api.dll")
        try fileManager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)

        RetiredOpenCompositeDownload.remove(fromDataRoot: root)

        XCTAssertEqual(try fileManager.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertTrue(fileManager.fileExists(atPath: folder.appendingPathComponent("x64/openvr_api.dll").path))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep")
    }

    func testALinkNamedOpenCompositeIsRemovedAndItsTargetSurvives() throws {
        let root = try temporaryDirectory()
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try fileManager.createDirectory(at: downloads, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("elsewhere", isDirectory: true)
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: target.appendingPathComponent("keep.txt"))
        let link = downloads.appendingPathComponent("OpenComposite")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)

        RetiredOpenCompositeDownload.remove(fromDataRoot: root)

        XCTAssertNil(try? fileManager.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("keep.txt"), encoding: .utf8), "keep")
    }

    func testADanglingLinkNamedOpenCompositeIsRemoved() throws {
        let root = try temporaryDirectory()
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try fileManager.createDirectory(at: downloads, withIntermediateDirectories: true)
        let link = downloads.appendingPathComponent("OpenComposite")
        try fileManager.createSymbolicLink(
            at: link, withDestinationURL: root.appendingPathComponent("missing", isDirectory: true))

        RetiredOpenCompositeDownload.remove(fromDataRoot: root)

        XCTAssertNil(try? fileManager.destinationOfSymbolicLink(atPath: link.path))
    }

    func testDownloadsReachedThroughALinkIsLeftAlone() throws {
        let root = try temporaryDirectory()
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        let folder = try oldDownload(in: outside, architectures: ["x64"])
        try fileManager.createDirectory(at: data, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: data.appendingPathComponent("Downloads"),
                                           withDestinationURL: outside.appendingPathComponent("Downloads"))

        RetiredOpenCompositeDownload.remove(fromDataRoot: data)

        XCTAssertTrue(fileManager.fileExists(atPath: folder.path))
    }

    func testAbsenceIsFine() throws {
        let root = try temporaryDirectory()
        RetiredOpenCompositeDownload.remove(fromDataRoot: root)
        try fileManager.createDirectory(
            at: root.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        RetiredOpenCompositeDownload.remove(fromDataRoot: root)
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path), ["Downloads"])
    }

    func testPreparingTheDataFolderRemovesIt() throws {
        let root = try temporaryDirectory()
        let folder = try oldDownload(in: root, architectures: ["x64"])

        try BottleManager(root: root, repoRoot: root).prepare()

        XCTAssertFalse(fileManager.fileExists(atPath: folder.path))
        XCTAssertTrue(fileManager.fileExists(atPath: root.appendingPathComponent("Downloads").path))
    }

    private func oldDownload(in root: URL, architectures: [String]) throws -> URL {
        let folder = root.appendingPathComponent("Downloads/OpenComposite", isDirectory: true)
        for architecture in architectures {
            let directory = folder.appendingPathComponent(architecture, isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("dll".utf8).write(to: directory.appendingPathComponent("openvr_api.dll"))
        }
        return folder
    }

    private func temporaryDirectory() throws -> URL {
        let url = fileManager.temporaryDirectory.appendingPathComponent(
            "BasaltRetiredOpenComposite-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
