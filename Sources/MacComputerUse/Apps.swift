import AppKit
import ApplicationServices

enum Apps {
    /// Processos que casam com o nome, do melhor para o pior. Pode haver vários com o mesmo nome (ex.: Electron).
    static func findAll(_ name: String) -> [NSRunningApplication] {
        let q = Text.key(name)
        guard !q.isEmpty else { return [] }
        let all = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
        // Apps comuns antes dos de barra de menu.
        let apps = all.filter { $0.activationPolicy == .regular } + all.filter { $0.activationPolicy == .accessory }
        func names(_ a: NSRunningApplication) -> [String] {
            [a.localizedName, a.bundleIdentifier, a.executableURL?.lastPathComponent,
             a.bundleURL?.deletingPathExtension().lastPathComponent].compactMap { $0 }.map(Text.key)
        }
        let exact = apps.filter { names($0).contains(q) }
        if !exact.isEmpty { return exact }
        return apps.filter { a in a.localizedName.map { Text.key($0).contains(q) } ?? false }
    }

    /// Entre processos com o mesmo nome, prefere o que tem janela visível mais à frente.
    static func findRunning(_ name: String) -> NSRunningApplication? {
        let found = findAll(name)
        guard found.count > 1 else { return found.first }
        for w in WindowList.onScreen() where w.layer == 0 {
            if let a = found.first(where: { $0.processIdentifier == w.pid }) { return a }
        }
        return found.first
    }

    static func list() -> String {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { a in
                "\(a.localizedName ?? "?") | \(a.bundleIdentifier ?? "-") | pid \(a.processIdentifier)\(a.processIdentifier == front ? " | EM FOCO" : "")"
            }
            .joined(separator: "\n")
    }

    static func windows(all: Bool) -> String {
        let list = WindowList.content().filter { all || $0.onScreen }
        return list.isEmpty ? "Nenhuma janela visível." : list.map(WindowList.line).joined(separator: "\n")
    }

    /// Abre o app ou traz para frente se já estiver aberto.
    static func open(_ name: String) async throws -> String {
        var args = ["-a", name]
        if let running = findRunning(name), let url = running.bundleURL {
            args = [url.path]
        } else if name.contains("."), !name.contains(" "), !name.hasSuffix(".app") {
            args = ["-b", name]   // parece um bundle id
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ToolError("Não consegui abrir \"\(name)\": \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        // Espera o app assumir o foco e mostrar uma janela, em vez de deixar o modelo adivinhar um tempo.
        for _ in 0..<100 {
            try AppState.shared.checkPaused()
            if let w = WindowList.front(), findAll(name).contains(where: { $0.processIdentifier == w.pid }) {
                return "Em foco: \(WindowList.line(w))"
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return "Abri \(name), mas em 5s ele não mostrou uma janela em foco."
    }
}
