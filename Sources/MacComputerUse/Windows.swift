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

    static func action(app name: String?, title: String?, id: Int?, action: String, frame: CGRect?) async throws -> String {
        try Input.requireAccessibility()
        let info = try WindowList.find(app: name, title: title, id: id)
        let a = NSRunningApplication(processIdentifier: info.pid)
        var element = WindowList.element(for: info)
        if element == nil, action == "focus" || action == "restore" {
            // A acessibilidade só enxerga o Space atual: ativar o app troca para o Space dele.
            WindowList.raise(info)
            for _ in 0..<30 where element == nil {
                try await Task.sleep(nanoseconds: 50_000_000)
                element = WindowList.element(for: info)
            }
        }
        guard let w = element else {
            throw ToolError("\(info.label) (#\(info.id)) está em outro Space ou não é acessível. Use action=focus antes.")
        }
        let label = "\"\(AX.string(w, "AXTitle") ?? a?.localizedName ?? "janela")\""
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
            if (AX.attr(w, "AXMinimized") as? Bool) == true {
                _ = AXUIElementSetAttributeValue(w, "AXMinimized" as CFString, kCFBooleanFalse)
            }
            WindowList.raise(info)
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
        try await Task.sleep(nanoseconds: 150_000_000)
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
                    ?? list.first(where: { Text.same(title($0), q) })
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

    /// Cola o texto e devolve o que o usuário tinha copiado.
    static func paste(_ text: String) async throws {
        let (saved, mine) = await MainActor.run { () -> ([[String: Data]], Int) in
            let pb = NSPasteboard.general
            let saved = (pb.pasteboardItems ?? []).map { item in
                Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t.rawValue, $0) } })
            }
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            // Gerenciadores de área de transferência ignoram itens com esta marca.
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pb.writeObjects([item])
            return (saved, pb.changeCount)
        }
        var failure: Error?
        do {
            try AppState.shared.checkPaused()
            try Input.pressCombo("cmd+v")
            try await Task.sleep(nanoseconds: 500_000_000)      // o app lê a área de transferência depois do atalho
        } catch { failure = error }
        await MainActor.run {
            let pb = NSPasteboard.general
            guard pb.changeCount == mine else { return }        // alguém copiou outra coisa nesse meio-tempo
            pb.clearContents()
            let items = saved.map { types -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (t, d) in types { item.setData(d, forType: NSPasteboard.PasteboardType(t)) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
        if let failure { throw failure }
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
