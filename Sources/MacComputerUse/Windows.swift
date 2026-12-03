import AppKit
import ApplicationServices

/// Janelas e menus pela acessibilidade: funcionam mesmo quando o conteúdo do app é desenhado à mão,
/// porque a moldura da janela e a barra de menu do macOS são nativas.
enum WindowControl {
    private static func app(_ name: String?) throws -> NSRunningApplication {
        if let name, !name.isEmpty {
            guard let a = Apps.findRunning(name) else { throw ToolError("App \"\(name)\" não está aberto. Veja list_apps.") }
            return a
        }
        guard let a = NSWorkspace.shared.frontmostApplication else { throw ToolError("Nenhum app em foco.") }
        return a
    }

    private static func appElement(_ a: NSRunningApplication) -> AXUIElement {
        let e = AXUIElementCreateApplication(a.processIdentifier)
        AXUIElementSetMessagingTimeout(e, 3)
        return e
    }

    private static func window(of a: NSRunningApplication, title: String?) throws -> AXUIElement {
        let root = appElement(a)
        let windows = (AX.attr(root, "AXWindows") as? [AXUIElement]) ?? []
        if let title, !title.isEmpty {
            let q = title.lowercased()
            if let w = windows.first(where: { (AX.string($0, "AXTitle") ?? "").lowercased().contains(q) }) { return w }
            let titles = windows.compactMap { AX.string($0, "AXTitle") }.map { "\"\($0)\"" }.joined(separator: ", ")
            throw ToolError("Nenhuma janela com título contendo \"\(title)\". Janelas: \(titles.isEmpty ? "nenhuma" : titles)")
        }
        if let main = AX.attr(root, "AXMainWindow"), CFGetTypeID(main) == AXUIElementGetTypeID() { return main as! AXUIElement }
        if let focused = AX.attr(root, "AXFocusedWindow"), CFGetTypeID(focused) == AXUIElementGetTypeID() { return focused as! AXUIElement }
        guard let first = windows.first else { throw ToolError("\(a.localizedName ?? "O app") não tem janelas acessíveis.") }
        return first
    }

    static func action(app name: String?, title: String?, action: String, frame: CGRect?) throws -> String {
        try Input.requireAccessibility()
        let a = try app(name)
        let w = try window(of: a, title: title)
        let label = "\"\(AX.string(w, "AXTitle") ?? a.localizedName ?? "janela")\""
        func check(_ r: AXError, _ what: String) throws {
            guard r == .success else { throw ToolError("Não consegui \(what) (AXError \(r.rawValue)). A janela pode não permitir.") }
        }
        switch action {
        case "move_resize":
            guard let f = frame else { throw ToolError("move_resize precisa de x, y, width e height (pontos globais).") }
            var origin = f.origin, size = f.size
            // Tamanho, posição e tamanho de novo: alguns apps limitam o tamanho pela tela em que a janela está.
            try check(AXUIElementSetAttributeValue(w, "AXSize" as CFString, AXValueCreate(.cgSize, &size)!), "redimensionar")
            try check(AXUIElementSetAttributeValue(w, "AXPosition" as CFString, AXValueCreate(.cgPoint, &origin)!), "mover")
            _ = AXUIElementSetAttributeValue(w, "AXSize" as CFString, AXValueCreate(.cgSize, &size)!)
        case "focus":
            _ = AXUIElementPerformAction(w, "AXRaise" as CFString)
            _ = try? Apps.open(a.bundleIdentifier ?? a.localizedName ?? "")
        case "minimize":
            try check(AXUIElementSetAttributeValue(w, "AXMinimized" as CFString, kCFBooleanTrue), "minimizar")
        case "restore":
            try check(AXUIElementSetAttributeValue(w, "AXMinimized" as CFString, kCFBooleanFalse), "restaurar")
        case "fullscreen":
            let current = (AX.attr(w, "AXFullScreen") as? Bool) ?? false
            try check(AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, (!current) as CFBoolean), "alternar tela cheia")
        case "close":
            guard let button = AX.attr(w, "AXCloseButton"), CFGetTypeID(button) == AXUIElementGetTypeID() else {
                throw ToolError("A janela não tem botão de fechar acessível.")
            }
            try check(AXUIElementPerformAction(button as! AXUIElement, "AXPress" as CFString), "fechar")
            return "Fechei \(label)."
        default:
            throw ToolError("Ação desconhecida: \(action).")
        }
        usleep(150_000)
        let f = AX.frame(w).map { "x=\(Int($0.minX)) y=\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)) (global)" } ?? "?"
        return "OK: \(action) em \(label). Moldura agora: \(f)"
    }

    // MARK: Menu

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        (AX.attr(e, "AXChildren") as? [AXUIElement]) ?? []
    }

    /// Itens de um menu: a barra, um item da barra (entra no AXMenu filho) ou um item com submenu.
    private static func items(of e: AXUIElement) -> [AXUIElement] {
        let kids = children(e)
        if kids.count == 1, AX.string(kids[0], "AXRole") == "AXMenu" { return children(kids[0]) }
        return kids
    }

    private static func shortcut(_ e: AXUIElement) -> String? {
        guard let char = AX.string(e, "AXMenuItemCmdChar") else { return nil }
        let mods = (AX.attr(e, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue ?? 0
        var s = ""
        if mods & 4 != 0 { s += "⌃" }
        if mods & 2 != 0 { s += "⌥" }
        if mods & 1 != 0 { s += "⇧" }
        if mods & 8 == 0 { s += "⌘" }
        return s + char
    }

    private static func describe(_ list: [AXUIElement]) -> String {
        list.compactMap { e -> String? in
            guard let t = AX.string(e, "AXTitle"), !t.isEmpty else { return nil }
            var line = "• \(t)"
            if let k = shortcut(e) { line += "  [\(k)]" }
            if items(of: e).count > 0, AX.string(e, "AXRole") != "AXMenuBarItem" { line += "  ▸" }
            if (AX.attr(e, "AXEnabled") as? Bool) == false { line += "  (desativado)" }
            return line
        }.joined(separator: "\n")
    }

    /// Navega pela barra de menu. select=false lista os itens do último nível.
    static func menu(app name: String?, path: [String], select: Bool) throws -> String {
        try Input.requireAccessibility()
        let a = try app(name)
        guard let barObj = AX.attr(appElement(a), "AXMenuBar"), CFGetTypeID(barObj) == AXUIElementGetTypeID() else {
            throw ToolError("\(a.localizedName ?? "O app") não expõe barra de menu.")
        }
        var node = barObj as! AXUIElement
        var trail: [String] = []
        for name in path {
            let list = items(of: node)
            let q = name.lowercased().replacingOccurrences(of: "...", with: "…")
            func title(_ e: AXUIElement) -> String { (AX.string(e, "AXTitle") ?? "").lowercased() }
            guard let match = list.first(where: { title($0) == q })
                    ?? list.first(where: { title($0).hasPrefix(q) })
                    ?? list.first(where: { title($0).contains(q) }) else {
                throw ToolError("Não achei \"\(name)\" em \(trail.isEmpty ? "barra de menu" : trail.joined(separator: " › ")). Opções:\n\(describe(list))")
            }
            node = match
            trail.append(AX.string(match, "AXTitle") ?? name)
        }
        let where_ = "\(a.localizedName ?? "") › \(trail.joined(separator: " › "))"
        if !select || path.isEmpty {
            let list = items(of: node)
            if list.isEmpty {
                let key = shortcut(node).map { " Atalho: \($0)." } ?? ""
                return "\(where_) é um item final (sem submenu).\(key) Use action=select para acionar."
            }
            return "Menu \(where_):\n\(describe(list))"
        }
        if (AX.attr(node, "AXEnabled") as? Bool) == false { throw ToolError("\(where_) está desativado.") }
        let r = AXUIElementPerformAction(node, "AXPress" as CFString)
        guard r == .success else { throw ToolError("Falhou ao acionar \(where_) (AXError \(r.rawValue)).") }
        return "Acionei \(where_)."
    }
}

enum Clipboard {
    static func read() async -> (text: String, image: CGImage?) {
        await MainActor.run {
            let pb = NSPasteboard.general
            var parts: [String] = []
            if let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
                parts.append("Arquivos:\n" + files.map(\.path).joined(separator: "\n"))
            }
            if let s = pb.string(forType: .string) {
                parts.append(s.count > 20_000 ? String(s.prefix(20_000)) + "\n… (cortado, \(s.count) caracteres)" : s)
            }
            var image: CGImage?
            if let img = NSImage(pasteboard: pb) {
                var rect = CGRect(origin: .zero, size: img.size)
                image = img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
                parts.append("(imagem \(Int(img.size.width))x\(Int(img.size.height)))")
            }
            return (parts.isEmpty ? "Área de transferência vazia." : parts.joined(separator: "\n\n"), image)
        }
    }

    static func write(text: String?, imagePath: String?) async throws -> String {
        if let imagePath {
            let path = (imagePath as NSString).expandingTildeInPath
            guard let img = NSImage(contentsOfFile: path) else { throw ToolError("Não consegui abrir a imagem \(path).") }
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([img])
            }
            return "Copiei a imagem \(path)."
        }
        guard let text else { throw ToolError("Passe text ou image_path.") }
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        return "Copiei \(text.count) caractere(s)."
    }
}
