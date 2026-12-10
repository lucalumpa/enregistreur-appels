import AppKit
import ServiceManagement

/// Lancement à l'ouverture de session ET relance automatique si l'app plante, grâce à un petit agent launchd
/// (~/Library/LaunchAgents). « Quitter » depuis le menu, lui, arrête vraiment l'app (sortie normale).
enum Watchdog {
    static let label = "com.lucagoudon.EnregistreurAppels"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    private static var domain: String { "gui/\(getuid())" }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    /// Vrai si c'est launchd qui nous a lancés (donc qui nous relancera en cas de plantage).
    static var launchedByAgent: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label }

    static func enable() throws {
        guard let executable = Bundle.main.executablePath else { return }
        let content: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable],
            "RunAtLoad": true,
            // Relance seulement après un plantage, pas quand on quitte depuis le menu.
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0)
        try data.write(to: plist, options: .atomic)
        unload()
        // launchd refuse parfois un chargement juste après un déchargement : on réessaie un peu.
        var tries = 0
        while launchctl(["bootstrap", domain, plist.path]) != 0 && !isLoaded && tries < 10 {
            Thread.sleep(forTimeInterval: 0.3)
            tries += 1
        }
        // L'ancien « élément d'ouverture » ferait doublon.
        try? SMAppService.mainApp.unregister()
    }

    static var isLoaded: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    /// Décharge l'agent et attend que launchd l'ait vraiment oublié.
    private static func unload() {
        guard isLoaded else { return }
        launchctl(["bootout", "\(domain)/\(label)"])
        for _ in 0..<20 where isLoaded { Thread.sleep(forTimeInterval: 0.2) }
    }

    static func disable() {
        unload()
        try? FileManager.default.removeItem(at: plist)
    }

    /// Au lancement : passe de l'ancien élément d'ouverture à l'agent, et s'il existe déjà une copie de l'app
    /// qui tourne, on s'efface (jamais deux enregistreurs en même temps). Renvoie false s'il faut quitter.
    /// Règle d'or : on ne quitte que si une autre copie tourne VRAIMENT ; dans le doute, on reste.
    static func startup() -> Bool {
        if SMAppService.mainApp.status == .enabled { try? enable() }
        if isEnabled && !launchedByAgent {
            // Ouverte à la main alors que l'agent existe : on laisse l'agent lancer la copie surveillée.
            if othersRunning().isEmpty {
                if !isLoaded { launchctl(["bootstrap", domain, plist.path]) }
                launchctl(["kickstart", "\(domain)/\(label)"])
                for _ in 0..<20 where othersRunning().isEmpty { Thread.sleep(forTimeInterval: 0.25) }
            }
            return othersRunning().isEmpty // l'agent n'a rien lancé : on tourne nous-mêmes
        }
        // Lancée par l'agent : si une copie ouverte à la main tourne encore, on attend qu'elle parte.
        for _ in 0..<20 where !othersRunning().isEmpty { Thread.sleep(forTimeInterval: 0.25) }
        return othersRunning().isEmpty
    }

    /// Les autres copies de l'app en train de tourner, vues au niveau des processus
    /// (une copie qui démarre n'apparaît pas encore dans la liste des apps de macOS).
    private static func othersRunning() -> [pid_t] {
        guard let me = Bundle.main.executablePath else { return [] }
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4096)
        return pids.prefix(max(count, 0)).filter { pid in
            guard pid > 0, pid != getpid(), proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            return String(cString: path) == me
        }
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
}
