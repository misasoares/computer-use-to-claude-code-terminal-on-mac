import ApplicationServices
import Foundation

/// Estado de UMA conexão MCP. Cada sessão do Claude Code tem o seu, para que os cliques de uma
/// nunca usem as coordenadas do screenshot de outra.
final class Session: @unchecked Sendable {
    /// Sessão da chamada em andamento (herdada pelas chamadas async abaixo dela).
    @TaskLocal static var current = Session(id: "default")

    let id: String
    private let lock = NSLock()
    private var _lastShot: ShotInfo?
    private var _lastZoom: ShotInfo?
    private var elements: [Int: AXUIElement] = [:]
    private var nextElement = 1
    private static let maxElements = 6000

    init(id: String) { self.id = id }

    var lastShot: ShotInfo? {
        get { lock.withLock { _lastShot } }
        set { lock.withLock { _lastShot = newValue } }
    }

    var lastZoom: ShotInfo? {
        get { lock.withLock { _lastZoom } }
        set { lock.withLock { _lastZoom = newValue } }
    }

    /// Guarda um elemento de acessibilidade e devolve o ID que o modelo usa no ax_action.
    func register(_ e: AXUIElement) -> Int {
        lock.withLock {
            let id = nextElement
            nextElement += 1
            elements[id] = e
            elements.removeValue(forKey: id - Session.maxElements)
            return id
        }
    }

    func element(_ id: Int) -> AXUIElement? { lock.withLock { elements[id] } }

    /// Acompanha as janelas capturadas: se só mudaram de lugar, corrige as coordenadas;
    /// se mudaram de tamanho ou fecharam, marca a captura como vencida.
    func refresh(frameOf: (CGWindowID) -> CGRect? = { WindowList.one($0)?.bounds }) {
        if let s = lastShot, case .window(let id, _) = s.target { lastShot = s.tracking(frameOf(id)) }
        if let z = lastZoom, case .window(let id, _) = z.target { lastZoom = z.tracking(frameOf(id)) }
    }
}

final class SessionStore {
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    private var order: [String] = []     // da menos para a mais recente
    private let limit: Int

    init(limit: Int = 64) { self.limit = limit }

    func create() -> Session { get(UUID().uuidString) }

    /// Um ID desconhecido (app reiniciado no meio da conversa) ganha um estado novo em vez de erro.
    func get(_ id: String) -> Session {
        lock.withLock {
            order.removeAll { $0 == id }
            order.append(id)
            if let s = sessions[id] { return s }
            let s = Session(id: id)
            sessions[id] = s
            while order.count > limit { sessions.removeValue(forKey: order.removeFirst()) }
            return s
        }
    }

    func remove(_ id: String) {
        lock.withLock {
            sessions.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
    }
}

/// Mouse e teclado são um só: as ações de sessões diferentes entram uma de cada vez.
actor InputGate {
    static let shared = InputGate()
    private var busy = false

    private func tryAcquire() -> Bool {
        if busy { return false }
        busy = true
        return true
    }

    private func release() { busy = false }

    nonisolated func run<T>(timeout: Double = 30, _ body: () async throws -> T) async throws -> T {
        let start = Date()
        while !(await tryAcquire()) {
            try AppState.shared.checkPaused()
            if Date().timeIntervalSince(start) > timeout {
                throw ToolError("Outra sessão do Claude está usando o mouse e o teclado há mais de \(Int(timeout))s. Tente de novo daqui a pouco.")
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        do {
            let r = try await body()
            await release()
            return r
        } catch {
            await release()
            throw error
        }
    }
}
