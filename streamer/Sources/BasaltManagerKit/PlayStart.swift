public enum PlayStart: Equatable, Sendable {
    case start, closeSteamFirst, unavailable

    public enum Session: Equatable, Sendable {
        case none, game, utility(label: String)
    }

    public static func steamWindowLabel(environment: String) -> String {
        "Steam • \(environment)"
    }

    public static func steamWindowEnvironment(session: Session, steamSetupEnvironment: String?,
                                              environments: [String]) -> String? {
        guard case .utility(let label) = session,
              let environment = environments.first(where: { steamWindowLabel(environment: $0) == label }),
              environment != steamSetupEnvironment else { return nil }
        return environment
    }

    public static func steamBusy(manifests: [String]) -> Bool {
        manifests.contains { (try? SteamUpdateState.parse($0).isReady) != true }
    }

    public static func decide(session: Session, steamSetupEnvironment: String?, environments: [String],
                              gameEnvironment: String?, steamBusy: Bool) -> Self {
        guard session != .none else { return .start }
        guard !steamBusy,
              let window = steamWindowEnvironment(session: session, steamSetupEnvironment: steamSetupEnvironment,
                                                  environments: environments),
              window == gameEnvironment else { return .unavailable }
        return .closeSteamFirst
    }
}
