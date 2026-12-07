import BasaltBottleKit
import Foundation

public struct LibraryGames {
    public struct SteamCard: Identifiable {
        public var id: String { game.id }
        public let game: SteamGame
        public let profiles: [LaunchProfile]
    }

    public let steam: [SteamCard]
    public let standalone: [DetectedGame]
    public let instances: [BSManagerInstance]

    public var count: Int {
        steam.filter { !$0.game.isTool }.count + standalone.count + instances.count
    }

    public init(steamGames: [SteamGame], detectedGames: [DetectedGame],
                profiles: [LaunchProfile], instances: [BSManagerInstance]) {
        let executableByProfile = Dictionary(detectedGames.compactMap { game in
            game.profileName.flatMap { name in game.hostExecutable.map { (name, $0) } }
        }, uniquingKeysWith: { first, _ in first })
        var profilesByGame = [SteamGame.ID: [LaunchProfile]]()
        var matchedProfiles = Set<String>()
        for profile in profiles where profile.source == .steam {
            let executable = executableByProfile[profile.name]
            guard let game = steamGames.first(where: {
                Self.matches(profile, to: $0, executable: executable)
            }) else { continue }
            profilesByGame[game.id, default: []].append(profile)
            matchedProfiles.insert(profile.name)
        }
        steam = steamGames.map { SteamCard(game: $0, profiles: profilesByGame[$0.id] ?? []) }
        self.instances = instances
        let instanceExecutables = Set(instances.map(\.executable.standardizedFileURL))
        standalone = detectedGames.filter { game in
            if let name = game.profileName, matchedProfiles.contains(name) { return false }
            if game.source == .bsmanager, let executable = game.hostExecutable {
                return !instanceExecutables.contains(executable.standardizedFileURL)
            }
            if game.source == .steam, game.profileName == nil, let executable = game.hostExecutable {
                return !steamGames.contains { installed in
                    installed.bottleOrigin == .managed && installed.bottleName == game.bottleName
                        && Self.contains(executable, in: installed)
                }
            }
            return true
        }
    }

    private static func matches(_ profile: LaunchProfile, to game: SteamGame, executable: URL?) -> Bool {
        guard game.bottleOrigin == .managed, game.bottleName == profile.bottleName else { return false }
        if let index = profile.arguments.firstIndex(of: "-applaunch"),
           profile.arguments.indices.contains(index + 1) {
            return profile.arguments[index + 1] == game.appID
        }
        if let appID = profile.environment["SteamAppId"] ?? profile.environment["SteamGameId"] {
            return appID == game.appID
        }
        return executable.map { contains($0, in: game) } ?? false
    }

    private static func contains(_ executable: URL, in game: SteamGame) -> Bool {
        executable.standardizedFileURL.path.hasPrefix(game.installDirectory.path + "/")
    }

    public func visibleSteam(showTools: Bool, vrOnly: Bool) -> [SteamCard] {
        steam.filter { card in
            !card.profiles.isEmpty || ((showTools || !card.game.isTool) && (!vrOnly || card.game.isKnownVRGame))
        }
    }
}
