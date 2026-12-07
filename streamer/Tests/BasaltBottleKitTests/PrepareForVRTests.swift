import XCTest
@testable import BasaltBottleKit

final class PrepareForVRTests: XCTestCase {
    private var temporary: URL!
    private var root: URL { temporary.appendingPathComponent("data", isDirectory: true) }
    private let runner = TimedWineRunner()

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent(
            "BasaltPrepare-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { [temporary] in try? FileManager.default.removeItem(at: temporary!) }
        let provider = temporary.appendingPathComponent(
            "runtime/build/dxmt/toolchain/wine-11.10/Wine Devel.app/Contents/Resources/wine",
            isDirectory: true)
        for executable in ["bin/wine", "bin/wineserver"] {
            try write("#!/bin/sh\n", to: provider.appendingPathComponent(executable), executable: true)
        }
        try write("mac-driver", to: provider.appendingPathComponent("lib/wine/x86_64-unix/winemac.so"))
        let fork = temporary.appendingPathComponent("runtime/build/dxmt/fork-install")
        for module in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"] {
            try write(module, to: fork.appendingPathComponent("x86_64-windows/\(module)"))
        }
        try write("unix", to: fork.appendingPathComponent("x86_64-unix/winemetal.so"))
        let bin = temporary.appendingPathComponent("runtime/build/bin")
        for file in ["basalt_openxr.dll", "basalt_openxr.json", "loader_smoke.exe"] {
            try write(file, to: bin.appendingPathComponent(file))
        }
    }

    func testPrepareBoundsEveryWineCommandAndLeavesTheEnvironmentReady() throws {
        try makeBottle("fresh")
        let manager = BottleManager(root: root, repoRoot: temporary, runner: runner)

        _ = try manager.prepareForVR("fresh")

        let bottle = try manager.loadBottle("fresh")
        XCTAssertTrue(bottle.dxmtInstalled)
        XCTAssertTrue(bottle.runtimeInstalled)
        XCTAssertEqual(runner.calls.map(\.timeout),
                       Array(repeating: BottleManager.prepareCommandTimeout, count: 4))
        XCTAssertEqual(runner.calls.last?.arguments.last?.hasSuffix("loader_smoke.exe"), true)
    }

    func testACommandThatDoesNotFinishFailsPrepareAndLeavesItToRetry() throws {
        try makeBottle("fresh")
        runner.stalls = true
        let manager = BottleManager(root: root, repoRoot: temporary, runner: runner)

        XCTAssertThrowsError(try manager.prepareForVR("fresh")) { error in
            XCTAssertTrue(error.localizedDescription.contains("did not finish"))
        }
        XCTAssertFalse(try manager.loadBottle("fresh").runtimeInstalled)

        runner.stalls = false
        XCTAssertTrue(try manager.prepareForVR("fresh").runtimeInstalled)
        XCTAssertTrue(try manager.loadBottle("fresh").runtimeInstalled)
    }

    func testCommandsOutsidePrepareKeepTheirOwnLimits() throws {
        try makeBottle("fresh")
        let manager = BottleManager(root: root, repoRoot: temporary, runner: runner)

        XCTAssertTrue(try manager.installRuntime(in: "fresh").runtimeInstalled)

        XCTAssertEqual(runner.calls.count, 2)
        XCTAssertTrue(runner.calls.allSatisfy { $0.timeout == nil })
    }

    private func makeBottle(_ name: String) throws {
        let directory = root.appendingPathComponent("Bottles/\(name)", isDirectory: true)
        let engine = directory.appendingPathComponent("engine", isDirectory: true)
        let wine = engine.appendingPathComponent("bin/wine")
        let prefix = directory.appendingPathComponent("prefix", isDirectory: true)
        try write("#!/bin/sh\n", to: wine, executable: true)
        for folder in [prefix.appendingPathComponent("drive_c/windows/system32"),
                       engine.appendingPathComponent("lib/wine/x86_64-windows"),
                       engine.appendingPathComponent("lib/wine/x86_64-unix")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let provider = BottleEngine(
            id: BottleEngineDiscovery.pinnedDXMTEngineID, kind: .pinned, wineBinary: wine,
            wineserverBinary: engine.appendingPathComponent("bin/wineserver"),
            root: engine, supportsBasaltDXMT: true)
        let bottle = ManagedBottle(name: name, engine: provider, prefix: prefix,
                                   engineRoot: engine, wineBinary: wine)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(bottle).write(to: directory.appendingPathComponent("bottle.json"))
    }

    private func write(_ text: String, to url: URL, executable: Bool = false) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }
}

private final class TimedWineRunner: BottleCommandRunning, @unchecked Sendable {
    var stalls = false
    private(set) var calls = [(arguments: [String], timeout: TimeInterval?)]()

    func run(executable: URL, arguments: [String], environment: [String: String],
             currentDirectory: URL?) throws -> CommandOutput {
        try record(arguments, timeout: nil)
    }

    func run(executable: URL, arguments: [String], environment: [String: String],
             currentDirectory: URL?, timeout: TimeInterval) throws -> CommandOutput {
        try record(arguments, timeout: timeout)
    }

    private func record(_ arguments: [String], timeout: TimeInterval?) throws -> CommandOutput {
        calls.append((arguments, timeout))
        if stalls, timeout != nil, arguments.last?.hasSuffix("loader_smoke.exe") == true {
            throw BottleToolError("wine did not finish in 300 s and was stopped")
        }
        let output = arguments.contains("query")
            ? #"ActiveRuntime    REG_SZ    C:\basalt\runtime\basalt_openxr.json"# : ""
        return CommandOutput(status: 0, output: output)
    }
}
