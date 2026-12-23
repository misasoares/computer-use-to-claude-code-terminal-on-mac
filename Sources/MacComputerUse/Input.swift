import Foundation
import CoreGraphics
import ApplicationServices

enum Input {
    private static let source = CGEventSource(stateID: .hidSystemState)

    // Estado do que está segurado (para arrastos longos, jogos e para soltar tudo na pausa).
    private static let lock = NSLock()
    private static var heldKeys: [CGKeyCode] = []
    private static var heldButtons: Set<String> = []
    private static var heldFlags: CGEventFlags = []
    private static var holder: String?      // sessão que está segurando

    static var isHolding: Bool { lock.withLock { !heldKeys.isEmpty || !heldButtons.isEmpty } }
    static var isHoldingButton: Bool { lock.withLock { !heldButtons.isEmpty } }

    /// Com teclas ou botões presos por uma sessão, o clique de outra viraria arrasto ou atalho.
    static func requireNotHeldByOther() throws {
        let id = Session.current.id
        if isHolding, lock.withLock({ holder }) != id {
            throw ToolError("Outra sessão do Claude está segurando teclas ou botões. Espere ela soltar ou use release_all.")
        }
    }

    static func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: !Config.isTestInstance] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            throw ToolError("Sem permissão de Acessibilidade. Libere \"Mac Computer Use\" em Ajustes do Sistema > Privacidade e Segurança > Acessibilidade.")
        }
    }

    static var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private static var currentFlags: CGEventFlags {
        lock.lock(); defer { lock.unlock() }
        return heldFlags
    }

    // MARK: Mouse

    struct ButtonEvents {
        let down: CGEventType, up: CGEventType, drag: CGEventType, button: CGMouseButton
    }

    static func buttonEvents(_ name: String) -> ButtonEvents {
        switch name {
        case "right": return ButtonEvents(down: .rightMouseDown, up: .rightMouseUp, drag: .rightMouseDragged, button: .right)
        case "middle": return ButtonEvents(down: .otherMouseDown, up: .otherMouseUp, drag: .otherMouseDragged, button: .center)
        default: return ButtonEvents(down: .leftMouseDown, up: .leftMouseUp, drag: .leftMouseDragged, button: .left)
        }
    }

    private static func post(_ type: CGEventType, at p: CGPoint, button: CGMouseButton = .left,
                             flags: CGEventFlags = [], clickState: Int64? = nil, delta: CGPoint? = nil) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.flags = flags.union(currentFlags)
        if let clickState { e.setIntegerValueField(.mouseEventClickState, value: clickState) }
        if let delta {
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y))
        }
        e.post(tap: .cghidEventTap)
    }

    /// Com botão segurado (mouse_down), mover vira arrastar.
    private static func moveEvent() -> (CGEventType, CGMouseButton) {
        lock.lock(); let held = heldButtons; lock.unlock()
        for name in ["left", "right", "middle"] where held.contains(name) {
            let b = buttonEvents(name)
            return (b.drag, b.button)
        }
        return (.mouseMoved, .left)
    }

    static func move(to p: CGPoint) throws {
        let (type, button) = moveEvent()
        try glide(to: p, type: type, button: button)
    }

    /// Desliza o cursor até p numa curva leve, com aceleração e frenagem.
    /// Sem animação (desligada no menu) e sem duração explícita, o cursor vai direto.
    static func glide(to p: CGPoint, type: CGEventType, button: CGMouseButton = .left,
                      flags: CGEventFlags = [], duration: Double? = nil) throws {
        try AppState.shared.checkPaused()
        let start = cursor
        let dist = hypot(p.x - start.x, p.y - start.y)
        guard dist > 3, Overlay.enabled || duration != nil else {
            post(type, at: p, button: button, flags: flags)
            return
        }
        let total = duration ?? min(0.22, max(0.08, 0.06 + Double(dist) / 8000))
        let steps = max(8, Int(total * 120))
        // Ponto de controle deslocado na perpendicular: trajetória levemente curva, como a mão.
        // Com duração explícita (arrasto preciso) a trajetória é reta.
        let mid = CGPoint(x: (start.x + p.x) / 2, y: (start.y + p.y) / 2)
        let bend = duration == nil ? min(60, dist * 0.08) * (Bool.random() ? 1 : -1) : 0
        let ctrl = CGPoint(x: mid.x - (p.y - start.y) / dist * bend, y: mid.y + (p.x - start.x) / dist * bend)
        let stepDelay = useconds_t(total / Double(steps) * 1_000_000)
        var last = start
        for i in 1...steps {
            try AppState.shared.checkPaused()
            let t = CGFloat(i) / CGFloat(steps)
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2   // easeInOutCubic
            let u = 1 - e
            let q = i == steps ? p : CGPoint(x: u * u * start.x + 2 * u * e * ctrl.x + e * e * p.x,
                                             y: u * u * start.y + 2 * u * e * ctrl.y + e * e * p.y)
            post(type, at: q, button: button, flags: flags,
                 delta: CGPoint(x: (q.x - last.x).rounded(), y: (q.y - last.y).rounded()))
            last = q
            usleep(stepDelay)
        }
    }

    static func click(at p: CGPoint, button: String, count: Int, modifiers: [String]) throws {
        let flags = try modifierFlags(modifiers)
        let b = buttonEvents(button)
        try move(to: p)
        usleep(35_000)      // tempo para o app processar o hover
        Overlay.shared.ripple(at: p, count: count, right: button == "right")
        let total = max(1, min(count, 3))
        for i in 1...total {
            try AppState.shared.checkPaused()
            post(b.down, at: p, button: b.button, flags: flags, clickState: Int64(i))
            usleep(15_000)
            post(b.up, at: p, button: b.button, flags: flags, clickState: Int64(i))
            if i < total { usleep(55_000) }
        }
    }

    static func mouseDown(button: String, modifiers: [String]) throws {
        let flags = try modifierFlags(modifiers)
        let b = buttonEvents(button)
        let p = cursor
        Overlay.shared.ripple(at: p, right: button == "right")
        post(b.down, at: p, button: b.button, flags: flags, clickState: 1)
        lock.lock(); heldButtons.insert(button); holder = Session.current.id; lock.unlock()
    }

    static func mouseUp(button: String, modifiers: [String]) throws {
        let flags = try modifierFlags(modifiers)
        let b = buttonEvents(button)
        post(b.up, at: cursor, button: b.button, flags: flags, clickState: 1)
        lock.lock(); heldButtons.remove(button); lock.unlock()
    }

    static func drag(from a: CGPoint, to b: CGPoint, button: String = "left", modifiers: [String] = [],
                     duration: Double? = nil, holdMs: Int = 80) throws {
        let flags = try modifierFlags(modifiers)
        let ev = buttonEvents(button)
        try move(to: a)
        usleep(35_000)
        try AppState.shared.checkPaused()
        Overlay.shared.ripple(at: a, right: button == "right")
        post(ev.down, at: a, button: ev.button, flags: flags, clickState: 1)
        // Solta o botão mesmo se a pausa interromper no meio.
        var end = b
        defer {
            post(ev.up, at: end, button: ev.button, flags: flags, clickState: 1)
            Overlay.shared.ripple(at: end, right: button == "right")
        }
        do {
            try dragPath(from: a, to: b, ev: ev, flags: flags, duration: duration, holdMs: holdMs)
        } catch {
            end = cursor
            throw error
        }
    }

    private static func dragPath(from a: CGPoint, to b: CGPoint, ev: ButtonEvents, flags: CGEventFlags,
                                 duration: Double?, holdMs: Int) throws {
        try pausableSleep(ms: max(0, holdMs))
        if Overlay.enabled || duration != nil {
            try glide(to: b, type: ev.drag, button: ev.button, flags: flags, duration: duration)
        } else {
            // Mesmo sem animação, o arrasto precisa de passos intermediários para os apps reconhecerem.
            let steps = 25
            var last = a
            for i in 1...steps {
                try AppState.shared.checkPaused()
                let t = CGFloat(i) / CGFloat(steps)
                let q = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                post(ev.drag, at: q, button: ev.button, flags: flags,
                     delta: CGPoint(x: (q.x - last.x).rounded(), y: (q.y - last.y).rounded()))
                last = q
                usleep(12_000)
            }
        }
        usleep(60_000)
    }

    /// Espera em fatias curtas, para a pausa valer na hora.
    private static func pausableSleep(ms: Int) throws {
        var left = ms
        while left > 0 {
            try AppState.shared.checkPaused()
            usleep(useconds_t(min(20, left)) * 1000)
            left -= 20
        }
    }

    /// Movimento relativo com deltas (câmera de jogo com cursor travado, viewport 3D).
    static func moveRelative(dx: Double, dy: Double, duration: Double, steps: Int?) throws {
        let n = max(1, steps ?? max(1, Int(duration * 120)))
        let (type, button) = moveEvent()
        var sentX = 0.0, sentY = 0.0
        let stepDelay = useconds_t(duration / Double(n) * 1_000_000)
        for i in 1...n {
            try AppState.shared.checkPaused()
            let tx = (dx * Double(i) / Double(n)).rounded(), ty = (dy * Double(i) / Double(n)).rounded()
            let d = CGPoint(x: tx - sentX, y: ty - sentY)
            sentX = tx; sentY = ty
            let c = cursor
            post(type, at: CGPoint(x: c.x + d.x, y: c.y + d.y), button: button, delta: d)
            if stepDelay > 0 { usleep(stepDelay) }
        }
    }

    /// dy positivo rola para baixo, dx positivo para a direita.
    static func scroll(dx: Int, dy: Int, modifiers: [String], pixels: Bool) throws {
        let flags = try modifierFlags(modifiers)
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: pixels ? .pixel : .line, wheelCount: 2,
                              wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0) else { return }
        e.flags = flags.union(currentFlags)
        e.post(tap: .cghidEventTap)
    }

    // MARK: Teclado

    static func typeText(_ text: String) throws {
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            try AppState.shared.checkPaused()
            if i > 0 { pressKey(code: 36, flags: []) }   // Return
            var chunk: [UniChar] = []
            func flush() throws {
                guard !chunk.isEmpty else { return }
                try AppState.shared.checkPaused()
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []
                    e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    e.post(tap: .cghidEventTap)
                }
                chunk.removeAll()
                usleep(8_000)
            }
            for ch in line {
                let units = Array(String(ch).utf16)
                if chunk.count + units.count > 16 { try flush() }
                chunk.append(contentsOf: units)
            }
            try flush()
        }
    }

    /// Separa "cmd+shift+t" em modificadores e tecla. "cmd++" e "+" são a tecla de mais.
    static func splitCombo(_ combo: String) -> (mods: [String], key: String) {
        let c = combo.lowercased().trimmingCharacters(in: .whitespaces)
        if c == "+" { return ([], "+") }
        let plus = c.hasSuffix("++")
        var parts = (plus ? String(c.dropLast(2)) : c).split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        // "num+" é uma tecla do teclado numérico.
        if !plus, c.hasSuffix("num+") { return (Array(parts.dropLast()), "num+") }
        if plus { return (parts, "+") }
        let key = parts.popLast() ?? ""
        return (parts, key)
    }

    /// Aceita combinações como "cmd+shift+t", "return", "esc", "f5", "cmd+space".
    static func pressCombo(_ combo: String) throws {
        let (mods, keyName) = splitCombo(combo)
        guard !keyName.isEmpty else { throw ToolError("Tecla vazia.") }
        var flags = try modifierFlags(mods)
        guard let k = stroke(keyName) else {
            throw ToolError("Tecla desconhecida: \"\(keyName)\". Para texto, use type_text.")
        }
        if k.shift { flags.insert(.maskShift) }
        pressKey(code: k.code, flags: flags)
    }

    static func pressKey(code: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            postKey(code, down: down, flags: flags)
            usleep(12_000)
        }
    }

    private static func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.flags = flags.union(currentFlags)
        e.post(tap: .cghidEventTap)
    }

    /// Segura teclas (inclusive modificadores) até key_up ou release_all.
    static func keyDown(_ names: [String]) throws {
        let codes = try names.map { n -> CGKeyCode in
            guard let c = stroke(n.lowercased())?.code else { throw ToolError("Tecla desconhecida: \"\(n)\".") }
            return c
        }
        for code in codes {
            try AppState.shared.checkPaused()
            lock.lock()
            holder = Session.current.id
            if let f = modifierFlag(code) { heldFlags.insert(f) }
            if !heldKeys.contains(code) { heldKeys.append(code) }
            lock.unlock()
            postKey(code, down: true, flags: [])
            usleep(10_000)
        }
    }

    static func keyUp(_ names: [String]) throws {
        let codes = try names.map { n -> CGKeyCode in
            guard let c = stroke(n.lowercased())?.code else { throw ToolError("Tecla desconhecida: \"\(n)\".") }
            return c
        }
        for code in codes.reversed() { release(code) }
    }

    private static func release(_ code: CGKeyCode) {
        lock.lock()
        if let f = modifierFlag(code) { heldFlags.remove(f) }
        heldKeys.removeAll { $0 == code }
        lock.unlock()
        postKey(code, down: false, flags: [])
        usleep(10_000)
    }

    /// Solta todas as teclas e botões segurados. Chamado na pausa, ao sair e pela ferramenta release_all.
    @discardableResult
    static func releaseAll() -> String {
        lock.lock(); let keys = heldKeys; let buttons = heldButtons; lock.unlock()
        for code in keys.reversed() { release(code) }
        for name in buttons {
            let b = buttonEvents(name)
            post(b.up, at: cursor, button: b.button, clickState: 1)
        }
        lock.lock(); heldButtons.removeAll(); heldFlags = []; lock.unlock()
        return keys.isEmpty && buttons.isEmpty ? "Nada estava segurado." : "Soltei \(keys.count) tecla(s) e \(buttons.count) botão(ões)."
    }

    static func heldDescription() -> String {
        lock.lock(); defer { lock.unlock() }
        let names: [CGKeyCode: String] = [55: "cmd", 56: "shift", 58: "opt", 59: "ctrl", 63: "fn",
                                          54: "rightcmd", 60: "rightshift", 61: "rightopt", 62: "rightctrl"]
        let keys = heldKeys.map { code in names[code] ?? keyCodes.first { $0.value == code }?.key ?? "\(code)" }
        return "Teclas seguradas: \(keys.isEmpty ? "nenhuma" : keys.joined(separator: ", ")); botões: \(heldButtons.isEmpty ? "nenhum" : heldButtons.sorted().joined(separator: ", "))"
    }

    // MARK: Tabelas

    private static let modifierNames: [String: String] = [
        "cmd": "cmd", "command": "cmd", "⌘": "cmd", "meta": "cmd", "super": "cmd",
        "shift": "shift", "⇧": "shift",
        "opt": "opt", "option": "opt", "alt": "opt", "⌥": "opt",
        "ctrl": "ctrl", "control": "ctrl", "⌃": "ctrl",
        "fn": "fn",
    ]

    private static let modifierKeyCodes: [String: CGKeyCode] = ["cmd": 55, "shift": 56, "opt": 58, "ctrl": 59, "fn": 63]

    private static func modifierFlag(_ code: CGKeyCode) -> CGEventFlags? {
        switch code {
        case 55, 54: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 63: return .maskSecondaryFn
        default: return nil
        }
    }

    /// Caracteres seguem o layout do teclado; teclas com nome (return, f5, num7) são fixas.
    static func stroke(_ name: String) -> KeyboardLayout.Stroke? {
        if name.count == 1, let s = KeyboardLayout.stroke(name) { return s }
        return keyCode(name).map { KeyboardLayout.Stroke(code: $0, shift: false) }
    }

    static func keyCode(_ name: String) -> CGKeyCode? {
        if let c = keyCodes[name] { return c }
        if let m = modifierNames[name] { return modifierKeyCodes[m] }
        return nil
    }

    static func modifierFlags(_ mods: [String]) throws -> CGEventFlags {
        var flags: CGEventFlags = []
        for m in mods {
            switch modifierNames[m.lowercased()] {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: throw ToolError("Modificador desconhecido: \"\(m)\". Use cmd, shift, opt, ctrl ou fn.")
            }
        }
        return flags
    }

    // Códigos virtuais (posição física, layout ANSI).
    private static let keyCodes: [String: CGKeyCode] = {
        var k: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
            "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
            "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
            "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "spacebar": 49,
            "delete": 51, "backspace": 51, "esc": 53, "escape": 53, "capslock": 57,
            "forwarddelete": 117, "del": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
            "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
            // Teclado numérico (Blender usa para vistas da câmera).
            "num0": 82, "num1": 83, "num2": 84, "num3": 85, "num4": 86, "num5": 87, "num6": 88,
            "num7": 89, "num8": 91, "num9": 92, "num.": 65, "num*": 67, "num+": 69, "num-": 78,
            "num/": 75, "numenter": 76, "num=": 81, "numclear": 71,
            "rightshift": 60, "rightcmd": 54, "rightopt": 61, "rightctrl": 62,
        ]
        k["arrowleft"] = 123; k["arrowright"] = 124; k["arrowdown"] = 125; k["arrowup"] = 126
        return k
    }()
}
