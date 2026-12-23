import Foundation
import CoreGraphics

struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// O que foi capturado: uma tela inteira ou uma janela.
enum CaptureTarget {
    case display(Int)
    case window(CGWindowID, String)
}

/// Último screenshot (ou zoom): define o espaço de coordenadas que o modelo usa nos cliques.
struct ShotInfo {
    let target: CaptureTarget
    let region: CGRect?     // recorte global usado na captura, se houve
    var bounds: CGRect      // área capturada, em pontos globais (origem no topo esquerdo da tela principal)
    let scale: CGFloat      // pixels da imagem por ponto
    var frame: CGRect? = nil    // moldura da janela na captura (nil para telas)
    var stale: String? = nil    // motivo de as coordenadas não valerem mais

    /// Ajusta a captura à posição atual da janela.
    func tracking(_ now: CGRect?) -> ShotInfo {
        guard let frame else { return self }
        var s = self
        guard let now else { s.stale = "a janela fechou"; return s }
        if abs(now.width - frame.width) > 1 || abs(now.height - frame.height) > 1 {
            s.stale = "a janela mudou de tamanho"
            return s
        }
        s.stale = nil
        s.bounds = bounds.offsetBy(dx: now.minX - frame.minX, dy: now.minY - frame.minY)
        s.frame = now
        return s
    }
}

final class AppState {
    static let shared = AppState()

    private let lock = NSLock()
    private var _paused = false

    /// Chamado na main thread quando algo muda (pausa, atividade).
    var onChange: ((_ active: Bool) -> Void)?

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return _paused
    }

    func togglePause() {
        lock.lock(); _paused.toggle(); let paused = _paused; lock.unlock()
        if paused { Input.releaseAll() }
        notify(active: false)
    }

    func checkPaused() throws {
        if isPaused { throw ToolError("Pausado pelo usuário. Pare e peça para ele retomar.") }
    }

    // Capturas da sessão atual.
    var lastShot: ShotInfo? {
        get { Session.current.lastShot }
        set { Session.current.lastShot = newValue }
    }

    var lastZoom: ShotInfo? {
        get { Session.current.lastZoom }
        set { Session.current.lastZoom = newValue }
    }

    private var activityGeneration = 0

    func markActivity() {
        DispatchQueue.main.async {
            self.activityGeneration += 1
            let gen = self.activityGeneration
            self.onChange?(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if gen == self.activityGeneration { self.onChange?(false) }
            }
        }
    }

    private func notify(active: Bool) {
        DispatchQueue.main.async { self.onChange?(active) }
    }

    /// Converte coordenadas do modelo para pontos globais.
    func toGlobal(x: Double, y: Double, space: String?) throws -> CGPoint {
        switch space {
        case "global":
            return CGPoint(x: x, y: y)
        case "zoom":
            guard let z = lastZoom else { throw ToolError("Nenhum zoom feito ainda. Use a ferramenta zoom antes de space=\"zoom\".") }
            if let why = z.stale { throw ToolError("O último zoom não vale mais: \(why). Capture de novo.") }
            return CGPoint(x: z.bounds.minX + x / z.scale, y: z.bounds.minY + y / z.scale)
        default:
            guard let s = lastShot else {
                throw ToolError("Tire um screenshot antes: as coordenadas são relativas ao último screenshot. Ou passe space=\"global\".")
            }
            if let why = s.stale { throw ToolError("O último screenshot não vale mais: \(why). Capture de novo.") }
            return CGPoint(x: s.bounds.minX + x / s.scale, y: s.bounds.minY + y / s.scale)
        }
    }

    /// Converte um retângulo (x, y, largura, altura) do espaço do modelo para pontos globais.
    func toGlobalRect(x: Double, y: Double, width: Double, height: Double, space: String?) throws -> CGRect {
        let a = try toGlobal(x: x, y: y, space: space)
        let b = try toGlobal(x: x + width, y: y + height, space: space)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// Converte pontos globais para coordenadas do último screenshot, se o ponto estiver nele.
    func toShot(_ p: CGPoint) -> CGPoint? {
        guard let s = lastShot, s.stale == nil, s.bounds.contains(p) else { return nil }
        return CGPoint(x: (p.x - s.bounds.minX) * s.scale, y: (p.y - s.bounds.minY) * s.scale)
    }
}

struct Config {
    let port: UInt16
    let token: String

    /// Rodando ao lado do app instalado (MCU_PORT=8766), para testes.
    static var isTestInstance: Bool { ProcessInfo.processInfo.environment["MCU_PORT"] != nil }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacComputerUse", isDirectory: true)
    }

    static func load() -> Config {
        let dir = directory
        let file = dir.appendingPathComponent("config.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: file),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let token = obj["token"] as? String, !token.isEmpty {
            // MCU_PORT: instância de teste em paralelo com a instalada.
            let port = ProcessInfo.processInfo.environment["MCU_PORT"].flatMap(UInt16.init)
                ?? (obj["port"] as? NSNumber)?.uint16Value ?? 8765
            if obj["image_resolution"] as? String == "high" { Screen.modelLimit = .high }
            return Config(port: port, token: token)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let cfg = Config(port: 8765, token: token)
        if let data = try? JSONSerialization.data(withJSONObject: ["port": 8765, "token": token], options: [.prettyPrinted]) {
            try? data.write(to: file)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return cfg
    }

    var claudeCommand: String {
        "claude mcp add --transport http --scope user mac-computer-use http://127.0.0.1:\(port)/mcp --header \"Authorization: Bearer \(token)\""
    }
}
