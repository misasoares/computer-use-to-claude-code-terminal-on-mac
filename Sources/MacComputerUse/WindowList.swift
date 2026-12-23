import AppKit
import ApplicationServices

struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let owner: String
    let title: String
    let bounds: CGRect
    let layer: Int
    let alpha: Double
    let onScreen: Bool

    var label: String { title.isEmpty ? owner : "\(owner) — \(title)" }
}

/// Janelas pelo WindowServer (todas as telas e Spaces), na ordem da frente para trás.
enum WindowList {
    private static func parse(_ w: [String: Any]) -> WindowInfo? {
        guard let id = w[kCGWindowNumber as String] as? CGWindowID,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
        return WindowInfo(id: id, pid: pid,
                          owner: (w[kCGWindowOwnerName as String] as? String) ?? "?",
                          title: (w[kCGWindowName as String] as? String) ?? "",
                          bounds: rect,
                          layer: (w[kCGWindowLayer as String] as? Int) ?? 0,
                          alpha: (w[kCGWindowAlpha as String] as? Double) ?? 1,
                          onScreen: (w[kCGWindowIsOnscreen as String] as? Bool) ?? false)
    }

    static func onScreen() -> [WindowInfo] {
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        return (raw ?? []).compactMap(parse)
    }

    /// Janelas de conteúdo: as visíveis primeiro, depois as com título em outro Space ou minimizadas.
    static func content() -> [WindowInfo] {
        func usable(_ w: WindowInfo) -> Bool { w.layer == 0 && w.bounds.width > 40 && w.bounds.height > 40 && w.pid != getpid() }
        let visible = onScreen().filter(usable)
        let ids = Set(visible.map(\.id))
        let raw = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        let hidden = (raw ?? []).compactMap(parse).filter {
            usable($0) && !ids.contains($0.id) && !$0.title.isEmpty && $0.alpha > 0 && $0.bounds.width > 100 && $0.bounds.height > 100
        }
        return visible + hidden
    }

    static func one(_ id: CGWindowID) -> WindowInfo? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.compactMap(parse).first { $0.id == id }
    }

    /// Janela principal do app em foco.
    static func front() -> WindowInfo? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return onScreen().first { $0.pid == pid && $0.layer == 0 && $0.bounds.width > 40 && $0.bounds.height > 40 }
    }

    // MARK: Busca

    /// Escolhe a janela pelo app e pelo título. pids: processos que casam com o app, do melhor para o pior.
    static func pick(_ list: [WindowInfo], app: String?, pids: [pid_t], title: String?, frontPID: pid_t?) -> WindowInfo? {
        var pool = list
        if let app, !app.isEmpty {
            let q = Text.key(app)
            pool = list.filter { pids.contains($0.pid) }
            if pool.isEmpty { pool = list.filter { Text.key($0.owner).contains(q) } }
        } else if title == nil || title!.isEmpty {
            pool = list.filter { $0.pid == frontPID }
        } else {
            // Só com título: prefere o app em foco, mas aceita qualquer um.
            pool = list.filter { $0.pid == frontPID } + list.filter { $0.pid != frontPID }
        }
        guard let title, !title.isEmpty else { return pool.first }
        return pool.first { Text.same($0.title, title) } ?? pool.first { Text.contains($0.title, title) }
    }

    static func find(app: String?, title: String?, id: Int? = nil) throws -> WindowInfo {
        if let id {
            guard id > 0, id <= Int(UInt32.max), let w = one(CGWindowID(id)) else {
                throw ToolError("A janela #\(id) não existe mais. Veja list_windows.")
            }
            return w
        }
        let list = content()
        let pids = app.map { Apps.findAll($0).map(\.processIdentifier) } ?? []
        if let w = pick(list, app: app, pids: pids, title: title,
                        frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier) { return w }

        let what = (app.map { " de \"\($0)\"" } ?? "") + (title.map { " com título contendo \"\($0)\"" } ?? "")
        var same = list
        if let app, !app.isEmpty {
            same = list.filter { pids.contains($0.pid) || Text.key($0.owner).contains(Text.key(app)) }
        }
        let options = (same.isEmpty ? list : same).prefix(15).map(line).joined(separator: "\n")
        let hint = same.isEmpty ? "O app não tem janelas (ou não está aberto). Janelas que existem:" : "Janelas que existem:"
        throw ToolError("Não achei janela\(what). \(hint)\n\(options.isEmpty ? "(nenhuma)" : options)")
    }

    static func line(_ w: WindowInfo) -> String {
        "#\(w.id) \(w.owner)\(w.title.isEmpty ? "" : " — \"\(w.title)\"") \(AX.describe(w.bounds))\(w.onScreen ? "" : " (minimizada ou em outro Space)")"
    }

    // MARK: Alcance do clique

    /// Janela de outra pilha que receberia o clique no lugar de `target`. nil = o ponto está livre.
    static func covering(_ p: CGPoint, target: CGWindowID, in list: [WindowInfo], own: pid_t) -> WindowInfo? {
        // Camadas 20+ são Dock, barra de menu, menus abertos e overlays do sistema.
        let top = list.first { $0.pid != own && (0..<20).contains($0.layer) && $0.alpha > 0.05 && $0.bounds.contains(p) }
        guard let top, top.id != target else { return nil }
        return top
    }

    /// Garante que um clique em p caia na janela capturada, trazendo-a para frente se preciso.
    static func ensureReachable(_ p: CGPoint, window id: CGWindowID) async throws {
        guard let w = one(id) else { throw ToolError("A janela capturada fechou. Tire um novo screenshot.") }
        func state() -> (visible: Bool, cover: WindowInfo?) {
            let list = onScreen()
            return (list.contains { $0.id == id }, covering(p, target: id, in: list, own: getpid()))
        }
        func inFocus() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid }
        var s = state()
        if s.visible, s.cover == nil, inFocus() { return }
        raise(w)
        for i in 0..<20 {
            try await Task.sleep(nanoseconds: 50_000_000)
            s = state()
            // Apps de barra de menu podem nunca assumir o foco: depois de 0,5 s basta estar alcançável.
            if s.visible, s.cover == nil, inFocus() || i >= 10 {
                // O foco muda no sistema um pouco antes de o app aceitar eventos.
                try await Task.sleep(nanoseconds: 120_000_000)
                return
            }
        }
        guard s.visible else {
            throw ToolError("Não consegui trazer \"\(w.label)\" para frente (minimizada ou em outro Space). Use window_action restore ou focus.")
        }
        // Diálogo ou painel do próprio app por cima: o clique é nele mesmo.
        if let c = s.cover, c.pid != w.pid {
            throw ToolError("Não cliquei: \"\(c.label)\" (#\(c.id)) está por cima de \"\(w.label)\" nesse ponto. Feche ou mova essa janela, ou use space=\"global\" para clicar assim mesmo.")
        }
    }

    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    /// API privada, mas estável há anos: liga o elemento de acessibilidade ao ID da janela.
    private static let getWindow: GetWindowFn? = {
        guard let s = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(s, to: GetWindowFn.self)
    }()

    static func id(of e: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard let getWindow, getWindow(e, &id) == .success, id != 0 else { return nil }
        return id
    }

    static func element(for w: WindowInfo) -> AXUIElement? {
        let root = AXUIElementCreateApplication(w.pid)
        AXUIElementSetMessagingTimeout(root, 3)
        let windows = (AX.attr(root, "AXWindows") as? [AXUIElement]) ?? []
        return windows.first { id(of: $0) == w.id }
            ?? (getWindow == nil ? windows.first { AX.string($0, "AXTitle") == w.title } : nil)
    }

    static func raise(_ w: WindowInfo) {
        if let e = element(for: w) { AXUIElementPerformAction(e, "AXRaise" as CFString) }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(w.pid), "AXFrontmost" as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: w.pid)?.activate()
    }
}

/// Comparação de texto sem diferenciar maiúsculas e acentos.
enum Text {
    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    static func range(of q: String, in s: String) -> Range<String.Index>? { s.range(of: q, options: options) }
    static func contains(_ s: String, _ q: String) -> Bool { range(of: q, in: s) != nil }
    static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines)
            .compare(b.trimmingCharacters(in: .whitespacesAndNewlines), options: options) == .orderedSame
    }

    /// Chave para nomes de app: "Unreal Editor" e "UnrealEditor" ficam iguais.
    static func key(_ s: String) -> String {
        s.folding(options: options, locale: nil).filter { !$0.isWhitespace }
    }
}
