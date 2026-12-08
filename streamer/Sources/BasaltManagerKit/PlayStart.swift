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

    public static func shouldCloseSteamWindow(session: Session, steamSetupEnvironment: String?, environments: [String],
                                              gameEnvironment: String?, steamBusy: Bool, steamLaunchedApp: Bool) -> Bool {
        guard !steamBusy, !steamLaunchedApp,
              let window = steamWindowEnvironment(session: session, steamSetupEnvironment: steamSetupEnvironment,
                                                  environments: environments) else { return false }
        return window == gameEnvironment
    }

    public static func decide(session: Session, steamSetupEnvironment: String?, environments: [String],
                              gameEnvironment: String?, steamBusy: Bool) -> Self {
        guard session != .none else { return .start }
        return shouldCloseSteamWindow(session: session, steamSetupEnvironment: steamSetupEnvironment,
                                      environments: environments, gameEnvironment: gameEnvironment,
                                      steamBusy: steamBusy, steamLaunchedApp: false) ? .closeSteamFirst : .unavailable
    }
}
