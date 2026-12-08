import Foundation

public enum VTOLVRModLoader {
    public static let steamAppID = "3018410"
    public static let gameArguments = ["--doorstop-enabled", "true"]
    public static let dllOverrides = ["winhttp=n,b"]
    public static let launchAdditions = gameArguments.joined(separator: " ")
        + "; WINEDLLOVERRIDES " + dllOverrides.joined(separator: ";")

    static let programName = "VTOLVR.exe"
    static let proxyName = "winhttp.dll"
    static let configName = "doorstop_config.ini"
    static let loaderPathName = "modloaderpath.txt"
    static let gamePathName = "vtolvrpath.txt"
    static let loaderAssembly = "Managed/Mod Loader.dll"
    static let modManager = "Manager/Mod Manager.exe"
    static let logFolders = [(["Logs"], "GameLog_"), (["SteamQueries", "Logs"], "Log_"), (["Manager", "Logs"], "Log_")]
    static let keptLogs = 5

    public struct Offer: Equatable, Sendable {
        public var playWithMods: Bool
        public var modManager: Bool

        public init(playWithMods: Bool = false, modManager: Bool = false) {
            self.playWithMods = playWithMods
            self.modManager = modManager
        }
    }

    public enum SetupError: Error, Equatable, Sendable {
        case notInstalled
        case foreignFile(String)
        case writeFailed(String, String)
    }

    public struct Setup: Equatable, Sendable {
        public var written: [String]
        public var gamePathFailure: SetupError?
        public var removedLogs: Int

        public init(written: [String] = [], gamePathFailure: SetupError? = nil, removedLogs: Int = 0) {
            self.written = written
            self.gamePathFailure = gamePathFailure
            self.removedLogs = removedLogs
        }
    }

    public static func offer(forGame executable: URL, prefix: URL,
                             fileManager: FileManager = .default) -> Offer {
        guard isGame(executable) else { return Offer() }
        if let root = installation(forGame: executable, fileManager: fileManager) {
            return Offer(playWithMods: true, modManager: SteamDirectLaunch.existingItem(
                modManager, in: root, directory: false, fileManager: fileManager) != nil)
        }
        return Offer(playWithMods: hasLoaderFiles(
            in: executable.deletingLastPathComponent(), prefix: prefix, fileManager: fileManager))
    }

    public static func prepare(forGame executable: URL, prefix: URL, forModManager: Bool = false,
                               fileManager: FileManager = .default) throws -> Setup {
        guard isGame(executable) else { throw SetupError.notInstalled }
        let game = executable.deletingLastPathComponent()
        guard let root = installation(forGame: executable, fileManager: fileManager) else {
            if !forModManager, hasLoaderFiles(in: game, prefix: prefix, fileManager: fileManager) { return Setup() }
            throw SetupError.notInstalled
        }
        let proxy: Data
        do {
            proxy = try Data(contentsOf: item(proxyName, in: root, fileManager: fileManager))
        } catch {
            throw SetupError.writeFailed(proxyName, error.localizedDescription)
        }
        let proxyTarget = item(proxyName, in: game, fileManager: fileManager)
        let configTarget = item(configName, in: game, fileManager: fileManager)
        if fileManager.fileExists(atPath: configTarget.path) {
            guard let config = try? Data(contentsOf: configTarget),
                  let target = assembly(inConfig: config), isLoaderAssembly(target) else {
                throw SetupError.foreignFile(configTarget.lastPathComponent)
            }
        } else if SteamDirectLaunch.existingItem(proxyName, in: game, directory: false, fileManager: fileManager) != nil,
                  (try? Data(contentsOf: proxyTarget)) != proxy {
            throw SetupError.foreignFile(proxyTarget.lastPathComponent)
        }
        let windowsRoot = BottleManager.winePath(for: root, prefix: prefix)
        let files = [
            (configTarget, Data(configContents(windowsRoot: windowsRoot).utf8)),
            (proxyTarget, proxy),
            (item(loaderPathName, in: game, fileManager: fileManager), Data(windowsRoot.utf8)),
        ]
        var setup = Setup()
        for (url, data) in files {
            if try write(data, to: url, fileManager: fileManager) { setup.written.append(url.lastPathComponent) }
        }
        let gamePath = item(gamePathName, in: root, fileManager: fileManager)
        do {
            if try write(Data(BottleManager.winePath(for: game, prefix: prefix).utf8), to: gamePath,
                         fileManager: fileManager) {
                setup.written.append(gamePath.lastPathComponent)
            }
        } catch let error as SetupError where !forModManager {
            setup.gamePathFailure = error
        }
        setup.removedLogs = trimLogs(in: root, fileManager: fileManager)
        return setup
    }

    static func trimLogs(in root: URL, fileManager: FileManager) -> Int {
        var removed = 0
        for (components, prefix) in logFolders {
            var folder = root
            var isFolder = true
            for component in components where isFolder {
                folder.appendPathComponent(component, isDirectory: true)
                isFolder = (try? fileManager.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType)
                    == .typeDirectory
            }
            guard isFolder, let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { continue }
            let logs = names.compactMap { name -> (url: URL, date: Date, number: String)? in
                let stem = name.dropFirst(prefix.count).dropLast(4)
                guard name.hasPrefix(prefix), name.hasSuffix(".txt"), !stem.isEmpty,
                      stem.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                let url = folder.appendingPathComponent(name, isDirectory: false)
                guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let date = attributes[.modificationDate] as? Date else { return nil }
                return (url, date, String(stem))
            }
            let older = logs.sorted {
                ($0.date, $0.number.count, $0.number) > ($1.date, $1.number.count, $1.number)
            }.dropFirst(keptLogs)
            for log in older {
                if (try? fileManager.removeItem(at: log.url)) != nil { removed += 1 }
            }
        }
        return removed
    }

    static func write(_ data: Data, to url: URL, fileManager: FileManager) throws -> Bool {
        let isLink = (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil
        guard isLink || (try? Data(contentsOf: url)) != data else { return false }
        do {
            if isLink { try fileManager.removeItem(at: url) }
            try data.write(to: url, options: .atomic)
        } catch {
            throw SetupError.writeFailed(url.lastPathComponent, error.localizedDescription)
        }
        return true
    }

    static func isGame(_ executable: URL) -> Bool {
        executable.lastPathComponent.caseInsensitiveCompare(programName) == .orderedSame
    }

    static func installation(forGame executable: URL, fileManager: FileManager) -> URL? {
        let common = executable.deletingLastPathComponent().deletingLastPathComponent()
        let library = common.deletingLastPathComponent()
        guard common.lastPathComponent.lowercased() == "common",
              library.lastPathComponent.lowercased() == "steamapps",
              let manifest = try? String(
                  contentsOf: library.appendingPathComponent("appmanifest_\(steamAppID).acf"), encoding: .utf8),
              isFullyInstalled(manifest: manifest),
              let folder = SteamDirectLaunch.vdfValues("installdir", in: manifest).first,
              SteamDirectLaunch.isPlainName(folder),
              let root = SteamDirectLaunch.existingItem(folder, in: common, directory: true, fileManager: fileManager),
              (try? fileManager.destinationOfSymbolicLink(atPath: root.path)) == nil,
              [proxyName, loaderAssembly].allSatisfy({
                  SteamDirectLaunch.existingItem($0, in: root, directory: false, fileManager: fileManager) != nil
              }) else { return nil }
        return root
    }

    static func isFullyInstalled(manifest: String) -> Bool {
        SteamDirectLaunch.vdfValues("StateFlags", in: manifest).first.flatMap { UInt64($0) } == 4
    }

    static func hasLoaderFiles(in game: URL, prefix: URL, fileManager: FileManager) -> Bool {
        guard SteamDirectLaunch.existingItem(proxyName, in: game, directory: false, fileManager: fileManager) != nil,
              let config = SteamDirectLaunch.existingItem(
                  configName, in: game, directory: false, fileManager: fileManager),
              let data = try? Data(contentsOf: config),
              let target = assembly(inConfig: data), isLoaderAssembly(target),
              let loader = SteamDirectLaunch.hostURL(forWindowsPath: target, prefix: prefix, fileManager: fileManager)
                ?? SteamDirectLaunch.existingItem(target, in: game, directory: false, fileManager: fileManager)
        else { return false }
        return fileManager.fileExists(atPath: loader.path)
    }

    static func item(_ name: String, in folder: URL, fileManager: FileManager) -> URL {
        SteamDirectLaunch.existingItem(name, in: folder, directory: false, fileManager: fileManager)
            ?? folder.appendingPathComponent(name, isDirectory: false)
    }

    static func assembly(inConfig data: Data) -> String? {
        let trimmed = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))
        var section = ""
        for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: trimmed)
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).lowercased()
            } else if section == "general", let equals = line.firstIndex(of: "="),
                      line[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "target_assembly" {
                return line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return nil
    }

    static func isLoaderAssembly(_ target: String) -> Bool {
        target.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last
            .map { $0.caseInsensitiveCompare("Mod Loader.dll") == .orderedSame } ?? false
    }

    static func configContents(windowsRoot: String) -> String {
        let managed = windowsRoot + #"\Managed"#
        return configTemplate
            .replacingOccurrences(of: "<MANAGED_PATH>", with: managed)
            .replacingOccurrences(of: "<MODLOADER_DLL>", with: managed + #"\Mod Loader.dll"#)
    }

    static let configTemplate = #"""
        # General options for Unity Doorstop
        [General]

        # Enable Doorstop?
        enabled=false

        # Path to the assembly to load and execute
        # NOTE: The entrypoint must be of format `static void Doorstop.Entrypoint.Start()`
        target_assembly=<MODLOADER_DLL>

        # If true, Unity's output log is redirected to <current folder>\output_log.txt
        redirect_output_log=false

        # If enabled, DOORSTOP_DISABLE env var value is ignored
        # USE THIS ONLY WHEN ASKED TO OR YOU KNOW WHAT THIS MEANS
        ignore_disable_switch=false


        # Options specific to running under Unity Mono runtime
        [UnityMono]

        # Overrides default Mono DLL search path
        # Sometimes it is needed to instruct Mono to seek its assemblies from a different path
        # (e.g. mscorlib is stripped in original game)
        # This option causes Mono to seek mscorlib and core libraries from a different folder before Managed
        # Original Managed folder is added as a secondary folder in the search path
        dll_search_path_override=<MANAGED_PATH>

        # If true, Mono debugger server will be enabled
        debug_enabled=false

        # When debug_enabled is true, specifies the address to use for the debugger server
        debug_address=127.0.0.1:10000

        # If true and debug_enabled is true, Mono debugger server will suspend the game execution until a debugger is attached
        debug_suspend=false

        # Options sepcific to running under Il2Cpp runtime
        [Il2Cpp]

        # Path to coreclr.dll that contains the CoreCLR runtime
        coreclr_path=

        # Path to the directory containing the managed core libraries for CoreCLR (mscorlib, System, etc.)
        corlib_dir=
        """#.replacingOccurrences(of: "\n", with: "\r\n")
}
