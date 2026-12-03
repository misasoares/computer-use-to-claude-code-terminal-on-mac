import AppKit
import ApplicationServices

enum Apps {
    static func findRunning(_ name: String) -> NSRunningApplication? {
        let q = name.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        return apps.first { $0.localizedName?.lowercased() == q || $0.bundleIdentifier?.lowercased() == q }
            ?? apps.first { ($0.localizedName?.lowercased().contains(q) ?? false) }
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

    static func windows() -> String {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return "Não foi possível listar as janelas."
        }
        var lines: [String] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let owner = w[kCGWindowOwnerName as String] as? String,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                  rect.width > 40, rect.height > 40 else { continue }
            let title = (w[kCGWindowName as String] as? String) ?? ""
            lines.append("\(owner)\(title.isEmpty ? "" : " — \"\(title)\"") \(AX.describe(rect))")
        }
        return lines.isEmpty ? "Nenhuma janela visível." : lines.joined(separator: "\n")
    }

    /// Abre o app ou traz para frente se já estiver aberto.
    static func open(_ name: String) throws -> String {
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
        return "Abri/trouxe para frente: \(name)"
    }
}
