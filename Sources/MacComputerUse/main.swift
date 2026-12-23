import AppKit
import Carbon.HIToolbox
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var server: HTTPServer?
    private let config = Config.load()
    private var serverError: String?
    private var hotKeyRef: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon(active: false)

        Overlay.shared.setup()
        KeyboardLayout.start()
        AppState.shared.onChange = { [weak self] active in
            self?.updateIcon(active: active)
            Overlay.shared.setActive(active && !AppState.shared.isPaused)
        }

        let mcp = MCPServer(config: config)
        let server = HTTPServer(port: config.port) { await mcp.route($0) }
        do {
            try server.start()
            self.server = server
        } catch {
            serverError = "\(error)"
        }

        registerHotKey()
        if !Config.isTestInstance { requestPermissions() }
    }

    // MARK: Ícone

    private func updateIcon(active: Bool) {
        let paused = AppState.shared.isPaused
        let name = paused ? "pause.circle.fill" : (active ? "cursorarrow.click.2" : "cursorarrow.rays")
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Mac Computer Use")
        image?.isTemplate = !active || paused
        statusItem.button?.image = image
        statusItem.button?.contentTintColor = active && !paused ? .systemOrange : nil
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = serverError.map { "Erro no servidor: \($0)" } ?? "MCP em 127.0.0.1:\(config.port)/mcp"
        menu.addItem(disabled(status))
        menu.addItem(.separator())

        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()
        menu.addItem(item("\(screenOK ? "✅" : "❌") Gravação de Tela", #selector(openScreenSettings)))
        menu.addItem(item("\(axOK ? "✅" : "❌") Acessibilidade", #selector(openAXSettings)))
        menu.addItem(.separator())

        let pause = item(AppState.shared.isPaused ? "Retomar controle" : "Pausar controle", #selector(togglePause))
        pause.keyEquivalent = "."
        pause.keyEquivalentModifierMask = [.control, .option, .command]
        menu.addItem(pause)
        let anim = item("Animações (cursor suave, cliques, teclas)", #selector(toggleAnimations))
        anim.state = Overlay.enabled ? .on : .off
        menu.addItem(anim)
        menu.addItem(item("Copiar comando para o Claude Code", #selector(copyCommand)))

        let login = item("Abrir ao iniciar sessão", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Sair", #selector(quit)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    @objc private func togglePause() { AppState.shared.togglePause() }

    @objc private func toggleAnimations() { Overlay.enabled.toggle() }

    @objc private func copyCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(config.claudeCommand, forType: .string)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("MacComputerUse: login item: \(error)")
        }
    }

    @objc private func openScreenSettings() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openAXSettings() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        Input.releaseAll()   // nunca deixar tecla ou botão preso
    }

    private func requestPermissions() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
    }

    // MARK: Atalho global ⌃⌥⌘. (pausa de emergência)

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { AppState.shared.togglePause() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x4D43_5553), id: 1)   // "MCUS"
        RegisterEventHotKey(UInt32(kVK_ANSI_Period), UInt32(cmdKey | optionKey | controlKey), id,
                            GetApplicationEventTarget(), 0, &hotKeyRef)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
