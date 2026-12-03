import AppKit
import Vision

/// Ferramentas de "enxergar": OCR, espera por mudança na tela, sequência de quadros, cor de pixel.
/// Essenciais em apps que desenham a própria interface (Blender, Unity, Unreal, Godot, jogos),
/// onde a árvore de acessibilidade não mostra nada.
enum Sight {
    struct TextHit {
        let text: String
        let rect: CGRect    // global
        let confidence: Float
    }

    /// OCR com o Vision. Com query, devolve só os trechos que contêm o texto, com a caixa do trecho exato.
    static func recognize(_ cap: Capture, query: String?) throws -> [TextHit] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["pt-BR", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cap.image).perform([request])

        let area = cap.bounds
        func toGlobal(_ bb: CGRect) -> CGRect {
            let x: CGFloat = area.minX + bb.minX * area.width
            let y: CGFloat = area.minY + (1 - bb.maxY) * area.height
            let w: CGFloat = bb.width * area.width
            let h: CGFloat = bb.height * area.height
            return CGRect(x: x, y: y, width: w, height: h)
        }

        let q = query?.lowercased().trimmingCharacters(in: .whitespaces)
        var hits: [TextHit] = []
        for obs in request.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            if let q, !q.isEmpty {
                let lower = cand.string.lowercased()
                guard let r = lower.range(of: q) else { continue }
                // Converte o range da versão minúscula para a original (mesmo tamanho em quase todos os casos).
                let start = cand.string.index(cand.string.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: r.lowerBound))
                let end = cand.string.index(start, offsetBy: lower.distance(from: r.lowerBound, to: r.upperBound), limitedBy: cand.string.endIndex) ?? cand.string.endIndex
                let box = (try? cand.boundingBox(for: start..<end))?.boundingBox ?? obs.boundingBox
                hits.append(TextHit(text: cand.string, rect: toGlobal(box), confidence: cand.confidence))
            } else {
                hits.append(TextHit(text: cand.string, rect: toGlobal(obs.boundingBox), confidence: cand.confidence))
            }
        }
        // Ordem de leitura: de cima para baixo, da esquerda para a direita.
        return hits.sorted { abs($0.rect.minY - $1.rect.minY) > 6 ? $0.rect.minY < $1.rect.minY : $0.rect.minX < $1.rect.minX }
    }

    /// Espera a tela mudar (mode change) ou parar de mudar (mode stable).
    static func waitForScreen(target: CaptureTarget, region: CGRect?, mode: String, timeout: Double,
                              threshold: Double, stableMs: Int) async throws -> String {
        let start = Date()
        func thumb() async throws -> [UInt8] {
            let cap = try await Screen.capture(target, region: region, maxEdge: 400)
            return Screen.gray(cap.image)
        }
        let baseline = try await thumb()
        var previous = baseline
        var stableSince: Date?
        var maxDiff = 0.0
        while Date().timeIntervalSince(start) < timeout {
            if AppState.shared.isPaused { throw ToolError("Pausado pelo usuário.") }
            try await Task.sleep(nanoseconds: 120_000_000)
            let frame = try await thumb()
            let elapsed = String(format: "%.1fs", Date().timeIntervalSince(start))
            if mode == "change" {
                let d = Screen.difference(baseline, frame)
                maxDiff = max(maxDiff, d)
                if d >= threshold { return "A tela mudou após \(elapsed) (diferença \(String(format: "%.3f", d)))." }
            } else {
                let d = Screen.difference(previous, frame)
                if d < threshold {
                    if stableSince == nil { stableSince = Date() }
                    if Date().timeIntervalSince(stableSince!) * 1000 >= Double(stableMs) {
                        return "A tela estabilizou após \(elapsed)."
                    }
                } else {
                    stableSince = nil
                }
                previous = frame
            }
        }
        let msg = mode == "change"
            ? "A tela NÃO mudou em \(Int(timeout))s (maior diferença \(String(format: "%.3f", maxDiff)))."
            : "A tela NÃO estabilizou em \(Int(timeout))s (continua mudando)."
        throw ToolError(msg)
    }

    /// Vários quadros em sequência, montados numa grade numerada (para ver animação e gameplay).
    static func sequence(target: CaptureTarget, region: CGRect?, count: Int, intervalMs: Int,
                         saveDir: String?) async throws -> (CGImage, String) {
        let cols = Int(ceil(sqrt(Double(count))))
        let rows = Int(ceil(Double(count) / Double(cols)))
        let gap: CGFloat = 4
        let cellMax = (Screen.maxLongEdge - gap * CGFloat(max(cols, rows) + 1)) / CGFloat(max(cols, rows))

        var frames: [(CGImage, Double)] = []
        let t0 = Date()
        for i in 0..<count {
            if AppState.shared.isPaused { throw ToolError("Pausado pelo usuário.") }
            let tick = Date()
            let cap = try await Screen.capture(target, region: region, maxEdge: cellMax)
            frames.append((cap.image, Date().timeIntervalSince(t0) * 1000))
            if i < count - 1 {
                let spent = Date().timeIntervalSince(tick) * 1000
                let remaining = Double(intervalMs) - spent
                if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000)) }
            }
        }

        var savedTo: String?
        if let saveDir, !saveDir.isEmpty {
            let dir = (saveDir as NSString).expandingTildeInPath
            for (i, f) in frames.enumerated() {
                _ = try Screen.save(f.0, to: (dir as NSString).appendingPathComponent(String(format: "quadro_%02d.png", i + 1)))
            }
            savedTo = dir
        }

        let cw = CGFloat(frames[0].0.width), ch = CGFloat(frames[0].0.height)
        let width = Int(gap + CGFloat(cols) * (cw + gap)), height = Int(gap + CGFloat(rows) * (ch + gap))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ToolError("Falha ao montar a grade.")
        }
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: max(11, cw / 18), weight: .bold),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor(srgbRed: 1, green: 0.45, blue: 0.1, alpha: 0.9),
        ]
        for (i, f) in frames.enumerated() {
            let col = i % cols, row = i / cols
            let x = gap + CGFloat(col) * (cw + gap)
            let y = CGFloat(height) - gap - CGFloat(row + 1) * ch - CGFloat(row) * gap
            ctx.draw(f.0, in: CGRect(x: x, y: y, width: cw, height: ch))
            (" \(i + 1) " as NSString).draw(at: CGPoint(x: x + 4, y: y + ch - max(11, cw / 18) - 8), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let grid = ctx.makeImage() else { throw ToolError("Falha ao montar a grade.") }

        let times = frames.enumerated().map { "\($0.offset + 1)=\(Int($0.element.1))ms" }.joined(separator: " ")
        var text = "\(count) quadros em grade \(cols)x\(rows), lidos da esquerda para a direita, de cima para baixo. Tempos: \(times)."
        if let savedTo { text += " Quadros em resolução de grade salvos em \(savedTo)." }
        return (grid, text)
    }

    /// Cor de pixel em pontos globais.
    static func pixelColors(_ points: [CGPoint]) async throws -> String {
        var lines: [String] = []
        for p in points {
            guard let d = Screen.display(containing: p) else {
                lines.append("(\(Int(p.x)),\(Int(p.y))) global: fora das telas")
                continue
            }
            let cap = try await Screen.capture(.display(d.index), region: CGRect(x: floor(p.x), y: floor(p.y), width: 1, height: 1),
                                               maxScale: 1)
            let px = Screen.rgba(cap.image)
            let r = px.bytes[0], g = px.bytes[1], b = px.bytes[2]
            let label = AppState.shared.toShot(p).map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "global (\(Int(p.x)),\(Int(p.y)))"
            lines.append("\(label): #\(String(format: "%02X%02X%02X", r, g, b)) rgb(\(r),\(g),\(b))")
        }
        return lines.joined(separator: "\n")
    }
}
