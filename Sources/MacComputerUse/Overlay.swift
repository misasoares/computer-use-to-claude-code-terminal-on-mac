import AppKit
import QuartzCore

/// Camada visual por cima de todas as telas: ondas de clique, HUD de teclas e borda de atividade.
/// As janelas ignoram o mouse e são excluídas dos screenshots.
final class Overlay {
    static let shared = Overlay()

    static let defaultsKey = "animationsEnabled"
    /// Lido de qualquer thread (UserDefaults é thread-safe).
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    private let accent = NSColor(srgbRed: 1.0, green: 0.55, blue: 0.15, alpha: 1)
    private var windows: [NSWindow] = []
    private var borders: [CALayer] = []
    private var hudLayer: CALayer?
    private var hudGeneration = 0

    // MARK: Configuração (main thread)

    func setup() {
        rebuild()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.rebuild() }
    }

    private func rebuild() {
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        borders.removeAll()
        hudLayer = nil
        for screen in NSScreen.screens {
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.isReleasedWhenClosed = false
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.wantsLayer = true
            w.contentView = view
            w.setFrame(screen.frame, display: false)
            w.orderFrontRegardless()

            let border = CALayer()
            border.frame = view.bounds
            border.borderColor = accent.withAlphaComponent(0.85).cgColor
            border.borderWidth = 3
            border.cornerRadius = 10
            border.shadowColor = accent.cgColor
            border.shadowRadius = 14
            border.shadowOpacity = 0.9
            border.shadowOffset = .zero
            border.opacity = 0
            view.layer?.addSublayer(border)

            windows.append(w)
            borders.append(border)
        }
    }

    // MARK: Coordenadas

    /// Ponto global do CoreGraphics (origem no topo esquerdo) → janela e ponto local dela.
    private func locate(_ global: CGPoint) -> (NSWindow, CGPoint)? {
        guard let mainHeight = NSScreen.screens.first?.frame.height else { return nil }
        let cocoa = CGPoint(x: global.x, y: mainHeight - global.y)
        let window = windows.first { $0.frame.contains(cocoa) } ?? windows.first
        guard let w = window else { return nil }
        return (w, CGPoint(x: cocoa.x - w.frame.minX, y: cocoa.y - w.frame.minY))
    }

    // MARK: Efeitos (podem ser chamados de qualquer thread)

    func setActive(_ active: Bool) {
        onMain {
            CATransaction.begin()
            CATransaction.setAnimationDuration(active ? 0.25 : 0.6)
            for b in self.borders { b.opacity = (active && Overlay.enabled) ? 1 : 0 }
            CATransaction.commit()
        }
    }

    func ripple(at global: CGPoint, count: Int = 1, right: Bool = false) {
        guard Overlay.enabled else { return }
        onMain {
            guard let (w, p) = self.locate(global), let root = w.contentView?.layer else { return }
            let color = right ? NSColor.systemBlue : self.accent
            for i in 0..<max(1, min(count, 3)) {
                let delay = CACurrentMediaTime() + Double(i) * 0.12
                let size: CGFloat = 56
                let ring = CAShapeLayer()
                ring.frame = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
                ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: size, height: size), transform: nil)
                ring.fillColor = color.withAlphaComponent(0.18).cgColor
                ring.strokeColor = color.cgColor
                ring.lineWidth = 2.5
                ring.opacity = 0
                root.addSublayer(ring)

                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 0.25
                scale.toValue = 1.25
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0, 1, 0]
                fade.keyTimes = [0, 0.15, 1]
                let group = CAAnimationGroup()
                group.animations = [scale, fade]
                group.duration = 0.55
                group.beginTime = delay
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                group.isRemovedOnCompletion = true
                ring.add(group, forKey: "ripple")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8 + Double(i) * 0.12) { ring.removeFromSuperlayer() }
            }
            self.dot(at: p, in: root, color: color)
        }
    }

    private func dot(at p: CGPoint, in root: CALayer, color: NSColor) {
        let d: CGFloat = 10
        let dot = CALayer()
        dot.frame = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
        dot.cornerRadius = d / 2
        dot.backgroundColor = color.cgColor
        root.addSublayer(dot)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.45
        fade.isRemovedOnCompletion = false
        fade.fillMode = .forwards
        dot.add(fade, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { dot.removeFromSuperlayer() }
    }

    /// Pílula com texto perto do cursor (atalhos, texto digitado, rolagem).
    func hud(_ text: String, near global: CGPoint? = nil) {
        guard Overlay.enabled else { return }
        let anchor = global ?? (CGEvent(source: nil)?.location ?? .zero)
        onMain {
            self.hudLayer?.removeFromSuperlayer()
            guard let (w, p) = self.locate(anchor), let root = w.contentView?.layer else { return }
            let scale = w.backingScaleFactor
            let font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            let textSize = attr.size()
            let pad = CGSize(width: 14, height: 8)
            let size = CGSize(width: ceil(textSize.width) + pad.width * 2, height: ceil(textSize.height) + pad.height * 2)
            var origin = CGPoint(x: p.x + 22, y: p.y - 22 - size.height)
            origin.x = min(max(8, origin.x), root.bounds.width - size.width - 8)
            origin.y = min(max(8, origin.y), root.bounds.height - size.height - 8)

            let pill = CALayer()
            pill.frame = CGRect(origin: origin, size: size)
            pill.backgroundColor = NSColor(white: 0.08, alpha: 0.88).cgColor
            pill.cornerRadius = size.height / 2
            pill.borderColor = self.accent.withAlphaComponent(0.9).cgColor
            pill.borderWidth = 1.5
            pill.shadowColor = NSColor.black.cgColor
            pill.shadowOpacity = 0.35
            pill.shadowRadius = 8
            pill.shadowOffset = CGSize(width: 0, height: -2)

            let label = CATextLayer()
            label.string = attr
            label.contentsScale = scale
            label.frame = CGRect(x: pad.width, y: pad.height - 1, width: ceil(textSize.width) + 2, height: ceil(textSize.height) + 2)
            pill.addSublayer(label)
            root.addSublayer(pill)
            self.hudLayer = pill

            let pop = CASpringAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.85
            pop.toValue = 1
            pop.damping = 14
            pop.stiffness = 300
            pop.duration = pop.settlingDuration
            pill.add(pop, forKey: "pop")

            self.hudGeneration += 1
            let gen = self.hudGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                guard gen == self.hudGeneration else { return }
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.35)
                CATransaction.setCompletionBlock { pill.removeFromSuperlayer() }
                pill.opacity = 0
                CATransaction.commit()
            }
        }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: Texto do HUD

    static func prettyCombo(_ combo: String) -> String {
        let symbols: [String: String] = [
            "cmd": "⌘", "command": "⌘", "meta": "⌘", "super": "⌘", "shift": "⇧", "opt": "⌥", "option": "⌥",
            "alt": "⌥", "ctrl": "⌃", "control": "⌃", "fn": "fn", "return": "↩", "enter": "↩", "tab": "⇥",
            "space": "␣", "spacebar": "␣", "delete": "⌫", "backspace": "⌫", "esc": "esc", "escape": "esc",
            "forwarddelete": "⌦", "del": "⌦", "left": "←", "right": "→", "up": "↑", "down": "↓",
            "arrowleft": "←", "arrowright": "→", "arrowup": "↑", "arrowdown": "↓",
            "pageup": "⇞", "pagedown": "⇟", "home": "↖", "end": "↘",
        ]
        return combo.lowercased().split(separator: "+")
            .map { p in
                let k = p.trimmingCharacters(in: .whitespaces)
                return symbols[k] ?? k.uppercased()
            }
            .joined(separator: " ")
    }
}
