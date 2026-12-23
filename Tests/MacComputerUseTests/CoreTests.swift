import Carbon.HIToolbox
import XCTest
@testable import MacComputerUse

final class CoordinateTests: XCTestCase {
    private func shot(_ frame: CGRect, scale: CGFloat = 0.5) -> ShotInfo {
        ShotInfo(target: .window(7, "Teste"), region: nil, bounds: frame, scale: scale, frame: frame)
    }

    func testSessoesNaoMisturamCoordenadas() throws {
        let a = Session(id: "a"), b = Session(id: "b")
        a.lastShot = shot(CGRect(x: 100, y: 100, width: 800, height: 600))
        b.lastShot = shot(CGRect(x: 0, y: 0, width: 800, height: 600), scale: 1)
        let pa = try Session.$current.withValue(a) { try AppState.shared.toGlobal(x: 50, y: 50, space: nil) }
        let pb = try Session.$current.withValue(b) { try AppState.shared.toGlobal(x: 50, y: 50, space: nil) }
        XCTAssertEqual(pa, CGPoint(x: 200, y: 200))
        XCTAssertEqual(pb, CGPoint(x: 50, y: 50))
    }

    func testJanelaMovidaCorrigeCoordenadas() throws {
        let s = Session(id: "x")
        s.lastShot = shot(CGRect(x: 100, y: 100, width: 800, height: 600))
        s.refresh { _ in CGRect(x: 300, y: 150, width: 800, height: 600) }
        let p = try Session.$current.withValue(s) { try AppState.shared.toGlobal(x: 50, y: 50, space: nil) }
        XCTAssertEqual(p, CGPoint(x: 400, y: 250))
    }

    func testJanelaRedimensionadaOuFechadaInvalida() {
        let s = Session(id: "x")
        s.lastShot = shot(CGRect(x: 0, y: 0, width: 800, height: 600))
        s.refresh { _ in CGRect(x: 0, y: 0, width: 900, height: 600) }
        let (global, back) = Session.$current.withValue(s) {
            (try? AppState.shared.toGlobal(x: 1, y: 1, space: nil), AppState.shared.toShot(CGPoint(x: 10, y: 10)))
        }
        XCTAssertNil(global)
        XCTAssertNil(back)
        // Voltou ao tamanho original: vale de novo.
        s.refresh { _ in CGRect(x: 0, y: 0, width: 800, height: 600) }
        XCTAssertNil(s.lastShot?.stale)
        s.refresh { _ in nil }
        XCTAssertNotNil(s.lastShot?.stale)
    }

    func testRecorteAcompanhaAJanela() {
        let info = ShotInfo(target: .window(7, "T"), region: nil, bounds: CGRect(x: 120, y: 130, width: 50, height: 50), scale: 2,
                            frame: CGRect(x: 100, y: 100, width: 800, height: 600))
        XCTAssertEqual(info.tracking(CGRect(x: 110, y: 100, width: 800, height: 600)).bounds.origin, CGPoint(x: 130, y: 130))
    }

    func testStoreLimitaSessoes() {
        let store = SessionStore(limit: 2)
        let a = store.get("a")
        _ = store.get("b")
        XCTAssertTrue(store.get("a") === a)
        _ = store.get("c")                       // descarta b, a menos usada
        XCTAssertTrue(store.get("a") === a)
    }
}

final class ImageLimitTests: XCTestCase {
    func testCabeNosLimitesDaAPI() {
        for size in [CGSize(width: 1800, height: 1169), CGSize(width: 1920, height: 1080), CGSize(width: 900, height: 1600),
                     CGSize(width: 3440, height: 1440), CGSize(width: 1400, height: 1400)] {
            for limit in [ImageLimit.standard, .high] {
                let s = limit.scale(for: size, maxScale: 1)
                let w = Int((size.width * s).rounded()), h = Int((size.height * s).rounded())
                XCTAssertLessThanOrEqual(ImageLimit.tokens(w, h), limit.tokens, "\(size)")
                XCTAssertLessThanOrEqual(CGFloat(max(w, h)), limit.edge, "\(size)")
            }
        }
        // O tamanho antigo passava do limite: era a causa do desvio.
        XCTAssertGreaterThan(ImageLimit.tokens(1456, 946), ImageLimit.standard.tokens)
    }

    func testNaoAmpliaNemReduzSemPrecisar() {
        XCTAssertEqual(ImageLimit.standard.scale(for: CGSize(width: 800, height: 600), maxScale: 1), 1)
        XCTAssertEqual(ImageLimit.high.scale(for: CGSize(width: 1800, height: 1169), maxScale: 1), 1)
    }
}

final class WindowTests: XCTestCase {
    private func win(_ id: CGWindowID, pid: pid_t, _ owner: String, _ title: String, layer: Int = 0, alpha: Double = 1,
                     _ r: CGRect = CGRect(x: 0, y: 0, width: 500, height: 500)) -> WindowInfo {
        WindowInfo(id: id, pid: pid, owner: owner, title: title, bounds: r, layer: layer, alpha: alpha, onScreen: true)
    }
    private let p = CGPoint(x: 100, y: 100)

    func testDetectaJanelaPorCima() {
        let top = win(1, pid: 10, "Chrome", "A"), target = win(2, pid: 20, "Finder", "B")
        XCTAssertEqual(WindowList.covering(p, target: 2, in: [top, target], own: 99)?.id, 1)
        XCTAssertNil(WindowList.covering(p, target: 2, in: [target, top], own: 99))
    }

    func testIgnoraOverlayProprioMenusEInvisiveis() {
        let list = [win(1, pid: 99, "MCU", ""), win(3, pid: 5, "Menu", "", layer: 101), win(4, pid: 6, "X", "", alpha: 0),
                    win(2, pid: 20, "Finder", "B")]
        XCTAssertNil(WindowList.covering(p, target: 2, in: list, own: 99))
    }

    func testBuscaComVariosProcessosDoMesmoNome() {
        let list = [win(1, pid: 10, "Electron", "Outro app"), win(2, pid: 11, "Electron", "Cliente Teste · bancada")]
        XCTAssertEqual(WindowList.pick(list, app: "electron", pids: [10, 11], title: "cliente teste", frontPID: nil)?.id, 2)
        XCTAssertNil(WindowList.pick(list, app: "electron", pids: [10, 11], title: "nada", frontPID: nil))
    }

    func testBuscaPeloDonoESoPorTitulo() {
        let list = [win(1, pid: 10, "Chrome", "Preparar versão"), win(2, pid: 11, "Unreal Editor", "Fase 1")]
        XCTAssertEqual(WindowList.pick(list, app: "UnrealEditor", pids: [], title: nil, frontPID: 10)?.id, 2)
        XCTAssertEqual(WindowList.pick(list, app: nil, pids: [], title: "preparar versao", frontPID: 11)?.id, 1)
        XCTAssertEqual(WindowList.pick(list, app: nil, pids: [], title: "Preparar", frontPID: 10)?.id, 1)
    }
}

final class TextTests: XCTestCase {
    private func c(_ l: String, _ r: CGRect, exact: Bool = true, inter: Bool = false) -> TextCandidate {
        TextCandidate(label: l, rect: r, exact: exact, interactive: inter, source: "x")
    }

    func testSemAcentoNemMaiuscula() {
        XCTAssertTrue(Text.contains("Área de Transferência", "area de transferencia"))
        XCTAssertTrue(Text.same(" Salvar ", "salvar"))
        XCTAssertFalse(Text.same("Salvar como", "Salvar"))
    }

    func testBotaoExatoGanhaDoRestoESemDuplicar() {
        let button = CGRect(x: 10, y: 10, width: 80, height: 20)
        let all = [c("Salvar como…", CGRect(x: 200, y: 10, width: 90, height: 20), exact: false, inter: true),
                   c("Salvar", button, inter: true), c("Salvar", button.insetBy(dx: 10, dy: 4)),
                   c("Salvar", CGRect(x: 0, y: 0, width: 400, height: 40), inter: true)]
        let best = TextCandidate.best(all)
        XCTAssertEqual(best.count, 1)
        XCTAssertEqual(best.first?.rect, button)
    }

    func testAmbiguidadeEmOrdemDeLeitura() {
        let best = TextCandidate.best([c("OK", CGRect(x: 300, y: 200, width: 40, height: 20)), c("OK", CGRect(x: 10, y: 20, width: 40, height: 20))])
        XCTAssertEqual(best.map(\.rect.minX), [10, 300])
    }
}

final class SettleTests: XCTestCase {
    private let a = [UInt8](repeating: 0, count: 100), b = [UInt8](repeating: 200, count: 100)

    func testEsperaMudarEDepoisParar() {
        var d = SettleDetector(baseline: a, maxMs: 3000)
        XCTAssertEqual(d.feed(a, at: 50), .waiting)
        XCTAssertEqual(d.feed(b, at: 300), .waiting)
        XCTAssertEqual(d.feed(b, at: 400), .waiting)
        XCTAssertEqual(d.feed(b, at: 500), .settled)
    }

    func testSemMudancaECursorPiscando() {
        var d = SettleDetector(baseline: a, maxMs: 3000)
        var caret = a; caret[5] = 255
        XCTAssertEqual(d.feed(caret, at: 100), .waiting)
        XCTAssertEqual(d.feed(a, at: 510), .noChange)
    }

    func testAnimacaoInfinitaTemLimite() {
        var d = SettleDetector(baseline: a, maxMs: 1000)
        var last = SettleDetector.Outcome.waiting
        for i in 1...10 { last = d.feed(i % 2 == 0 ? a : b, at: Double(i) * 100) }
        XCTAssertEqual(last, .timeout)
    }
}

final class BatchTests: XCTestCase {
    private func steps(_ names: [String]) -> [String: Any] { ["steps": names.map { ["tool": $0, "args": [String: Any]()] as [String: Any] }] }

    func testValidaAntesDeExecutar() throws {
        XCTAssertEqual(try Tools.parseSteps(steps(["click", "type_text", "screenshot"])).count, 3)
        XCTAssertThrowsError(try Tools.parseSteps(steps(["click", "nao_existe"])))
        XCTAssertThrowsError(try Tools.parseSteps(steps(["batch"])))
        XCTAssertThrowsError(try Tools.parseSteps(steps(["screenshot", "click"])))
        XCTAssertThrowsError(try Tools.parseSteps(["steps": [Any]()]))
        XCTAssertThrowsError(try Tools.parseSteps(steps(Array(repeating: "key", count: 31))))
    }

    func testParaNoPrimeiroErro() async {
        let r = await Session.$current.withValue(Session(id: "t")) {
            await Tools.call("batch", ["steps": [["tool": "list_displays"], ["tool": "wait_for", "args": [String: Any]()], ["tool": "list_apps"]],
                                       "screenshot_after": false])
        }
        XCTAssertEqual(r["isError"] as? Bool, true)
        let said = ((r["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(said.contains("2. wait_for: ERRO"), said)
        XCTAssertTrue(said.contains("Não executei: 3. list_apps"), said)
    }

    func testScreenshotPadrao() {
        XCTAssertTrue(Tools.wantsShot("click", [:]))
        XCTAssertFalse(Tools.wantsShot("click", ["screenshot_after": false]))
        XCTAssertFalse(Tools.wantsShot("type_text", [:]))
        XCTAssertFalse(Tools.wantsShot("menu", ["path": ["File"], "action": "list"]))
        XCTAssertFalse(Tools.wantsShot("list_apps", ["screenshot_after": true]))
    }
}

final class GateTests: XCTestCase {
    func testAcoesDeSessoesDiferentesNaoSeSobrepoem() async throws {
        let gate = InputGate()
        let box = Counter()
        try await withThrowingTaskGroup(of: Void.self) { g in
            for _ in 0..<8 {
                g.addTask { try await gate.run { await box.enter(); try await Task.sleep(nanoseconds: 5_000_000); await box.leave() } }
            }
            try await g.waitForAll()
        }
        let peak = await box.peak
        XCTAssertEqual(peak, 1)
    }

    func testErroLiberaAVezEEsperaTemLimite() async throws {
        let gate = InputGate()
        do { try await gate.run { throw ToolError("x") } } catch {}
        let v = try await gate.run(timeout: 0.2) { 1 }
        XCTAssertEqual(v, 1)
        let long = Task { try await gate.run { try await Task.sleep(nanoseconds: 600_000_000) } }
        try await Task.sleep(nanoseconds: 80_000_000)
        do { _ = try await gate.run(timeout: 0.1) { 1 }; XCTFail("devia desistir") } catch {}
        try await long.value
    }

    private actor Counter {
        var now = 0, peak = 0
        func enter() { now += 1; peak = max(peak, now) }
        func leave() { now -= 1 }
    }
}

final class KeyTests: XCTestCase {
    func testCombos() {
        func check(_ c: String, _ m: [String], _ k: String) {
            let r = Input.splitCombo(c)
            XCTAssertEqual(r.mods, m, c); XCTAssertEqual(r.key, k, c)
        }
        check("cmd+shift+T", ["cmd", "shift"], "t")
        check("+", [], "+")
        check("cmd++", ["cmd"], "+")
        check("num+", [], "num+")
        check("cmd+num+", ["cmd"], "num+")
        check("return", [], "return")
    }

    func testLayouts() throws {
        func map(_ id: String) throws -> [String: KeyboardLayout.Stroke] {
            let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
            let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
            let src = try XCTUnwrap(list?.first, id)
            let ptr = try XCTUnwrap(TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData))
            return KeyboardLayout.build(Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data, keyboardType: UInt32(LMGetKbdType()))
        }
        let us = try map("com.apple.keylayout.US")
        XCTAssertEqual(us["a"], .init(code: 0, shift: false))
        XCTAssertEqual(us["/"], .init(code: 44, shift: false))
        XCTAssertEqual(us["?"], .init(code: 44, shift: true))
        let abnt = try map("com.apple.keylayout.Brazilian-ABNT2")
        XCTAssertEqual(abnt["c"]?.code, 8)
        XCTAssertNotEqual(abnt[";"], us[";"], "no ABNT2 o ; fica em outra tecla")
        XCTAssertNotNil(abnt["ç"])
    }
}

final class PauseTests: XCTestCase {
    /// Movimento de 5 s (sem deslocar o cursor) interrompido pela pausa em ~0,2 s.
    func testPausaInterrompeMovimentoNoMeio() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { AppState.shared.togglePause() }
        defer { if AppState.shared.isPaused { AppState.shared.togglePause() } }
        let start = Date()
        XCTAssertThrowsError(try Input.moveRelative(dx: 0, dy: 0, duration: 5, steps: nil))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }
}
