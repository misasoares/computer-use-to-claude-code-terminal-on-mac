import Foundation
import CoreGraphics

/// Servidor MCP (transporte Streamable HTTP, respostas em JSON simples).
final class MCPServer {
    let config: Config
    static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    init(config: Config) { self.config = config }

    static let instructions = """
    Controla o Mac do usuário: tela, mouse, teclado, janelas, menus e área de transferência.
    Fluxo: screenshot → agir → conferir (screenshot_after=true nas ações economiza uma chamada).
    COORDENADAS: x,y são pixels do ÚLTIMO screenshot ou screenshot_window (origem no topo esquerdo da imagem). \
    space="zoom" usa os pixels do último zoom; space="global" usa pontos globais do macOS ("@g(x,y)" nas listagens). \
    "@(x,y)" nas listagens (ax_tree, ocr, list_windows) já está no espaço do último screenshot.
    APPS NATIVOS (Xcode, Finder, Ajustes): prefira ax_tree + ax_action e menu (barra de menu).
    APPS COM INTERFACE PRÓPRIA (Blender, Unity, Unreal, Godot, jogos, Electron sem acessibilidade): \
    ax_tree vem vazio. Use ocr(query=...) para achar texto e clicar, zoom para ler painéis pequenos, \
    atalhos de teclado (menu lista os atalhos), e window_action move_resize para fixar o tamanho da janela.
    VIEWPORT 3D / JOGOS: drag com button="middle" (orbitar no Blender), modifiers ["shift"] (pan), \
    duration_ms para movimentos lentos; mouse_move_relative para câmera com cursor travado; \
    hold_keys para andar (ex.: ["w"] por 1500 ms); capture_sequence para ver animação; \
    wait_for_screen para esperar render, build ou carregamento.
    Teclas seguradas com key_down/mouse_down ficam presas até key_up/mouse_up/release_all: sempre solte.
    Scripts longos: clipboard_write + "cmd+v" é mais rápido e confiável que type_text.
    O usuário pode pausar tudo com ⌃⌥⌘. (ponto); se uma ferramenta disser "pausado", pare e avise.
    Antes de ações irreversíveis (enviar, apagar, publicar, comprar, pagar), confirme com o usuário.
    """

    func route(_ req: HTTPRequest) async -> HTTPResponse {
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path
        guard path == "/mcp" else { return .text(404, "not found") }
        if let origin = req.headers["origin"],
           !(origin.hasPrefix("http://127.0.0.1") || origin.hasPrefix("http://localhost")) {
            return .text(403, "origin not allowed")
        }
        guard req.headers["authorization"] == "Bearer \(config.token)" else { return .text(401, "unauthorized") }

        switch req.method {
        case "POST": break
        case "DELETE": return HTTPResponse(status: 200)
        default: return HTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: req.body) else {
            return .json(rpcError(NSNull(), -32700, "Parse error"), status: 400)
        }
        if let batch = json as? [[String: Any]] {
            var out: [[String: Any]] = []
            for m in batch { if let r = await handle(m) { out.append(r) } }
            return out.isEmpty ? HTTPResponse(status: 202) : .json(out)
        }
        if let m = json as? [String: Any] {
            if let r = await handle(m) { return .json(r) }
            return HTTPResponse(status: 202)
        }
        return .json(rpcError(NSNull(), -32600, "Invalid Request"), status: 400)
    }

    private func handle(_ m: [String: Any]) async -> [String: Any]? {
        guard let method = m["method"] as? String, let id = m["id"] else { return nil }  // notificação ou resposta
        let params = m["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            let version = MCPServer.supportedVersions.contains(asked) ? asked : "2025-06-18"
            return rpcResult(id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "mac-computer-use", "version": "0.1.0"],
                "instructions": MCPServer.instructions,
            ])
        case "ping":
            return rpcResult(id, [:])
        case "tools/list":
            return rpcResult(id, ["tools": Tools.definitions])
        case "tools/call":
            guard let name = params["name"] as? String else { return rpcError(id, -32602, "Falta o nome da ferramenta") }
            let args = params["arguments"] as? [String: Any] ?? [:]
            return rpcResult(id, await Tools.call(name, args))
        default:
            return rpcError(id, -32601, "Method not found: \(method)")
        }
    }

    private func rpcResult(_ id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func rpcError(_ id: Any, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
}

enum Tools {
    // MARK: Esquemas

    private static let coordSpace: [String: Any] = [
        "type": "string", "enum": ["screenshot", "zoom", "global"],
        "description": "screenshot (padrão): pixels do último screenshot. zoom: pixels do último zoom. global: pontos do macOS.",
    ]
    private static let shotAfter: [String: Any] = [
        "type": "boolean", "description": "Devolve um screenshot (mesma tela ou janela) logo após a ação.",
    ]
    private static let mods: [String: Any] = [
        "type": "array", "items": ["type": "string"], "description": "cmd, shift, opt, ctrl, fn",
    ]
    private static let button: [String: Any] = ["type": "string", "enum": ["left", "right", "middle"]]
    private static let savePath: [String: Any] = [
        "type": "string", "description": "Opcional: salva a imagem em disco (.png ou .jpg).",
    ]
    private static let region: [String: Any] = [
        "type": "object", "description": "Recorte {x, y, width, height} no espaço de coordenadas indicado em space.",
        "properties": ["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]],
        "required": ["x", "y", "width", "height"],
    ]
    private static let number: [String: Any] = ["type": "number"]
    private static let integer: [String: Any] = ["type": "integer"]
    private static let string: [String: Any] = ["type": "string"]
    private static let keyList: [String: Any] = [
        "type": "array", "items": ["type": "string"], "description": "Ex.: [\"w\"], [\"shift\", \"w\"], [\"num7\"]",
    ]

    private static func tool(_ name: String, _ desc: String, _ props: [String: Any] = [:], _ required: [String] = [],
                             readOnly: Bool = false) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": props]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": desc, "inputSchema": schema,
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly, "openWorldHint": false]]
    }

    static let definitions: [[String: Any]] = [
        // Ver
        tool("screenshot", "Captura uma tela inteira. Define o espaço de coordenadas dos cliques seguintes.",
             ["display": ["type": "integer", "description": "Índice da tela (0 = principal). Veja list_displays."],
              "save_path": savePath],
             readOnly: true),
        tool("screenshot_window", "Captura só uma janela (mesmo atrás de outras). Os cliques seguintes passam a ser relativos a ela.",
             ["app": ["type": "string", "description": "Nome ou bundle id. Padrão: app em foco."],
              "title": ["type": "string", "description": "Trecho do título, se o app tiver várias janelas."],
              "save_path": savePath],
             readOnly: true),
        tool("zoom", "Amplia uma região em resolução nativa (Retina) para ler textos e ícones pequenos. Não muda o espaço dos cliques; para clicar no que viu no zoom use space=\"zoom\".",
             ["x": number, "y": number, "width": number, "height": number, "space": coordSpace, "save_path": savePath],
             ["x", "y", "width", "height"], readOnly: true),
        tool("ocr", "Lê o texto da tela com OCR e devolve cada trecho com a posição para clicar. Com query, acha só onde aparece aquele texto. Funciona em qualquer app, inclusive Blender, Unity, Unreal, Godot e jogos.",
             ["query": ["type": "string", "description": "Texto a procurar (sem diferenciar maiúsculas)."],
              "app": ["type": "string", "description": "Ler só a janela deste app."],
              "title": ["type": "string", "description": "Trecho do título da janela."],
              "display": ["type": "integer", "description": "Ler esta tela inteira."],
              "region": region, "space": coordSpace],
             readOnly: true),
        tool("list_displays", "Lista as telas conectadas, com tamanho, posição e escala.", readOnly: true),
        tool("list_apps", "Lista os apps abertos e qual está em foco.", readOnly: true),
        tool("list_windows", "Lista as janelas visíveis com posição.", readOnly: true),
        tool("cursor_position", "Posição atual do cursor e o que está segurado (teclas e botões).", readOnly: true),
        tool("pixel_color", "Cor exata de um ou mais pontos (hex e RGB). Útil para conferir estado de jogo, barras e indicadores.",
             ["points": ["type": "array", "items": ["type": "array", "items": number, "minItems": 2, "maxItems": 2],
                         "description": "Lista de [x, y]."],
              "space": coordSpace],
             ["points"], readOnly: true),
        tool("wait_for_screen", "Espera a tela mudar (mode=change) ou parar de mudar (mode=stable): render, build, carregamento, animação acabar. Observa a mesma tela ou janela do último screenshot.",
             ["mode": ["type": "string", "enum": ["change", "stable"]],
              "region": region, "space": coordSpace,
              "timeout_s": ["type": "number", "description": "Padrão 10, máximo 120."],
              "threshold": ["type": "number", "description": "Diferença mínima de 0 a 1. Padrão 0.01."],
              "stable_ms": ["type": "integer", "description": "Para mode=stable: quanto tempo sem mudar. Padrão 700."],
              "screenshot_after": shotAfter],
             ["mode"], readOnly: true),
        tool("capture_sequence", "Captura vários quadros em sequência e devolve uma grade numerada. Para ver animação, gameplay, transições.",
             ["count": ["type": "integer", "description": "2 a 16. Padrão 6."],
              "interval_ms": ["type": "integer", "description": "Intervalo entre quadros. Padrão 250."],
              "region": region, "space": coordSpace,
              "save_dir": ["type": "string", "description": "Opcional: salva cada quadro como PNG nesta pasta."]],
             readOnly: true),
        tool("ax_tree", "Lê a árvore de acessibilidade de um app nativo (botões, campos, textos) com IDs e posições. Em apps com interface própria (Blender, Unity, jogos) vem vazia: use ocr.",
             ["app": ["type": "string", "description": "Nome ou bundle id. Padrão: app em foco."],
              "max_nodes": ["type": "integer", "description": "Padrão 250."],
              "max_depth": ["type": "integer", "description": "Padrão 30."],
              "include_menu_bar": ["type": "boolean"]],
             readOnly: true),

        // Mouse
        tool("click", "Clica num ponto.",
             ["x": number, "y": number, "button": button,
              "clicks": ["type": "integer", "description": "1, 2 (duplo) ou 3 (triplo)."],
              "modifiers": mods, "space": coordSpace, "screenshot_after": shotAfter],
             ["x", "y"]),
        tool("move_mouse", "Move o cursor (hover). Se houver botão segurado com mouse_down, arrasta.",
             ["x": number, "y": number, "space": coordSpace, "screenshot_after": shotAfter], ["x", "y"]),
        tool("drag", "Arrasta de um ponto a outro com qualquer botão e modificadores. Blender: button=middle orbita, + shift faz pan, + ctrl dá zoom.",
             ["from_x": number, "from_y": number, "to_x": number, "to_y": number,
              "button": button, "modifiers": mods,
              "duration_ms": ["type": "integer", "description": "Duração do movimento (trajetória reta). Padrão: automático."],
              "hold_ms": ["type": "integer", "description": "Espera com o botão pressionado antes de mover. Padrão 80."],
              "space": coordSpace, "screenshot_after": shotAfter],
             ["from_x", "from_y", "to_x", "to_y"]),
        tool("mouse_down", "Pressiona e SEGURA um botão na posição atual do cursor (solte com mouse_up).",
             ["button": button, "modifiers": mods]),
        tool("mouse_up", "Solta um botão segurado.", ["button": button, "modifiers": mods, "screenshot_after": shotAfter]),
        tool("mouse_move_relative", "Move o mouse por deltas relativos ao longo do tempo. Para câmera de jogo com cursor travado ou rotação contínua no viewport.",
             ["dx": number, "dy": number,
              "duration_ms": ["type": "integer", "description": "Padrão 300."],
              "steps": ["type": "integer", "description": "Padrão: 120 por segundo."],
              "screenshot_after": shotAfter],
             ["dx", "dy"]),
        tool("scroll", "Rola. dy positivo desce, dx positivo vai para a direita. Com modifiers (ex.: ctrl no Blender) vira zoom ou outro gesto.",
             ["x": ["type": "number", "description": "Opcional: posiciona o cursor antes."], "y": number,
              "dx": integer, "dy": integer, "modifiers": mods,
              "units": ["type": "string", "enum": ["lines", "pixels"], "description": "Padrão lines."],
              "space": coordSpace, "screenshot_after": shotAfter]),

        // Teclado
        tool("type_text", "Digita texto no campo em foco (acentos e emoji ok; \\n vira Return). Para textos longos ou código prefira clipboard_write + key cmd+v.",
             ["text": string, "screenshot_after": shotAfter], ["text"]),
        tool("key", "Pressiona uma tecla ou atalho: \"return\", \"esc\", \"tab\", \"cmd+t\", \"cmd+shift+4\", \"up\", \"f5\", \"num7\".",
             ["keys": string, "repeat": ["type": "integer", "description": "Quantas vezes (padrão 1)."],
              "interval_ms": ["type": "integer", "description": "Intervalo entre repetições. Padrão 30."],
              "screenshot_after": shotAfter],
             ["keys"]),
        tool("hold_keys", "Segura teclas por um tempo e solta (andar num jogo, sprint, girar enquanto segura).",
             ["keys": keyList, "duration_ms": ["type": "integer", "description": "Até 30000."],
              "screenshot_after": shotAfter],
             ["keys", "duration_ms"]),
        tool("key_down", "Pressiona e SEGURA teclas até key_up ou release_all (combine com cliques ou movimentos).",
             ["keys": keyList], ["keys"]),
        tool("key_up", "Solta teclas seguradas.", ["keys": keyList, "screenshot_after": shotAfter], ["keys"]),
        tool("release_all", "Solta todas as teclas e botões segurados."),

        // Apps, janelas, menus
        tool("open_app", "Abre um app pelo nome ou bundle id, ou traz para frente se já estiver aberto.",
             ["name": string, "screenshot_after": shotAfter], ["name"]),
        tool("window_action", "Move/redimensiona (pontos globais), foca, minimiza, restaura, fecha ou alterna tela cheia de uma janela. Fixar o tamanho deixa as coordenadas previsíveis.",
             ["app": ["type": "string", "description": "Padrão: app em foco."], "title": string,
              "action": ["type": "string", "enum": ["move_resize", "focus", "minimize", "restore", "fullscreen", "close"]],
              "x": number, "y": number, "width": number, "height": number, "screenshot_after": shotAfter],
             ["action"]),
        tool("menu", "Usa a barra de menu nativa: path como [\"File\", \"Export\", \"FBX (.fbx)\"]. action=list mostra os itens (com atalhos de teclado) do último nível; select aciona.",
             ["app": ["type": "string", "description": "Padrão: app em foco."],
              "path": ["type": "array", "items": ["type": "string"]],
              "action": ["type": "string", "enum": ["select", "list"], "description": "Padrão select."],
              "screenshot_after": shotAfter],
             ["path"]),
        tool("ax_action", "Age num elemento do ax_tree pelo ID: press, focus, set_value, show_menu, raise.",
             ["id": integer,
              "action": ["type": "string", "enum": ["press", "focus", "set_value", "show_menu", "raise"]],
              "value": ["type": "string", "description": "Texto para set_value."],
              "screenshot_after": shotAfter],
             ["id", "action"]),

        // Área de transferência e utilidades
        tool("clipboard_read", "Lê a área de transferência (texto, arquivos e imagem).", readOnly: true),
        tool("clipboard_write", "Copia texto ou uma imagem (arquivo) para a área de transferência.",
             ["text": string, "image_path": string]),
        tool("wait", "Espera alguns segundos (máx. 30).", ["seconds": number], ["seconds"], readOnly: true),
    ]

    // MARK: Execução

    static func call(_ name: String, _ a: [String: Any]) async -> [String: Any] {
        if AppState.shared.isPaused {
            return error("Controle PAUSADO pelo usuário (⌃⌥⌘. ou menu da barra). Pare e peça para ele retomar.")
        }
        AppState.shared.markActivity()
        do {
            return ["content": try await run(name, a)]
        } catch let e as ToolError {
            return error(e.message)
        } catch {
            return self.error("Erro: \(error.localizedDescription)")
        }
    }

    private static func error(_ msg: String) -> [String: Any] {
        ["content": [text(msg)], "isError": true]
    }

    private static func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }

    private static func image(_ img: CGImage) throws -> [String: Any] {
        ["type": "image", "data": try Screen.jpeg(img).base64EncodedString(), "mimeType": "image/jpeg"]
    }

    private static func num(_ a: [String: Any], _ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
    private static func int(_ a: [String: Any], _ k: String) -> Int? { (a[k] as? NSNumber)?.intValue }
    private static func str(_ a: [String: Any], _ k: String) -> String? {
        guard let s = a[k] as? String, !s.isEmpty else { return nil }
        return s
    }
    private static func strings(_ a: [String: Any], _ k: String) -> [String] { a[k] as? [String] ?? [] }

    private static func requireNum(_ a: [String: Any], _ k: String) throws -> Double {
        guard let v = num(a, k) else { throw ToolError("Falta o parâmetro \(k).") }
        return v
    }

    private static func point(_ a: [String: Any], _ kx: String = "x", _ ky: String = "y") throws -> CGPoint {
        try AppState.shared.toGlobal(x: requireNum(a, kx), y: requireNum(a, ky), space: str(a, "space"))
    }

    private static func regionArg(_ a: [String: Any]) throws -> CGRect? {
        guard let r = a["region"] as? [String: Any] else { return nil }
        return try AppState.shared.toGlobalRect(x: requireNum(r, "x"), y: requireNum(r, "y"),
                                                width: requireNum(r, "width"), height: requireNum(r, "height"),
                                                space: str(a, "space"))
    }

    /// Alvo das ferramentas que "observam": o do último screenshot, ou a tela principal.
    private static var currentTarget: CaptureTarget { AppState.shared.lastShot?.target ?? .display(0) }

    private static func targetName(_ t: CaptureTarget) -> String {
        switch t {
        case .display(let i): return "Tela \(i)"
        case .window(_, let name): return "Janela \(name)"
        }
    }

    /// Captura que vira o novo espaço de coordenadas dos cliques.
    private static func shot(_ target: CaptureTarget, savePath: String? = nil) async throws -> [[String: Any]] {
        let cap = try await Screen.capture(target)
        AppState.shared.lastShot = cap.info
        var note = "\(targetName(target)) — imagem \(cap.image.width)x\(cap.image.height). Use estas coordenadas de imagem nos cliques."
        if case .display = target, Screen.displays().count > 1 {
            note += " Há \(Screen.displays().count) telas: screenshot com display=N."
        }
        if let savePath { note += " Salvo em \(try Screen.save(cap.image, to: savePath))." }
        return [text(note), try image(cap.image)]
    }

    private static func finish(_ a: [String: Any], _ msg: String) async throws -> [[String: Any]] {
        var out = [text(msg)]
        if (a["screenshot_after"] as? Bool) == true {
            try await Task.sleep(nanoseconds: 500_000_000)
            out += try await shot(currentTarget)
        }
        return out
    }

    private static func run(_ name: String, _ a: [String: Any]) async throws -> [[String: Any]] {
        switch name {
        // MARK: Ver
        case "screenshot":
            return try await shot(.display(int(a, "display") ?? 0), savePath: str(a, "save_path"))

        case "screenshot_window":
            let (id, label, _) = try Screen.findWindow(app: str(a, "app"), title: str(a, "title"))
            return try await shot(.window(id, label), savePath: str(a, "save_path"))

        case "zoom":
            let rect = try AppState.shared.toGlobalRect(x: requireNum(a, "x"), y: requireNum(a, "y"),
                                                        width: requireNum(a, "width"), height: requireNum(a, "height"),
                                                        space: str(a, "space"))
            let target: CaptureTarget
            if case .window = currentTarget, str(a, "space") != "global" {
                target = currentTarget
            } else {
                guard let d = Screen.display(containing: CGPoint(x: rect.midX, y: rect.midY)) else {
                    throw ToolError("A região está fora das telas.")
                }
                target = .display(d.index)
            }
            let cap = try await Screen.capture(target, region: rect, maxScale: 3)
            AppState.shared.lastZoom = cap.info
            var note = String(format: "Zoom %.1fx — imagem %dx%d. Para clicar em algo daqui use space=\"zoom\" com as coordenadas desta imagem.",
                              cap.scale / (AppState.shared.lastShot?.scale ?? 1), cap.image.width, cap.image.height)
            if let p = str(a, "save_path") { note += " Salvo em \(try Screen.save(cap.image, to: p))." }
            return [text(note), try image(cap.image)]

        case "ocr":
            let target: CaptureTarget
            if str(a, "app") != nil || str(a, "title") != nil {
                let (id, label, _) = try Screen.findWindow(app: str(a, "app"), title: str(a, "title"))
                target = .window(id, label)
            } else if let d = int(a, "display") {
                target = .display(d)
            } else {
                target = currentTarget
            }
            let region = try regionArg(a)
            let cap = try await Screen.capture(target, region: region, maxEdge: 5000, maxScale: 2)
            let hits = try Sight.recognize(cap, query: str(a, "query"))
            if hits.isEmpty {
                return [text(str(a, "query").map { "Não achei \"\($0)\" em \(targetName(target))." } ?? "Nenhum texto reconhecido.")]
            }
            let lines = hits.prefix(400).map { h in
                "\"\(h.text)\" \(AX.describe(h.rect))\(h.confidence < 0.5 ? " (incerto)" : "")"
            }
            var out = "\(hits.count) trecho(s) em \(targetName(target)):\n" + lines.joined(separator: "\n")
            if AppState.shared.lastShot == nil { out += "\n(Sem screenshot ainda: posições em pontos globais, use space=\"global\".)" }
            return [text(out)]

        case "list_displays":
            return [text(Screen.describeDisplays())]

        case "list_apps":
            return [text(Apps.list())]

        case "list_windows":
            return [text(Apps.windows())]

        case "cursor_position":
            let c = Input.cursor
            let inShot = AppState.shared.toShot(c).map { "(\(Int($0.x)),\(Int($0.y))) no último screenshot" } ?? "fora do último screenshot"
            return [text("Cursor: global (\(Int(c.x)),\(Int(c.y))), \(inShot).\n\(Input.heldDescription())")]

        case "pixel_color":
            guard let raw = a["points"] as? [[NSNumber]], !raw.isEmpty else { throw ToolError("Passe points: [[x, y], ...].") }
            let pts = try raw.prefix(32).map { p -> CGPoint in
                guard p.count >= 2 else { throw ToolError("Cada ponto precisa de [x, y].") }
                return try AppState.shared.toGlobal(x: p[0].doubleValue, y: p[1].doubleValue, space: str(a, "space"))
            }
            return [text(try await Sight.pixelColors(pts))]

        case "wait_for_screen":
            let mode = str(a, "mode") == "change" ? "change" : "stable"
            let msg = try await Sight.waitForScreen(target: currentTarget, region: try regionArg(a), mode: mode,
                                                    timeout: max(0.5, min(num(a, "timeout_s") ?? 10, 120)),
                                                    threshold: max(0.0005, min(num(a, "threshold") ?? 0.01, 1)),
                                                    stableMs: max(100, int(a, "stable_ms") ?? 700))
            return try await finish(a, msg)

        case "capture_sequence":
            let (grid, msg) = try await Sight.sequence(target: currentTarget, region: try regionArg(a),
                                                        count: max(2, min(int(a, "count") ?? 6, 16)),
                                                        intervalMs: max(30, min(int(a, "interval_ms") ?? 250, 10_000)),
                                                        saveDir: str(a, "save_dir"))
            return [text(msg), try image(grid)]

        case "ax_tree":
            let tree = try AX.tree(app: str(a, "app"),
                                   maxNodes: max(10, min(int(a, "max_nodes") ?? 250, 2000)),
                                   maxDepth: max(1, min(int(a, "max_depth") ?? 30, 80)),
                                   includeMenuBar: (a["include_menu_bar"] as? Bool) ?? false)
            return [text(tree)]

        // MARK: Mouse
        case "click":
            try Input.requireAccessibility()
            let p = try point(a)
            let clicks = int(a, "clicks") ?? 1
            let b = str(a, "button") ?? "left"
            try Input.click(at: p, button: b, count: clicks, modifiers: strings(a, "modifiers"))
            return try await finish(a, "Clique \(b) x\(clicks) em global (\(Int(p.x)),\(Int(p.y))).")

        case "move_mouse":
            try Input.requireAccessibility()
            let p = try point(a)
            Input.move(to: p)
            return try await finish(a, "Cursor em global (\(Int(p.x)),\(Int(p.y))).")

        case "drag":
            try Input.requireAccessibility()
            let from = try point(a, "from_x", "from_y"), to = try point(a, "to_x", "to_y")
            let b = str(a, "button") ?? "left"
            let m = strings(a, "modifiers")
            if !m.isEmpty || b != "left" {
                Overlay.shared.hud((m.isEmpty ? "" : Overlay.prettyCombo(m.joined(separator: "+")) + " + ") + "arrastar \(b == "middle" ? "meio" : b == "right" ? "direito" : "")")
            }
            try Input.drag(from: from, to: to, button: b, modifiers: m,
                           duration: int(a, "duration_ms").map { max(30, min(Double($0), 20_000)) / 1000 },
                           holdMs: max(0, min(int(a, "hold_ms") ?? 80, 5000)))
            return try await finish(a, "Arrastei (\(b)) de (\(Int(from.x)),\(Int(from.y))) até (\(Int(to.x)),\(Int(to.y))) global.")

        case "mouse_down":
            try Input.requireAccessibility()
            let b = str(a, "button") ?? "left"
            try Input.mouseDown(button: b, modifiers: strings(a, "modifiers"))
            return [text("Segurando o botão \(b). Mova com move_mouse/mouse_move_relative e solte com mouse_up.")]

        case "mouse_up":
            try Input.requireAccessibility()
            let b = str(a, "button") ?? "left"
            try Input.mouseUp(button: b, modifiers: strings(a, "modifiers"))
            return try await finish(a, "Soltei o botão \(b).")

        case "mouse_move_relative":
            try Input.requireAccessibility()
            let dx = try requireNum(a, "dx"), dy = try requireNum(a, "dy")
            let ms = max(0, min(int(a, "duration_ms") ?? 300, 20_000))
            Input.moveRelative(dx: dx, dy: dy, duration: Double(ms) / 1000, steps: int(a, "steps").map { max(1, min($0, 5000)) })
            return try await finish(a, "Movi relativo dx=\(Int(dx)) dy=\(Int(dy)) em \(ms) ms.")

        case "scroll":
            try Input.requireAccessibility()
            if num(a, "x") != nil, num(a, "y") != nil {
                Input.move(to: try point(a))
                usleep(50_000)
            }
            let dx = int(a, "dx") ?? 0, dy = int(a, "dy") ?? 0
            guard dx != 0 || dy != 0 else { throw ToolError("Passe dx ou dy.") }
            let m = strings(a, "modifiers")
            Overlay.shared.hud((m.isEmpty ? "" : Overlay.prettyCombo(m.joined(separator: "+")) + " ")
                + (dy > 0 ? "↓ " : dy < 0 ? "↑ " : "") + (dx > 0 ? "→ " : dx < 0 ? "← " : "") + "rolando")
            try Input.scroll(dx: dx, dy: dy, modifiers: m, pixels: str(a, "units") == "pixels")
            return try await finish(a, "Rolei dx=\(dx) dy=\(dy).")

        // MARK: Teclado
        case "type_text":
            try Input.requireAccessibility()
            guard let t = a["text"] as? String else { throw ToolError("Falta text.") }
            let preview = t.replacingOccurrences(of: "\n", with: " ↩ ")
            Overlay.shared.hud("⌨︎  " + (preview.count > 34 ? String(preview.prefix(34)) + "…" : preview))
            Input.typeText(t)
            return try await finish(a, "Digitei \(t.count) caractere(s).")

        case "key":
            try Input.requireAccessibility()
            guard let combo = str(a, "keys") else { throw ToolError("Falta keys.") }
            let times = max(1, min(int(a, "repeat") ?? 1, 200))
            let interval = useconds_t(max(0, min(int(a, "interval_ms") ?? 30, 5000))) * 1000
            Overlay.shared.hud(Overlay.prettyCombo(combo) + (times > 1 ? "  ×\(times)" : ""))
            for i in 0..<times {
                if AppState.shared.isPaused { throw ToolError("Pausado pelo usuário após \(i) repetição(ões).") }
                try Input.pressCombo(combo)
                if i < times - 1 { usleep(interval) }
            }
            return try await finish(a, "Pressionei \(combo)\(times > 1 ? " x\(times)" : "").")

        case "hold_keys":
            try Input.requireAccessibility()
            let keys = strings(a, "keys")
            guard !keys.isEmpty else { throw ToolError("Passe keys.") }
            let ms = max(10, min(int(a, "duration_ms") ?? 500, 30_000))
            Overlay.shared.hud("⏵ " + Overlay.prettyCombo(keys.joined(separator: "+")) + "  \(ms) ms")
            try Input.keyDown(keys)
            var waited = 0
            while waited < ms {
                if AppState.shared.isPaused { break }   // a pausa já soltou tudo
                let step = min(100, ms - waited)
                try? await Task.sleep(nanoseconds: UInt64(step) * 1_000_000)
                waited += step
            }
            try Input.keyUp(keys)
            return try await finish(a, "Segurei \(keys.joined(separator: "+")) por \(waited) ms.")

        case "key_down":
            try Input.requireAccessibility()
            let keys = strings(a, "keys")
            guard !keys.isEmpty else { throw ToolError("Passe keys.") }
            Overlay.shared.hud("⏬ " + Overlay.prettyCombo(keys.joined(separator: "+")))
            try Input.keyDown(keys)
            return [text("Segurando \(keys.joined(separator: "+")). Solte com key_up ou release_all.")]

        case "key_up":
            try Input.requireAccessibility()
            let keys = strings(a, "keys")
            guard !keys.isEmpty else { throw ToolError("Passe keys.") }
            try Input.keyUp(keys)
            return try await finish(a, "Soltei \(keys.joined(separator: "+")).")

        case "release_all":
            return [text(Input.releaseAll())]

        // MARK: Apps, janelas, menus
        case "open_app":
            guard let n = str(a, "name") else { throw ToolError("Falta name.") }
            Overlay.shared.hud("↗︎  Abrindo \(n)")
            return try await finish(a, try Apps.open(n))

        case "window_action":
            guard let action = str(a, "action") else { throw ToolError("Falta action.") }
            var frame: CGRect?
            if let x = num(a, "x"), let y = num(a, "y"), let w = num(a, "width"), let h = num(a, "height") {
                frame = CGRect(x: x, y: y, width: w, height: h)
            }
            return try await finish(a, try WindowControl.action(app: str(a, "app"), title: str(a, "title"), action: action, frame: frame))

        case "menu":
            let path = strings(a, "path")
            let select = str(a, "action") != "list"
            if select, !path.isEmpty { Overlay.shared.hud("☰  " + path.joined(separator: " › ")) }
            return try await finish(a, try WindowControl.menu(app: str(a, "app"), path: path, select: select))

        case "ax_action":
            guard let id = int(a, "id"), let action = str(a, "action") else { throw ToolError("Passe id e action.") }
            return try await finish(a, try AX.perform(id: id, action: action, value: a["value"] as? String))

        // MARK: Área de transferência e utilidades
        case "clipboard_read":
            let (t, img) = await Clipboard.read()
            var out = [text(t)]
            if let img {
                let w = CGFloat(img.width), h = CGFloat(img.height)
                let f = min(1, Screen.maxLongEdge / max(w, h))
                if f < 1, let ctx = CGContext(data: nil, width: Int(w * f), height: Int(h * f), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    ctx.interpolationQuality = .high
                    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w * f, height: h * f))
                    if let small = ctx.makeImage() { out.append(try image(small)) }
                } else {
                    out.append(try image(img))
                }
            }
            return out

        case "clipboard_write":
            return [text(try await Clipboard.write(text: a["text"] as? String, imagePath: str(a, "image_path")))]

        case "wait":
            let s = max(0, min(num(a, "seconds") ?? 1, 30))
            try await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
            return [text("Esperei \(s)s.")]

        default:
            throw ToolError("Ferramenta desconhecida: \(name)")
        }
    }
}
