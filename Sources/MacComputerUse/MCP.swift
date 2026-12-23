import Foundation
import CoreGraphics

/// Servidor MCP (transporte Streamable HTTP, respostas em JSON simples).
final class MCPServer {
    let config: Config
    private let sessions = SessionStore()
    static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    init(config: Config) { self.config = config }

    static let instructions = """
    Controla o Mac do usuário: tela, mouse, teclado, janelas, menus e área de transferência.
    CARREGUE as ferramentas de uma vez (screenshot, screenshot_window, batch, click, click_text, key, type_text, wait_for, open_app, ax_tree).
    RÁPIDO: cada chamada custa segundos; o servidor responde em milissegundos. Então:
    - Sequência que você já sabe (clicar → digitar → return): um batch só. Ele para no primeiro erro e devolve o screenshot final.
    - click, click_text, drag, scroll, key, menu, open_app, window_action e ax_action já esperam a tela assentar e devolvem o screenshot: \
    NÃO chame wait nem screenshot depois. Passe screenshot_after=false quando não precisar ver.
    - Carregamento, build, login: wait_for (texto ou janela aparecer/sumir). Render ou animação: wait_for_screen. wait só em último caso.
    - Sabe o nome do botão? click_text direto, sem screenshot antes.
    - Texto longo ou código: paste_text (preserva o que o usuário tinha copiado).
    COORDENADAS: x,y são pixels do ÚLTIMO screenshot ou screenshot_window que você recebeu (origem no topo esquerdo da imagem). \
    space="zoom" usa os pixels do último zoom; space="global" usa pontos globais do macOS ("@g(x,y)" nas listagens). \
    "@(x,y)" nas listagens (ax_tree, ocr, list_windows) já está no espaço do último screenshot.
    Depois de screenshot_window, o clique traz a janela para frente sozinho e acompanha se ela mudar de lugar.
    JANELAS: list_windows mostra "#id"; use window_id quando houver nomes repetidos.
    APPS NATIVOS (Xcode, Finder, Ajustes): click_text, ax_tree com query + ax_action, e menu (barra de menu).
    APPS COM INTERFACE PRÓPRIA (Blender, Unity, Unreal, Godot, jogos, Electron sem acessibilidade): \
    ax_tree vem vazio. Use click_text ou ocr(query=...), zoom para ler painéis pequenos, \
    atalhos de teclado (menu lista os atalhos), e window_action move_resize para fixar o tamanho da janela.
    VIEWPORT 3D / JOGOS: drag com button="middle" (orbitar no Blender), modifiers ["shift"] (pan), \
    duration_ms para movimentos lentos; mouse_move_relative para câmera com cursor travado; \
    hold_keys para andar (ex.: ["w"] por 1500 ms); capture_sequence para ver animação.
    Teclas seguradas com key_down/mouse_down ficam presas até key_up/mouse_up/release_all: sempre solte.
    O usuário pode pausar tudo com ⌃⌥⌘. (ponto); se uma ferramenta disser "pausado", pare e avise.
    Antes de ações irreversíveis (enviar, apagar, publicar, comprar, pagar), confirme com o usuário e nunca as coloque num batch.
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
        case "DELETE":
            if let id = req.headers["mcp-session-id"] { sessions.remove(id) }
            return HTTPResponse(status: 200)
        default: return HTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: req.body) else {
            return .json(rpcError(NSNull(), -32700, "Parse error"), status: 400)
        }
        // Cada conexão do Claude Code recebe um ID no initialize e o repete em todas as chamadas.
        let starting = (json as? [String: Any])?["method"] as? String == "initialize"
        let session = starting ? sessions.create() : sessions.get(req.headers["mcp-session-id"] ?? "default")
        return await Session.$current.withValue(session) {
            var resp = await dispatch(json)
            if starting { resp.headers["Mcp-Session-Id"] = session.id }
            return resp
        }
    }

    private func dispatch(_ json: Any) async -> HTTPResponse {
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
                "serverInfo": ["name": "mac-computer-use", "version": "0.2.0"],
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
        "type": "boolean", "description": "Espera a tela assentar e devolve o screenshot da mesma tela ou janela.",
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
    private static let windowID: [String: Any] = ["type": "integer", "description": "ID da janela (o #número do list_windows)."]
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
              "window_id": windowID,
              "save_path": savePath],
             readOnly: true),
        tool("zoom", "Amplia uma região em resolução nativa (Retina) para ler textos e ícones pequenos. Não muda o espaço dos cliques; para clicar no que viu no zoom use space=\"zoom\".",
             ["x": number, "y": number, "width": number, "height": number, "space": coordSpace, "save_path": savePath],
             ["x", "y", "width", "height"], readOnly: true),
        tool("ocr", "Lê o texto da tela com OCR e devolve cada trecho com a posição para clicar. Com query, acha só onde aparece aquele texto. Funciona em qualquer app, inclusive Blender, Unity, Unreal, Godot e jogos.",
             ["query": ["type": "string", "description": "Texto a procurar (sem diferenciar maiúsculas)."],
              "app": ["type": "string", "description": "Ler só a janela deste app."],
              "title": ["type": "string", "description": "Trecho do título da janela."],
              "window_id": windowID,
              "display": ["type": "integer", "description": "Ler esta tela inteira."],
              "region": region, "space": coordSpace],
             readOnly: true),
        tool("list_displays", "Lista as telas conectadas, com tamanho, posição e escala.", readOnly: true),
        tool("list_apps", "Lista os apps abertos e qual está em foco.", readOnly: true),
        tool("list_windows", "Lista as janelas visíveis com ID, título e posição.",
             ["all": ["type": "boolean", "description": "Inclui as minimizadas e as de outros Spaces."]], readOnly: true),
        tool("cursor_position", "Posição atual do cursor e o que está segurado (teclas e botões).", readOnly: true),
        tool("pixel_color", "Cor exata de um ou mais pontos (hex e RGB). Útil para conferir estado de jogo, barras e indicadores.",
             ["points": ["type": "array", "items": ["type": "array", "items": number, "minItems": 2, "maxItems": 2],
                         "description": "Lista de [x, y]."],
              "space": coordSpace],
             ["points"], readOnly: true),
        tool("wait_for", "Espera um TEXTO aparecer na tela (ou sumir, com gone=true), ou uma JANELA abrir ou fechar (window=true). Devolve assim que acontece, com o screenshot. Use no lugar de wait para carregamento, build, login, diálogos.",
             ["text": ["type": "string", "description": "Texto a esperar."],
              "window": ["type": "boolean", "description": "Espera a janela de app/title em vez de um texto."],
              "gone": ["type": "boolean", "description": "Espera sumir."],
              "app": ["type": "string", "description": "Observa a janela deste app. Padrão: a tela ou janela do último screenshot."],
              "title": ["type": "string", "description": "Trecho do título da janela."],
              "region": region, "space": coordSpace,
              "timeout_s": ["type": "number", "description": "Padrão 15, máximo 120."],
              "screenshot_after": shotAfter],
             readOnly: true),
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
              "title": ["type": "string", "description": "Só a janela com este trecho no título."],
              "query": ["type": "string", "description": "Só elementos que contêm este texto (bem mais curto que a árvore toda)."],
              "role": ["type": "string", "description": "Só este tipo: Button, TextField, CheckBox, Link..."],
              "max_nodes": ["type": "integer", "description": "Padrão 250."],
              "max_depth": ["type": "integer", "description": "Padrão 30."],
              "include_menu_bar": ["type": "boolean"]],
             readOnly: true),

        // Vários passos
        tool("batch", "Executa vários passos em ordem numa chamada só e devolve o screenshot final. Para no primeiro erro e diz o que não rodou. As coordenadas valem para o screenshot que você já tem: se um passo muda a tela, use click_text nos seguintes. Não inclua ações irreversíveis (enviar, apagar, publicar, pagar).",
             ["steps": ["type": "array", "minItems": 1, "maxItems": 30,
                        "description": "Ex.: [{\"tool\":\"click\",\"args\":{\"x\":300,\"y\":80}},{\"tool\":\"type_text\",\"args\":{\"text\":\"oi\"}},{\"tool\":\"key\",\"args\":{\"keys\":\"return\"}},{\"tool\":\"wait_for\",\"args\":{\"text\":\"Pronto\"}}]",
                        "items": ["type": "object",
                                  "properties": ["tool": ["type": "string", "description": "Nome de outra ferramenta deste servidor."],
                                                 "args": ["type": "object"]],
                                  "required": ["tool"]]],
              "screenshot_after": shotAfter],
             ["steps"]),

        // Mouse
        tool("click_text", "Clica num botão, link, campo ou texto pelo NOME, sem precisar de screenshot nem coordenadas. Procura na acessibilidade e depois por OCR. Se houver mais de um, lista as opções em vez de clicar.",
             ["text": string,
              "app": ["type": "string", "description": "Procura na janela deste app. Padrão: a tela ou janela do último screenshot."],
              "title": ["type": "string", "description": "Trecho do título da janela."],
              "window_id": windowID,
              "index": ["type": "integer", "description": "Qual das opções, a partir de 1, quando houver várias."],
              "button": button, "clicks": ["type": "integer"], "modifiers": mods, "screenshot_after": shotAfter],
             ["text"]),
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
        tool("type_text", "Digita texto no campo em foco (acentos e emoji ok; \\n vira Return). Para textos longos ou código prefira paste_text.",
             ["text": string, "screenshot_after": shotAfter], ["text"]),
        tool("paste_text", "Cola um texto no campo em foco de uma vez e devolve à área de transferência o que o usuário tinha copiado. Melhor que type_text para textos longos e código.",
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
             ["app": ["type": "string", "description": "Padrão: app em foco."], "title": string, "window_id": windowID,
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
        tool("wait", "Espera um tempo fixo (máx. 30 s). Último recurso: prefira wait_for ou wait_for_screen, que voltam assim que a tela fica pronta.", ["seconds": number], ["seconds"], readOnly: true),
    ]

    // MARK: Execução

    private static let readOnlyTools = Set(definitions.filter { ($0["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true }
        .compactMap { $0["name"] as? String })
    static let names = Set(definitions.compactMap { $0["name"] as? String })

    /// Ações que devolvem screenshot sem precisar pedir: quase sempre o modelo pediria em seguida.
    private static let shotByDefault: Set<String> = ["click", "click_text", "drag", "scroll", "key", "open_app", "window_action",
                                                     "menu", "ax_action", "wait_for", "batch"]
    /// Ferramentas que já devolvem imagem ou redefinem as coordenadas.
    private static let imageTools: Set<String> = ["screenshot", "screenshot_window", "zoom", "capture_sequence", "clipboard_read"]

    private static func schemaHasShot(_ name: String) -> Bool {
        let d = definitions.first { $0["name"] as? String == name }
        return ((d?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["screenshot_after"] != nil
    }

    static func wantsShot(_ name: String, _ a: [String: Any]) -> Bool {
        guard schemaHasShot(name) else { return false }
        if name == "menu", str(a, "action") == "list" || strings(a, "path").isEmpty { return false }
        return (a["screenshot_after"] as? Bool) ?? shotByDefault.contains(name)
    }

    static func call(_ name: String, _ a: [String: Any]) async -> [String: Any] {
        if AppState.shared.isPaused {
            return error("Controle PAUSADO pelo usuário (⌃⌥⌘. ou menu da barra). Pare e peça para ele retomar.")
        }
        guard names.contains(name) else { return error("Ferramenta desconhecida: \(name)") }
        AppState.shared.markActivity()
        let start = Date()
        var result: [String: Any]
        do {
            if readOnlyTools.contains(name) || name == "release_all" {
                result = ["content": try await perform(name, a)]
            } else {
                // Uma sessão por vez no mouse e no teclado, até o screenshot final da ação.
                result = try await InputGate.shared.run {
                    try Input.requireNotHeldByOther()
                    return name == "batch" ? try await batch(a) : ["content": try await perform(name, a)]
                }
            }
        } catch let e as ToolError {
            result = error(e.message)
        } catch {
            result = self.error("Erro: \(error.localizedDescription)")
        }
        Metrics.record(tool: name, ms: Date().timeIntervalSince(start) * 1000, ok: result["isError"] == nil,
                       steps: (a["steps"] as? [Any])?.count)
        return result
    }

    /// Roda uma ferramenta e, se for o caso, mostra o resultado na tela.
    private static func perform(_ name: String, _ a: [String: Any]) async throws -> [[String: Any]] {
        Session.current.refresh()
        guard wantsShot(name, a) else { return try await run(name, a) }
        // As que já esperaram uma condição não precisam assentar de novo.
        let before = readOnlyTools.contains(name) ? nil : await Observe.begin(observed(name, a))
        let out = try await run(name, a)
        return out + (await show(before, target: observed(name, a)))
    }

    /// O que mostrar depois da ação: a janela pedida, senão a tela ou janela do último screenshot.
    private static func observed(_ name: String, _ a: [String: Any]) -> CaptureTarget {
        if ["click_text", "wait_for"].contains(name), a["app"] != nil || a["title"] != nil || a["window_id"] != nil,
           let w = try? WindowList.find(app: str(a, "app"), title: str(a, "title"), id: int(a, "window_id")), w.onScreen {
            return .window(w.id, w.label)
        }
        // Abrir outro app: a janela antiga não interessa mais.
        if name == "open_app", let f = WindowList.front(),
           let d = Screen.display(containing: CGPoint(x: f.bounds.midX, y: f.bounds.midY)) { return .display(d.index) }
        return currentTarget
    }

    /// Screenshot depois de uma ação que já aconteceu: uma falha aqui não pode parecer falha da ação.
    private static func show(_ before: Observe.Before?, target: CaptureTarget) async -> [[String: Any]] {
        var notes: [String] = []
        do {
            if let before {
                let note = try await Observe.settle(before, maxMs: 3000)
                if !note.isEmpty { notes.append(note) }
                if let f = WindowList.front(), f.id != before.front { notes.append("Janela em foco agora: \(f.label) (#\(f.id)).") }
            }
            let image: [[String: Any]]
            if case .window(let id, _) = target, WindowList.one(id)?.onScreen != true {
                notes.append("A janela fechou ou saiu da tela; mostrando a tela.")
                image = try await shot(.display(0))
            } else {
                image = try await shot(target)
            }
            return (notes.isEmpty ? [] : [text(notes.joined(separator: " "))]) + image
        } catch {
            let why = (error as? ToolError)?.message ?? error.localizedDescription
            return [text("A ação foi feita, mas não consegui o screenshot: \(why)")]
        }
    }

    // MARK: Vários passos

    struct Step {
        let tool: String
        let args: [String: Any]
    }

    /// Valida tudo antes de agir: um erro de digitação no passo 5 não deixa a tela pela metade.
    static func parseSteps(_ a: [String: Any]) throws -> [Step] {
        guard let raw = a["steps"] as? [[String: Any]], !raw.isEmpty else { throw ToolError("Passe steps: [{tool, args}, ...].") }
        guard raw.count <= 30 else { throw ToolError("Máximo de 30 passos por batch.") }
        return try raw.enumerated().map { i, s in
            guard let tool = s["tool"] as? String, names.contains(tool), tool != "batch" else {
                throw ToolError("Passo \(i + 1): ferramenta inválida (\(s["tool"] ?? "vazia")). Nada foi executado.")
            }
            if imageTools.contains(tool), i < raw.count - 1 {
                throw ToolError("Passo \(i + 1): \(tool) só pode ser o último passo, porque você não veria a imagem antes dos seguintes. Nada foi executado.")
            }
            return Step(tool: tool, args: s["args"] as? [String: Any] ?? [:])
        }
    }

    private static func batch(_ a: [String: Any]) async throws -> [String: Any] {
        let steps = try parseSteps(a)
        var log: [String] = []
        var extra: [[String: Any]] = []
        var before: Observe.Before?
        var target = currentTarget
        var failed = false
        let endsWithImage = imageTools.contains(steps.last!.tool)
        let wantShot = wantsShot("batch", a) && !endsWithImage

        for (i, step) in steps.enumerated() {
            do {
                try AppState.shared.checkPaused()
                Session.current.refresh()
                let last = i == steps.count - 1
                if last, wantShot, !readOnlyTools.contains(step.tool) { before = await Observe.begin(observed(step.tool, step.args)) }
                let out = try await run(step.tool, step.args)
                let said = out.compactMap { $0["text"] as? String }.joined(separator: "\n")
                log.append("\(i + 1). \(step.tool): \(said)")
                extra += out.filter { $0["type"] as? String == "image" }
                target = observed(step.tool, step.args)
                // Respiro para o app processar o evento antes do próximo.
                if !last, !readOnlyTools.contains(step.tool) { try await Task.sleep(nanoseconds: 60_000_000) }
            } catch {
                let why = (error as? ToolError)?.message ?? error.localizedDescription
                log.append("\(i + 1). \(step.tool): ERRO: \(why)")
                if i + 1 < steps.count {
                    log.append("Não executei: " + steps[(i + 1)...].enumerated().map { "\(i + 2 + $0.offset). \($0.element.tool)" }.joined(separator: ", "))
                }
                failed = true
                before = nil
                break
            }
        }
        var content = [text(log.joined(separator: "\n"))] + extra
        if AppState.shared.isPaused { return ["content": content, "isError": true] }
        if wantShot || failed { content += await show(before, target: target) }
        return failed ? ["content": content, "isError": true] : ["content": content]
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

    /// Ponto global. Se a captura é de uma janela, garante que é ela que está sob o cursor.
    private static func point(_ a: [String: Any], _ kx: String = "x", _ ky: String = "y", check: Bool = true) async throws -> CGPoint {
        let space = str(a, "space")
        let p = try AppState.shared.toGlobal(x: requireNum(a, kx), y: requireNum(a, ky), space: space)
        let source = space == "zoom" ? AppState.shared.lastZoom : AppState.shared.lastShot
        if check, space != "global", !Input.isHoldingButton, case .window(let id, _)? = source?.target {
            try await WindowList.ensureReachable(p, window: id)
        }
        return p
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

    private static func askedWindow(_ a: [String: Any]) throws -> CaptureTarget? {
        guard str(a, "app") != nil || str(a, "title") != nil || int(a, "window_id") != nil else { return nil }
        let w = try WindowList.find(app: str(a, "app"), title: str(a, "title"), id: int(a, "window_id"))
        return .window(w.id, w.label)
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

    private static func run(_ name: String, _ a: [String: Any]) async throws -> [[String: Any]] {
        switch name {
        // MARK: Ver
        case "screenshot":
            return try await shot(.display(int(a, "display") ?? 0), savePath: str(a, "save_path"))

        case "screenshot_window":
            let w = try WindowList.find(app: str(a, "app"), title: str(a, "title"), id: int(a, "window_id"))
            return try await shot(.window(w.id, w.label), savePath: str(a, "save_path"))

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
            if let w = try askedWindow(a) {
                target = w
            } else if let d = int(a, "display") {
                target = .display(d)
            } else {
                target = currentTarget
            }
            let region = try regionArg(a)
            let cap = try await Screen.capture(target, region: region, limit: .edge(5000), maxScale: 2)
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
            return [text(Apps.windows(all: (a["all"] as? Bool) ?? false))]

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

        case "wait_for":
            let timeout = max(0.5, min(num(a, "timeout_s") ?? 15, 120))
            let gone = (a["gone"] as? Bool) ?? false
            if (a["window"] as? Bool) == true {
                guard str(a, "app") != nil || str(a, "title") != nil else { throw ToolError("window=true precisa de app ou title.") }
                return [text(try await Observe.waitForWindow(app: str(a, "app"), title: str(a, "title"), gone: gone, timeout: timeout))]
            }
            guard let wanted = str(a, "text") else { throw ToolError("Passe text, ou window=true com app ou title.") }
            let region = try regionArg(a)
            return [text(try await Observe.waitForText(wanted, gone: gone, target: { try askedWindow(a) ?? currentTarget },
                                                       region: region, timeout: timeout))]

        case "wait_for_screen":
            let mode = str(a, "mode") == "change" ? "change" : "stable"
            let msg = try await Sight.waitForScreen(target: currentTarget, region: try regionArg(a), mode: mode,
                                                    timeout: max(0.5, min(num(a, "timeout_s") ?? 10, 120)),
                                                    threshold: max(0.0005, min(num(a, "threshold") ?? 0.01, 1)),
                                                    stableMs: max(100, int(a, "stable_ms") ?? 700))
            return [text(msg)]

        case "capture_sequence":
            let (grid, msg) = try await Sight.sequence(target: currentTarget, region: try regionArg(a),
                                                        count: max(2, min(int(a, "count") ?? 6, 16)),
                                                        intervalMs: max(30, min(int(a, "interval_ms") ?? 250, 10_000)),
                                                        saveDir: str(a, "save_dir"))
            return [text(msg), try image(grid)]

        case "ax_tree":
            let tree = try AX.tree(app: str(a, "app"), title: str(a, "title"), query: str(a, "query"), role: str(a, "role"),
                                   maxNodes: max(10, min(int(a, "max_nodes") ?? 250, 2000)),
                                   maxDepth: max(1, min(int(a, "max_depth") ?? 30, 80)),
                                   includeMenuBar: (a["include_menu_bar"] as? Bool) ?? false)
            return [text(tree)]

        // MARK: Mouse
        case "click":
            try Input.requireAccessibility()
            let p = try await point(a)
            let clicks = int(a, "clicks") ?? 1
            let b = str(a, "button") ?? "left"
            try Input.click(at: p, button: b, count: clicks, modifiers: strings(a, "modifiers"))
            return [text("Clique \(b) x\(clicks) em global (\(Int(p.x)),\(Int(p.y))).")]

        case "click_text":
            try Input.requireAccessibility()
            guard let wanted = str(a, "text") else { throw ToolError("Falta text.") }
            let target = try askedWindow(a) ?? currentTarget
            let found = try await Observe.locate(wanted, target: target)
            func options() -> String {
                found.prefix(20).enumerated().map { "\($0.offset + 1). \($0.element.source) \"\($0.element.label)\" \(AX.describe($0.element.rect))" }
                    .joined(separator: "\n")
            }
            guard !found.isEmpty else { throw ToolError("Não achei \"\(wanted)\" em \(targetName(target)).") }
            if found.count > 1, int(a, "index") == nil {
                throw ToolError("Há \(found.count) opções para \"\(wanted)\"; não cliquei. Chame de novo com index:\n\(options())")
            }
            let i = (int(a, "index") ?? 1) - 1
            guard found.indices.contains(i) else { throw ToolError("index fora da lista:\n\(options())") }
            let c = found[i]
            let p = CGPoint(x: c.rect.midX, y: c.rect.midY)
            if case .window(let id, _) = target { try await WindowList.ensureReachable(p, window: id) }
            try Input.click(at: p, button: str(a, "button") ?? "left", count: int(a, "clicks") ?? 1, modifiers: strings(a, "modifiers"))
            return [text("Cliquei em \(c.source) \"\(c.label)\" \(AX.describe(c.rect)).")]

        case "move_mouse":
            try Input.requireAccessibility()
            let p = try await point(a)
            try Input.move(to: p)
            return [text("Cursor em global (\(Int(p.x)),\(Int(p.y))).")]

        case "drag":
            try Input.requireAccessibility()
            let from = try await point(a, "from_x", "from_y"), to = try await point(a, "to_x", "to_y", check: false)
            let b = str(a, "button") ?? "left"
            let m = strings(a, "modifiers")
            if !m.isEmpty || b != "left" {
                Overlay.shared.hud((m.isEmpty ? "" : Overlay.prettyCombo(m.joined(separator: "+")) + " + ") + "arrastar \(b == "middle" ? "meio" : b == "right" ? "direito" : "")")
            }
            try Input.drag(from: from, to: to, button: b, modifiers: m,
                           duration: int(a, "duration_ms").map { max(30, min(Double($0), 20_000)) / 1000 },
                           holdMs: max(0, min(int(a, "hold_ms") ?? 80, 5000)))
            return [text("Arrastei (\(b)) de (\(Int(from.x)),\(Int(from.y))) até (\(Int(to.x)),\(Int(to.y))) global.")]

        case "mouse_down":
            try Input.requireAccessibility()
            let b = str(a, "button") ?? "left"
            try Input.mouseDown(button: b, modifiers: strings(a, "modifiers"))
            return [text("Segurando o botão \(b). Mova com move_mouse/mouse_move_relative e solte com mouse_up.")]

        case "mouse_up":
            try Input.requireAccessibility()
            let b = str(a, "button") ?? "left"
            try Input.mouseUp(button: b, modifiers: strings(a, "modifiers"))
            return [text("Soltei o botão \(b).")]

        case "mouse_move_relative":
            try Input.requireAccessibility()
            let dx = try requireNum(a, "dx"), dy = try requireNum(a, "dy")
            let ms = max(0, min(int(a, "duration_ms") ?? 300, 20_000))
            try Input.moveRelative(dx: dx, dy: dy, duration: Double(ms) / 1000, steps: int(a, "steps").map { max(1, min($0, 5000)) })
            return [text("Movi relativo dx=\(Int(dx)) dy=\(Int(dy)) em \(ms) ms.")]

        case "scroll":
            try Input.requireAccessibility()
            if num(a, "x") != nil, num(a, "y") != nil {
                try Input.move(to: await point(a))
                usleep(50_000)
            }
            let dx = int(a, "dx") ?? 0, dy = int(a, "dy") ?? 0
            guard dx != 0 || dy != 0 else { throw ToolError("Passe dx ou dy.") }
            let m = strings(a, "modifiers")
            Overlay.shared.hud((m.isEmpty ? "" : Overlay.prettyCombo(m.joined(separator: "+")) + " ")
                + (dy > 0 ? "↓ " : dy < 0 ? "↑ " : "") + (dx > 0 ? "→ " : dx < 0 ? "← " : "") + "rolando")
            try Input.scroll(dx: dx, dy: dy, modifiers: m, pixels: str(a, "units") == "pixels")
            return [text("Rolei dx=\(dx) dy=\(dy).")]

        // MARK: Teclado
        case "type_text":
            try Input.requireAccessibility()
            guard let t = a["text"] as? String else { throw ToolError("Falta text.") }
            let preview = t.replacingOccurrences(of: "\n", with: " ↩ ")
            Overlay.shared.hud("⌨︎  " + (preview.count > 34 ? String(preview.prefix(34)) + "…" : preview))
            try Input.typeText(t)
            return [text("Digitei \(t.count) caractere(s).")]

        case "paste_text":
            try Input.requireAccessibility()
            guard let t = a["text"] as? String, !t.isEmpty else { throw ToolError("Falta text.") }
            Overlay.shared.hud("⌘ V  colando \(t.count) caracteres")
            try await Clipboard.paste(t)
            return [text("Colei \(t.count) caractere(s).")]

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
            return [text("Pressionei \(combo)\(times > 1 ? " x\(times)" : "").")]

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
            return [text("Segurei \(keys.joined(separator: "+")) por \(waited) ms.")]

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
            return [text("Soltei \(keys.joined(separator: "+")).")]

        case "release_all":
            return [text(Input.releaseAll())]

        // MARK: Apps, janelas, menus
        case "open_app":
            guard let n = str(a, "name") else { throw ToolError("Falta name.") }
            Overlay.shared.hud("↗︎  Abrindo \(n)")
            return [text(try await Apps.open(n))]

        case "window_action":
            guard let action = str(a, "action") else { throw ToolError("Falta action.") }
            var frame: CGRect?
            if let x = num(a, "x"), let y = num(a, "y"), let w = num(a, "width"), let h = num(a, "height") {
                frame = CGRect(x: x, y: y, width: w, height: h)
            }
            return [text(try await WindowControl.action(app: str(a, "app"), title: str(a, "title"), id: int(a, "window_id"), action: action, frame: frame))]

        case "menu":
            let path = strings(a, "path")
            let select = str(a, "action") != "list"
            if select, !path.isEmpty { Overlay.shared.hud("☰  " + path.joined(separator: " › ")) }
            return [text(try WindowControl.menu(app: str(a, "app"), path: path, select: select))]

        case "ax_action":
            guard let id = int(a, "id"), let action = str(a, "action") else { throw ToolError("Passe id e action.") }
            return [text(try AX.perform(id: id, action: action, value: a["value"] as? String))]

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
            let end = Date().addingTimeInterval(s)
            while Date() < end {
                try AppState.shared.checkPaused()
                try await Task.sleep(nanoseconds: UInt64(max(0, min(0.1, end.timeIntervalSinceNow)) * 1_000_000_000))
            }
            return [text("Esperei \(s)s.")]

        default:
            throw ToolError("Ferramenta desconhecida: \(name)")
        }
    }
}
