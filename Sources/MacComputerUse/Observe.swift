import AppKit

/// Trecho clicável achado pela acessibilidade ou pelo OCR.
struct TextCandidate {
    let label: String
    let rect: CGRect        // global
    let exact: Bool
    let interactive: Bool
    let source: String

    /// Fica com os melhores: exatos antes de parciais, controles antes de rótulos, sem repetir o mesmo lugar.
    static func best(_ all: [TextCandidate]) -> [TextCandidate] {
        var pool = all
        if pool.contains(where: \.exact) { pool = pool.filter(\.exact) }
        if pool.contains(where: \.interactive) { pool = pool.filter(\.interactive) }
        var out: [TextCandidate] = []
        // Do menor para o maior: uma linha que contém o botão já escolhido é o mesmo alvo.
        for c in pool.sorted(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }) {
            let same = out.contains { c.rect.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            if !same { out.append(c) }
        }
        return out.sorted { abs($0.rect.minY - $1.rect.minY) > 6 ? $0.rect.minY < $1.rect.minY : $0.rect.minX < $1.rect.minX }
    }
}

/// Decide quando a tela terminou de reagir a uma ação.
struct SettleDetector {
    static let quietMs = 200.0      // quanto tempo parada conta como estável
    static let noChangeMs = 500.0   // desiste de esperar uma mudança que não vem
    let maxMs: Double

    private let baseline: [UInt8]
    private var previous: [UInt8]
    private var lastMove = 0.0
    private(set) var changed = false

    enum Outcome { case waiting, settled, noChange, timeout }

    init(baseline: [UInt8], maxMs: Double) {
        self.baseline = baseline
        self.previous = baseline
        self.maxMs = maxMs
    }

    /// Ignora diferenças minúsculas, como o cursor de texto piscando.
    static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        var cells = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 12 {
            cells += 1
            if cells >= 4 { return true }
        }
        return false
    }

    mutating func feed(_ frame: [UInt8], at ms: Double) -> Outcome {
        if SettleDetector.differs(frame, previous) { lastMove = ms }
        if !changed, SettleDetector.differs(frame, baseline) { changed = true }
        previous = frame
        if changed, ms - lastMove >= SettleDetector.quietMs { return .settled }
        if !changed, ms >= SettleDetector.noChangeMs { return .noChange }
        return ms >= maxMs ? .timeout : .waiting
    }
}

enum Observe {
    struct Before {
        let target: CaptureTarget
        let thumb: [UInt8]
        let front: CGWindowID?
    }

    static func thumb(_ target: CaptureTarget) async throws -> [UInt8] {
        Screen.gray(try await Screen.capture(target, limit: .edge(400), cursor: false).image)
    }

    static func begin(_ target: CaptureTarget) async -> Before? {
        guard let t = try? await thumb(target) else { return nil }
        return Before(target: target, thumb: t, front: WindowList.front()?.id)
    }

    /// Espera a tela assentar depois da ação. Devolve o que o modelo precisa saber.
    static func settle(_ before: Before, maxMs: Double) async throws -> String {
        var d = SettleDetector(baseline: before.thumb, maxMs: maxMs)
        let start = Date()
        while true {
            try AppState.shared.checkPaused()
            try await Task.sleep(nanoseconds: 50_000_000)
            guard let f = try? await thumb(before.target) else { return "" }     // a janela fechou
            let ms = Date().timeIntervalSince(start) * 1000
            switch d.feed(f, at: ms) {
            case .waiting: continue
            case .settled: return "Tela estável após \(Int(ms)) ms."
            case .noChange: return "Não notei mudança na tela (mudanças muito pequenas podem passar)."
            case .timeout: return "A tela ainda está mudando após \(Int(ms)) ms; se for carregamento, use wait_for."
            }
        }
    }

    // MARK: Esperar por uma condição

    static func waitForText(_ text: String, gone: Bool, target: () throws -> CaptureTarget, region: CGRect?,
                            timeout: Double) async throws -> String {
        let start = Date()
        var last: [UInt8]?
        while true {
            try AppState.shared.checkPaused()
            // A janela pode ainda não existir: continua esperando.
            if let t = try? target(), let small = try? await Screen.capture(t, region: region, limit: .edge(400), cursor: false) {
                let g = Screen.gray(small.image, width: 320, height: 200)
                // O OCR é a parte cara: só roda quando algo mudou.
                if last.map({ $0 != g }) ?? true {
                    let cap = try await Screen.capture(t, region: region, limit: .edge(5000), maxScale: 2)
                    let hits = try Sight.recognize(cap, query: text)
                    let took = String(format: "%.1fs", Date().timeIntervalSince(start))
                    if gone, hits.isEmpty { return "\"\(text)\" não está mais na tela (\(took))." }
                    if !gone, let h = hits.first { return "Apareceu \"\(h.text)\" \(AX.describe(h.rect)) após \(took)." }
                    last = g
                }
            }
            if Date().timeIntervalSince(start) >= timeout {
                throw ToolError(gone ? "\"\(text)\" continua na tela após \(String(format: "%g", timeout))s." : "\"\(text)\" não apareceu em \(String(format: "%g", timeout))s.")
            }
            try await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    static func waitForWindow(app: String?, title: String?, gone: Bool, timeout: Double) async throws -> String {
        let start = Date()
        while true {
            try AppState.shared.checkPaused()
            let w = (try? WindowList.find(app: app, title: title)).flatMap { $0.onScreen ? $0 : nil }
            let took = String(format: "%.1fs", Date().timeIntervalSince(start))
            if gone, w == nil { return "A janela não está mais visível (\(took))." }
            if !gone, let w { return "Janela visível após \(took): \(WindowList.line(w))" }
            if Date().timeIntervalSince(start) >= timeout {
                throw ToolError(gone ? "A janela continua aberta após \(String(format: "%g", timeout))s." : "A janela não apareceu em \(String(format: "%g", timeout))s.")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: Achar texto

    static func locate(_ text: String, target: CaptureTarget) async throws -> [TextCandidate] {
        let area: CGRect, pid: pid_t?, window: CGWindowID?
        switch target {
        case .window(let id, _):
            guard let w = WindowList.one(id) else { throw ToolError("A janela fechou. Veja list_windows.") }
            (area, pid, window) = (w.bounds, w.pid, id)
        case .display(let i):
            let ds = Screen.displays()
            guard ds.indices.contains(i) else { throw ToolError("A tela \(i) não existe.") }
            (area, pid, window) = (ds[i].bounds, NSWorkspace.shared.frontmostApplication?.processIdentifier, nil)
        }
        let ax = pid.map { AX.candidates(pid: $0, window: window, text: text, area: area) } ?? []
        // Um controle com o nome exato dispensa o OCR.
        if ax.contains(where: { $0.exact && $0.interactive }) { return TextCandidate.best(ax) }
        let cap = try await Screen.capture(target, limit: .edge(5000), maxScale: 2)
        let ocr = try Sight.recognize(cap, query: text).map {
            TextCandidate(label: $0.text, rect: $0.rect, exact: Text.same($0.text, text), interactive: false, source: "OCR")
        }
        return TextCandidate.best(ax + ocr)
    }
}

/// Tempo de cada chamada, sem argumentos nem conteúdo. Serve para comparar versões.
enum Metrics {
    private static let queue = DispatchQueue(label: "mac-computer-use.metrics")
    private static let maxBytes: UInt64 = 5_000_000
    static var file: URL {
        Config.directory.appendingPathComponent(Config.isTestInstance ? "metrics-teste.jsonl" : "metrics.jsonl")
    }

    static func record(tool: String, ms: Double, ok: Bool, steps: Int?) {
        var o: [String: Any] = ["t": Int(Date().timeIntervalSince1970), "s": String(Session.current.id.prefix(8)),
                                "tool": tool, "ms": Int(ms), "ok": ok]
        if let steps { o["steps"] = steps }
        guard var data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        queue.async {
            let path = file.path
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64) ?? 0
            if size > maxBytes {
                let old = file.appendingPathExtension("1")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: file, to: old)
            }
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let h = try? FileHandle(forWritingTo: file) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        }
    }
}
