import AppKit
import CryptoKit
import Foundation

/// Lo que build.sh anota de cada app que mete dentro de Vitrina.
struct Packed: Decodable {
    let name: String
    let version: String
    let hash: String      // SHA-256 del ejecutable
    let built: Double     // fecha del ejecutable (segundos desde 1970)
    let minOS: String
}

enum Status: Equatable {
    case notInstalled, installed, update, needsNewerOS(String)
    /// Fuera del Mac: está en el aparato, falta en él, o no se pudo revisar.
    case there(String), missing(String), unreachable(String), checking

    var label: String {
        switch self {
        case .notInstalled: "Sin instalar"
        case .installed: "Instalada"
        case .update: "Versión nueva"
        case .needsNewerOS(let v): "Necesita macOS \(v)"
        case .there(let s), .missing(let s), .unreachable(let s): s
        case .checking: "Revisando…"
        }
    }
    var isInstalled: Bool {
        switch self {
        case .installed, .update, .there: true
        default: false
        }
    }
    var isMissing: Bool {
        switch self {
        case .notInstalled, .missing: true
        default: false
        }
    }
}

struct Row: Identifiable {
    let info: AppInfo
    let packed: Packed?
    var status: Status
    /// Cuándo vence la firma gratuita (solo iPhone y iPad).
    var expires: Date? = nil
    var id: String { info.id }
    var zip: URL { Store.appsFolder.appendingPathComponent("\(info.name).zip") }
    var icon: NSImage? {
        if info.kind.isMac {
            if packed != nil, let img = NSImage(contentsOf: Store.appsFolder.appendingPathComponent("\(info.name).png")) { return img }
            if let url = Store.installedURL(info) { return NSWorkspace.shared.icon(forFile: url.path) }
            return NSImage(contentsOf: Store.repo.appendingPathComponent("iconos/\(info.name).png"))
        }
        return info.iconPath.flatMap { NSImage(contentsOf: Store.repo.appendingPathComponent($0)) }
    }
    var folderURL: URL? {
        guard let f = info.projectFolder else { return nil }
        let url = Store.repo.appendingPathComponent(f)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    /// El LEEME, README o CLAUDE.md del proyecto, el primero que exista.
    var readmeURL: URL? {
        guard let folder = folderURL else { return nil }
        return ["LEEME.md", "README.md", "CLAUDE.md"].map { folder.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

struct InstallResult: Identifiable {
    let info: AppInfo
    let error: String?
    var id: String { info.id }
}

@MainActor
final class Store: ObservableObject {
    nonisolated static let appsFolder = Bundle.main.resourceURL!.appendingPathComponent("Apps")
    nonisolated static let repo = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/IA/Claude/Rea")

    @Published var rows: [Row] = []
    @Published var selected: Set<String> = []
    @Published var installing: String? = nil
    @Published var results: [InstallResult]? = nil
    @Published var checkingDevices = false
    /// Lo último que se supo de los aparatos, para no perderlo al recargar.
    private var remote: [String: Status] = [:]
    private var lastCheck = Date.distantPast

    init() { reload() }

    func reload() {
        let manifest = Self.appsFolder.appendingPathComponent("manifest.json")
        let packed = (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode([Packed].self, from: $0) } ?? []
        let expiry = Self.profileExpirations()
        rows = Catalog.apps.map { info in
            if info.kind.isMac {
                let p = packed.first(where: { $0.name == info.name })
                let status = p.map { Self.status(of: info, packed: $0) }
                    ?? (Self.installedURL(info) != nil ? .installed : .notInstalled)
                return Row(info: info, packed: p, status: status)
            }
            var row = Row(info: info, packed: nil, status: remote[info.id] ?? .checking)
            if case .device = info.check { row.expires = expiry[info.bundleID] }
            return row
        }
        // Los aparatos tardan unos segundos: se revisan como mucho una vez por minuto.
        if Date().timeIntervalSince(lastCheck) > 60 { checkDevices() }
        selected = selected.filter { id in rows.contains { $0.id == id && $0.canInstall } }
    }

    nonisolated static func installedURL(_ info: AppInfo) -> URL? {
        let standard = URL(fileURLWithPath: "/Applications/\(info.name).app")
        if FileManager.default.fileExists(atPath: standard.path) { return standard }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: info.bundleID)
    }

    private static func status(of info: AppInfo, packed: Packed) -> Status {
        let parts = packed.minOS.split(separator: ".").compactMap { Int($0) }
        let needed = OperatingSystemVersion(majorVersion: parts.first ?? 14, minorVersion: parts.count > 1 ? parts[1] : 0, patchVersion: 0)
        if !ProcessInfo.processInfo.isOperatingSystemAtLeast(needed) { return .needsNewerOS(packed.minOS) }

        guard let url = installedURL(info), let exe = Bundle(url: url)?.executableURL,
              let data = try? Data(contentsOf: exe) else { return .notInstalled }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if hash == packed.hash { return .installed }
        // Si la instalada es más reciente (por ejemplo, recién compilada en este Mac), no se ofrece la de Vitrina.
        let date = (try? FileManager.default.attributesOfItem(atPath: exe.path)[.modificationDate] as? Date) ?? .distantPast
        return packed.built > date.timeIntervalSince1970 + 1 ? .update : .installed
    }

    // MARK: Instalar

    func installSelected() {
        let chosen = rows.filter { selected.contains($0.id) && $0.canInstall }
        guard !chosen.isEmpty else { return }
        Task {
            var done: [InstallResult] = []
            for row in chosen {
                installing = row.info.name
                let error = await Self.install(row)
                done.append(InstallResult(info: row.info, error: error))
            }
            installing = nil
            selected = []
            reload()
            results = done
        }
    }

    /// Devuelve nil si salió bien, o el motivo del fallo.
    private static func install(_ row: Row) async -> String? {
        let info = row.info
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: info.bundleID)
        let wasRunning = !running.isEmpty
        for app in running { app.terminate() }
        for _ in 0..<50 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for app in running where !app.isTerminated { app.forceTerminate() }

        let target = URL(fileURLWithPath: "/Applications/\(info.name).app")
        let error: String? = await Task.detached {
            let fm = FileManager.default
            let temp = fm.temporaryDirectory.appendingPathComponent("Vitrina-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: temp) }
            do {
                try fm.createDirectory(at: temp, withIntermediateDirectories: true)
                try run("/usr/bin/ditto", ["-x", "-k", row.zip.path, temp.path])
                let unpacked = temp.appendingPathComponent("\(info.name).app")
                guard fm.fileExists(atPath: unpacked.path) else { return "El paquete está dañado." }
                // Las copia Vitrina misma: así macOS no vuelve a pedir «Abrir igualmente» en cada una.
                try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", unpacked.path])
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try run("/usr/bin/ditto", [unpacked.path, target.path])
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        guard error == nil else { return error }

        // Las de la barra de menú se abren para que aparezca su icono; las demás, solo si estaban abiertas.
        if info.kind == .menuBar || wasRunning {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: target, configuration: config)
        }
        return nil
    }

    func open(_ row: Row) {
        guard let url = Self.installedURL(row.info) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    func reveal(_ row: Row) {
        guard let url = Self.installedURL(row.info) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

extension Row {
    var canInstall: Bool {
        guard packed != nil else { return false }
        if case .needsNewerOS = status { return false }
        return true
    }
}

// MARK: iPhone, iPad, TVs y tareas

extension Store {
    func checkDevices() {
        guard !checkingDevices else { return }
        checkingDevices = true
        lastCheck = Date()
        let infos = Catalog.apps.filter { !$0.kind.isMac }
        Task {
            let found = await Task.detached { RemoteCheck.run(infos) }.value
            remote = found
            for i in rows.indices where !rows[i].info.kind.isMac {
                rows[i].status = found[rows[i].id] ?? .unreachable("Sin revisar")
            }
            checkingDevices = false
        }
    }

    /// Fecha en que vence el perfil de firma más nuevo de cada app de iPhone/iPad.
    nonisolated static func profileExpirations() -> [String: Date] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = ["Library/Developer/Xcode/UserData/Provisioning Profiles", "Library/MobileDevice/Provisioning Profiles"]
        var out: [String: Date] = [:]
        for folder in folders {
            let dir = home.appendingPathComponent(folder)
            for file in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                guard let data = try? Data(contentsOf: file),
                      let start = data.range(of: Data("<?xml".utf8)),
                      let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
                      let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
                      let date = plist["ExpirationDate"] as? Date,
                      let ents = plist["Entitlements"] as? [String: Any],
                      let appID = ents["application-identifier"] as? String,
                      let dot = appID.firstIndex(of: ".") else { continue }
                let bundle = String(appID[appID.index(after: dot)...])
                if date > out[bundle] ?? .distantPast { out[bundle] = date }
            }
        }
        return out
    }
}

/// Revisa los aparatos con las herramientas de este Mac (Xcode, adb, ares). Corre fuera del hilo principal.
enum RemoteCheck {
    static func run(_ infos: [AppInfo]) -> [String: Status] {
        var out: [String: Status] = [:]
        var deviceApps: [String: Set<String>?] = [:]   // UDID -> bundle IDs (nil si no respondió)
        for info in infos {
            switch info.check {
            case .mac: break
            case .device(let udid, let label):
                if deviceApps[udid] == nil { deviceApps[udid] = appsOnDevice(udid) }
                if let apps = deviceApps[udid] ?? nil {
                    out[info.id] = apps.contains(info.bundleID) ? .there("En el \(label)") : .missing("No está en el \(label)")
                } else {
                    out[info.id] = .unreachable(hasXcode ? "No conectado" : "Se revisa desde el Mac de Fran")
                }
            case .android(let ips):
                out[info.id] = androidStatus(package: info.bundleID, ips: ips)
            case .webOS(let device):
                out[info.id] = webOSStatus(id: info.bundleID, device: device)
            case .task:
                let skill = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".claude/scheduled-tasks/\(info.bundleID)/SKILL.md")
                out[info.id] = FileManager.default.fileExists(atPath: skill.path) ? .there("Programada") : .missing("No programada")
            case .claudeMCP(let key):
                let home = FileManager.default.homeDirectoryForCurrentUser
                let configs = ["Library/Application Support/Claude/claude_desktop_config.json", ".claude.json"]
                let on = configs.contains { path in
                    let text = (try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)) ?? ""
                    return text.localizedCaseInsensitiveContains("\"\(key)")
                }
                out[info.id] = on ? .there("Conectado a Claude") : .missing("Sin conectar")
            }
        }
        return out
    }

    static var hasXcode: Bool { FileManager.default.fileExists(atPath: "/Applications/Xcode.app") }

    /// Las apps instaladas en un iPhone o iPad, o nil si no está conectado.
    static func appsOnDevice(_ udid: String) -> Set<String>? {
        guard hasXcode else { return nil }
        let json = FileManager.default.temporaryDirectory.appendingPathComponent("vitrina-\(udid).json")
        try? FileManager.default.removeItem(at: json)
        guard capture("/usr/bin/xcrun", ["devicectl", "device", "info", "apps", "--device", udid, "--json-output", json.path],
                      timeout: 25)?.ok == true,
              let data = try? Data(contentsOf: json),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var ids = Set<String>()
        func walk(_ any: Any) {
            if let d = any as? [String: Any] {
                if let b = d["bundleIdentifier"] as? String { ids.insert(b) }
                d.values.forEach(walk)
            } else if let a = any as? [Any] { a.forEach(walk) }
        }
        walk(obj)
        return ids
    }

    static func androidStatus(package: String, ips: [String]) -> Status {
        guard let adb = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"].first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return .unreachable("Se revisa desde el Mac de Fran") }
        for ip in ips {
            let target = "\(ip):5555"
            _ = capture(adb, ["connect", target], timeout: 5)
            guard let r = capture(adb, ["-s", target, "shell", "pm", "list", "packages", package], timeout: 6), r.ok else { continue }
            return r.output.contains("package:\(package)") ? .there("En el TV") : .missing("No está en el TV")
        }
        return .unreachable("TV apagado o sin red")
    }

    static func webOSStatus(id: String, device: String) -> Status {
        let nodes = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/fnm/node-versions")
        let bins = ((try? FileManager.default.contentsOfDirectory(atPath: nodes.path)) ?? []).sorted().reversed()
            .map { nodes.appendingPathComponent("\($0)/installation/bin") }
        guard let bin = bins.first(where: { FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("ares-install").path) })
        else { return .unreachable("Se revisa desde el Mac de Fran") }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = bin.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        guard let r = capture(bin.appendingPathComponent("ares-install").path, ["-l", "-d", device], env: env, timeout: 12), r.ok,
              !r.output.localizedCaseInsensitiveContains("error")
        else { return .unreachable("TV apagado o sin red") }
        return r.output.contains(id) ? .there("En el TV") : .missing("No está en el TV")
    }

    /// Corre una herramienta con tiempo límite y devuelve su salida.
    static func capture(_ tool: String, _ args: [String], env: [String: String]? = nil, timeout: Double) -> (ok: Bool, output: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let env { p.environment = env }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vitrina-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return nil }
        p.standardOutput = handle
        p.standardError = handle
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { p.terminate(); return nil }
        try? handle.close()
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return (p.terminationStatus == 0, text)
    }
}

private struct CommandError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func run(_ tool: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let err = Pipe()
    p.standardError = err
    p.standardOutput = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        let text = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw CommandError(message: text.isEmpty ? "No se pudo copiar." : text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
