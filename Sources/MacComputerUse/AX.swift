import AppKit
import ApplicationServices

/// Árvore de acessibilidade: permite achar botões e campos pelo nome em vez de pela imagem.
enum AX {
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

    // MARK: Leitura

    struct Node {
        let role: String
        let subrole, title, desc, value, placeholder: String?
        let enabled: Bool
        let frame: CGRect?
        let children: [AXUIElement]

        var interactive: Bool { interactiveRoles.contains(role) }
        var texts: [String] { [title, desc, value, placeholder].compactMap { $0 } }
    }

    private static let nodeAttributes = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXPlaceholderValue",
                                         "AXEnabled", "AXPosition", "AXSize", "AXChildren"]

    /// Lê tudo de um elemento numa ida só ao app (uma por atributo é várias vezes mais lento).
    static func node(_ e: AXUIElement) -> Node {
        var raw: CFArray?
        AXUIElementCopyMultipleAttributeValues(e, nodeAttributes as CFArray, AXCopyMultipleAttributeOptions(), &raw)
        let v = (raw as? [AnyObject]) ?? []
        func at(_ i: Int) -> AnyObject? { i < v.count ? v[i] : nil }
        func str(_ i: Int) -> String? {
            if let s = at(i) as? String { return s.isEmpty ? nil : s }
            return (at(i) as? NSNumber)?.stringValue
        }
        var frame: CGRect?
        if let p = at(7), let s = at(8), CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
            var pt = CGPoint.zero, sz = CGSize.zero
            // Atributo ausente vem como AXValue do tipo erro: a leitura devolve false.
            if AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) {
                frame = CGRect(origin: pt, size: sz)
            }
        }
        let role = str(0) ?? "?"
        return Node(role: role, subrole: str(1), title: str(2), desc: str(3),
                    value: role == "AXSecureTextField" || str(1) == "AXSecureTextField" ? nil : str(4),
                    placeholder: str(5), enabled: (at(6) as? Bool) ?? true, frame: frame,
                    children: (at(9) as? [AXUIElement]) ?? [])
    }

    private static func line(_ id: Int, _ n: Node) -> String {
        var line = "[\(id)] \(n.role.replacingOccurrences(of: "AX", with: ""))"
        if let subrole = n.subrole, subrole != "AXUnknown" { line += "/\(subrole.replacingOccurrences(of: "AX", with: ""))" }
        if let title = n.title { line += " \"\(clean(title))\"" }
        if let desc = n.desc, desc != n.title { line += " desc=\"\(clean(desc))\"" }
        if let value = n.value, value != n.title { line += " valor=\"\(clean(value))\"" }
        if let placeholder = n.placeholder { line += " placeholder=\"\(clean(placeholder, 40))\"" }
        if !n.enabled { line += " (desativado)" }
        if let f = n.frame, f.width > 0, f.height > 0 { line += " " + describe(f) }
        return line
    }

    private static let enabledLock = NSLock()
    private static var webEnabled: Set<pid_t> = []

    /// Raiz do app, com a árvore ligada em Electron e Chromium (eles só a montam quando pedida).
    private static func root(_ pid: pid_t) -> AXUIElement {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 3)
        let supported = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        if supported, enabledLock.withLock({ webEnabled.insert(pid).inserted }) {
            usleep(400_000)     // primeira vez: a árvore é montada em segundo plano
        }
        return root
    }

    /// Percorre a árvore. visit devolve true se o nó conta como um nível; stop encerra.
    private static func walk(_ e: AXUIElement, depth: Int, raw: Int, stop: () -> Bool,
                             visit: (AXUIElement, Node, Int) -> Bool) {
        if raw > 80 || stop() { return }
        let n = node(e)
        let next = visit(e, n, depth) ? depth + 1 : depth
        for child in n.children {
            if stop() { return }
            walk(child, depth: next, raw: raw + 1, stop: stop, visit: visit)
        }
    }

    static func tree(app name: String?, title: String?, query: String?, role: String?,
                     maxNodes: Int, maxDepth: Int, includeMenuBar: Bool) throws -> String {
        try Input.requireAccessibility()
        let app: NSRunningApplication
        if let name, !name.isEmpty {
            guard let a = Apps.findRunning(name) else { throw ToolError("App \"\(name)\" não está aberto. Veja list_apps.") }
            app = a
        } else {
            guard let a = NSWorkspace.shared.frontmostApplication else { throw ToolError("Nenhum app em foco.") }
            app = a
        }
        let root = root(app.processIdentifier)
        var lines = ["App: \(app.localizedName ?? "?") (pid \(app.processIdentifier))"]
        var roots = (attr(root, "AXWindows") as? [AXUIElement]) ?? []
        if let title, !title.isEmpty {
            roots = roots.filter { Text.contains(string($0, "AXTitle") ?? "", title) }
            if roots.isEmpty { throw ToolError("Nenhuma janela de \(app.localizedName ?? "?") com título contendo \"\(title)\".") }
        }
        if roots.isEmpty { lines.append("(sem janelas acessíveis neste Space)") }
        if includeMenuBar, let bar = attr(root, "AXMenuBar") { roots.append(bar as! AXUIElement) }

        let session = Session.current
        let filtering = query != nil || role != nil
        let wantedRole = role.map { Text.key($0.replacingOccurrences(of: "AX", with: "")) }
        var count = 0, visited = 0
        var truncated = false
        let deadline = Date().addingTimeInterval(15)
        for r in roots {
            walk(r, depth: 0, raw: 0, stop: {
                if count >= maxNodes || visited >= 20_000 || Date() > deadline { truncated = true }
                return truncated
            }, visit: { e, n, depth in
                visited += 1
                if depth > maxDepth { return false }
                let known = n.interactive || ["AXWindow", "AXSheet", "AXDialog"].contains(n.role)
                    || n.title != nil || n.desc != nil || n.value != nil
                guard known else { return false }
                if let query, !n.texts.contains(where: { Text.contains($0, query) }) { return true }
                if let wantedRole, Text.key(n.role.replacingOccurrences(of: "AX", with: "")) != wantedRole { return true }
                count += 1
                lines.append((filtering ? "" : String(repeating: "  ", count: depth)) + line(session.register(e), n))
                return true
            })
        }
        if filtering, count == 0 { lines.append("Nada encontrado com esse filtro.") }
        if truncated { lines.append("… (cortado em \(count) nós; filtre com query ou role, ou aumente max_nodes)") }
        return lines.joined(separator: "\n")
    }

    /// Elementos de um app que contêm o texto, dentro da área dada. Desiste em ~2 s (páginas web enormes).
    static func candidates(pid: pid_t, window: CGWindowID?, text: String, area: CGRect) -> [TextCandidate] {
        guard AXIsProcessTrusted() else { return [] }
        var roots = (attr(root(pid), "AXWindows") as? [AXUIElement]) ?? []
        if let window {
            let same = roots.filter { WindowList.id(of: $0) == window }
            if !same.isEmpty { roots = same }
        }
        var out: [TextCandidate] = []
        let deadline = Date().addingTimeInterval(2)
        for r in roots {
            walk(r, depth: 0, raw: 0, stop: { Date() > deadline || out.count >= 60 }, visit: { _, n, _ in
                guard !["AXWindow", "AXSheet", "AXDialog"].contains(n.role), n.enabled,
                      let f = n.frame, f.width > 1, f.height > 1, area.contains(CGPoint(x: f.midX, y: f.midY)),
                      let hit = n.texts.first(where: { Text.contains($0, text) }) else { return true }
                out.append(TextCandidate(label: clean(hit), rect: f, exact: n.texts.contains { Text.same($0, text) },
                                         interactive: n.interactive, source: n.role.replacingOccurrences(of: "AX", with: "")))
                return true
            })
        }
        return out
    }

    static func perform(id: Int, action: String, value: String?) throws -> String {
        try Input.requireAccessibility()
        guard let e = Session.current.element(id) else { throw ToolError("Elemento [\(id)] não está no cache. Rode ax_tree de novo.") }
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
            // Controles numéricos (slider, checkbox) só aceitam número.
            if attr(e, "AXValue") is NSNumber, let n = Double(value.replacingOccurrences(of: ",", with: ".")) {
                result = AXUIElementSetAttributeValue(e, "AXValue" as CFString, n as CFNumber)
            } else {
                result = AXUIElementSetAttributeValue(e, "AXValue" as CFString, value as CFString)
            }
        default: throw ToolError("Ação desconhecida: \(action).")
        }
        guard result == .success else {
            throw ToolError("A ação \(action) em [\(id)] falhou (AXError \(result.rawValue)). Tente clicar pelas coordenadas.")
        }
        return "OK: \(action) em [\(id)]"
    }
}
