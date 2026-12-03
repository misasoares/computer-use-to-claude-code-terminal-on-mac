import AppKit
import ApplicationServices

/// Árvore de acessibilidade: permite achar botões e campos pelo nome em vez de pela imagem.
enum AX {
    private static let lock = NSLock()
    private static var cache: [Int: AXUIElement] = [:]

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuButton", "AXLink", "AXComboBox", "AXSlider", "AXMenuItem", "AXMenuBarItem", "AXTab",
        "AXSearchField", "AXIncrementor", "AXDisclosureTriangle", "AXCell", "AXRow", "AXSwitch",
        "AXSecureTextField", "AXDockItem",
    ]

    static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ e: AXUIElement, _ name: String) -> String? {
        guard let v = attr(e, name) else { return nil }
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, "AXPosition"), let s = attr(e, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// "@(x,y)" no espaço do último screenshot, ou "@g(x,y)" em pontos globais.
    static func describe(_ r: CGRect) -> String {
        let c = CGPoint(x: r.midX, y: r.midY)
        let size = "\(Int(r.width))x\(Int(r.height))"
        if let s = AppState.shared.toShot(c) {
            return "@(\(Int(s.x)),\(Int(s.y))) \(size)"
        }
        return "@g(\(Int(c.x)),\(Int(c.y))) \(size)"
    }

    private static func clean(_ s: String, _ max: Int = 80) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'")
        return one.count > max ? String(one.prefix(max)) + "…" : one
    }

    private struct Walk {
        var lines: [String] = []
        var count = 0
        var nextID: Int
        var truncated = false
        let maxNodes: Int
        let maxDepth: Int
        var found: [Int: AXUIElement] = [:]
    }

    static func tree(app name: String?, maxNodes: Int, maxDepth: Int, includeMenuBar: Bool) throws -> String {
        try Input.requireAccessibility()
        let app: NSRunningApplication
        if let name, !name.isEmpty {
            guard let a = Apps.findRunning(name) else { throw ToolError("App \"\(name)\" não está aberto. Veja list_apps.") }
            app = a
        } else {
            guard let a = NSWorkspace.shared.frontmostApplication else { throw ToolError("Nenhum app em foco.") }
            app = a
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 3)
        // Electron e Chromium só expõem a árvore com isso ligado.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        lock.lock(); let startID = (cache.keys.max() ?? 0) + 1; lock.unlock()
        var w = Walk(nextID: startID, maxNodes: maxNodes, maxDepth: maxDepth)
        w.lines.append("App: \(app.localizedName ?? "?") (pid \(app.processIdentifier))")

        let windows = (attr(root, "AXWindows") as? [AXUIElement]) ?? []
        if windows.isEmpty { w.lines.append("(sem janelas acessíveis)") }
        for win in windows { walk(win, depth: 0, raw: 0, &w) }
        if includeMenuBar, let bar = attr(root, "AXMenuBar") { walk(bar as! AXUIElement, depth: 0, raw: 0, &w) }

        lock.lock(); cache.merge(w.found) { $1 }; lock.unlock()
        if w.truncated { w.lines.append("… (cortado em \(maxNodes) nós; aumente max_nodes ou max_depth)") }
        return w.lines.joined(separator: "\n")
    }

    private static func walk(_ e: AXUIElement, depth: Int, raw: Int, _ w: inout Walk) {
        if raw > 80 { return }
        if w.count >= w.maxNodes || depth > w.maxDepth { w.truncated = true; return }
        let role = string(e, "AXRole") ?? "?"
        let subrole = string(e, "AXSubrole")
        let title = string(e, "AXTitle")
        let desc = string(e, "AXDescription")
        let value = role == "AXSecureTextField" ? nil : string(e, "AXValue")
        let placeholder = string(e, "AXPlaceholderValue")
        let enabled = (attr(e, "AXEnabled") as? Bool) ?? true

        let interesting = interactiveRoles.contains(role) || role == "AXWindow" || role == "AXSheet" || role == "AXDialog"
            || title != nil || desc != nil || value != nil
        var next = depth
        if interesting {
            let id = w.nextID
            w.nextID += 1
            w.count += 1
            w.found[id] = e
            var line = String(repeating: "  ", count: depth) + "[\(id)] \(role.replacingOccurrences(of: "AX", with: ""))"
            if let subrole, subrole != "AXUnknown" { line += "/\(subrole.replacingOccurrences(of: "AX", with: ""))" }
            if let title { line += " \"\(clean(title))\"" }
            if let desc, desc != title { line += " desc=\"\(clean(desc))\"" }
            if let value, value != title { line += " valor=\"\(clean(value))\"" }
            if let placeholder { line += " placeholder=\"\(clean(placeholder, 40))\"" }
            if !enabled { line += " (desativado)" }
            if let f = frame(e), f.width > 0, f.height > 0 { line += " " + describe(f) }
            w.lines.append(line)
            next = depth + 1
        }
        for child in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] {
            walk(child, depth: next, raw: raw + 1, &w)
            if w.count >= w.maxNodes { w.truncated = true; return }
        }
    }

    static func perform(id: Int, action: String, value: String?) throws -> String {
        try Input.requireAccessibility()
        lock.lock(); let el = cache[id]; lock.unlock()
        guard let e = el else { throw ToolError("Elemento [\(id)] não está no cache. Rode ax_tree de novo.") }
        if let f = frame(e), f.width > 0 {
            Overlay.shared.ripple(at: CGPoint(x: f.midX, y: f.midY))
        }
        let result: AXError
        switch action {
        case "press": result = AXUIElementPerformAction(e, "AXPress" as CFString)
        case "show_menu": result = AXUIElementPerformAction(e, "AXShowMenu" as CFString)
        case "focus": result = AXUIElementSetAttributeValue(e, "AXFocused" as CFString, kCFBooleanTrue)
        case "raise": result = AXUIElementPerformAction(e, "AXRaise" as CFString)
        case "set_value":
            guard let value else { throw ToolError("set_value precisa de value.") }
            result = AXUIElementSetAttributeValue(e, "AXValue" as CFString, value as CFString)
        default: throw ToolError("Ação desconhecida: \(action).")
        }
        guard result == .success else {
            throw ToolError("A ação \(action) em [\(id)] falhou (AXError \(result.rawValue)). Tente clicar pelas coordenadas.")
        }
        return "OK: \(action) em [\(id)]"
    }
}
