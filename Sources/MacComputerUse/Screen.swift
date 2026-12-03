import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

struct DisplayInfo {
    let index: Int
    let id: CGDirectDisplayID
    let bounds: CGRect
    let isMain: Bool
}

struct Capture {
    let image: CGImage
    let bounds: CGRect          // área capturada em pontos globais
    let target: CaptureTarget
    let region: CGRect?

    var scale: CGFloat { CGFloat(image.width) / bounds.width }
    var info: ShotInfo { ShotInfo(target: target, region: region, bounds: bounds, scale: scale) }
}

enum Screen {
    /// Lado maior da imagem enviada ao modelo. Acima disso a API reduz a imagem e as coordenadas se perdem.
    static let maxLongEdge: CGFloat = 1456

    /// Telas ativas: a principal primeiro, depois da esquerda para a direita.
    static func displays() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let main = CGMainDisplayID()
        let sorted = ids.sorted { a, b in
            if a == main { return true }
            if b == main { return false }
            let ba = CGDisplayBounds(a), bb = CGDisplayBounds(b)
            return ba.minX == bb.minX ? ba.minY < bb.minY : ba.minX < bb.minX
        }
        return sorted.enumerated().map {
            DisplayInfo(index: $0.offset, id: $0.element, bounds: CGDisplayBounds($0.element), isMain: $0.element == main)
        }
    }

    static func display(containing p: CGPoint) -> DisplayInfo? {
        displays().first { $0.bounds.contains(p) }
    }

    static func describeDisplays() -> String {
        displays().map { d in
            let b = d.bounds
            return "tela \(d.index)\(d.isMain ? " (principal)" : ""): \(Int(b.width))x\(Int(b.height)) pontos, "
                + "origem global (\(Int(b.minX)),\(Int(b.minY))), \(nativeScale(d.id))x"
        }.joined(separator: "\n")
    }

    /// Pixels físicos por ponto (2 em telas Retina).
    static func nativeScale(_ id: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return 2 }
        let w = CGDisplayBounds(id).width
        return w > 0 ? max(1, CGFloat(mode.pixelWidth) / w) : 2
    }

    static func requirePermission() throws {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw ToolError("Sem permissão de Gravação de Tela. Libere \"Mac Computer Use\" em Ajustes do Sistema > Privacidade e Segurança > Gravação de Tela e reabra o app.")
        }
    }

    /// Acha uma janela visível por app (nome/bundle id) e trecho do título. Sem app: app em foco.
    static func findWindow(app: String?, title: String?) throws -> (CGWindowID, String, CGRect) {
        var pid: pid_t?
        if let app, !app.isEmpty {
            guard let a = Apps.findRunning(app) else { throw ToolError("App \"\(app)\" não está aberto. Veja list_apps.") }
            pid = a.processIdentifier
        } else {
            pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let q = title?.lowercased()
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner == pid,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                  rect.width > 40, rect.height > 40 else { continue }
            let name = (w[kCGWindowName as String] as? String) ?? ""
            if let q, !q.isEmpty, !name.lowercased().contains(q) { continue }
            let ownerName = (w[kCGWindowOwnerName as String] as? String) ?? "?"
            return (id, name.isEmpty ? ownerName : "\(ownerName) — \(name)", rect)
        }
        throw ToolError("Nenhuma janela visível encontrada\(app.map { " para \"\($0)\"" } ?? "")\(title.map { " com título contendo \"\($0)\"" } ?? ""). Veja list_windows.")
    }

    /// Captura uma tela ou janela, com recorte opcional (retângulo global).
    /// maxScale limita os pixels por ponto (1 = tamanho em pontos; 2+ = nitidez Retina).
    static func capture(_ target: CaptureTarget, region: CGRect? = nil,
                        maxEdge: CGFloat = maxLongEdge, maxScale: CGFloat = 1) async throws -> Capture {
        try requirePermission()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let own = content.applications.filter { $0.processID == getpid() }
        let filter: SCContentFilter
        var bounds: CGRect
        var source: CGRect?
        var native: CGFloat = 2

        switch target {
        case .display(let i):
            let ds = displays()
            guard i >= 0, i < ds.count else { throw ToolError("A tela \(i) não existe. Telas:\n\(describeDisplays())") }
            let d = ds[i]
            guard let scd = content.displays.first(where: { $0.displayID == d.id }) else {
                throw ToolError("ScreenCaptureKit não encontrou a tela \(i).")
            }
            filter = SCContentFilter(display: scd, excludingApplications: own, exceptingWindows: [])
            native = nativeScale(d.id)
            bounds = d.bounds
            if let region {
                let r = region.intersection(d.bounds).integral
                guard !r.isNull, r.width >= 1, r.height >= 1 else { throw ToolError("A região está fora da tela \(i).") }
                bounds = r
                source = r.offsetBy(dx: -d.bounds.minX, dy: -d.bounds.minY)
            }
        case .window(let id, _):
            guard let w = content.windows.first(where: { $0.windowID == id }) else {
                throw ToolError("A janela não está mais visível. Rode screenshot_window de novo.")
            }
            filter = SCContentFilter(desktopIndependentWindow: w)
            bounds = w.frame
            if let d = display(containing: CGPoint(x: w.frame.midX, y: w.frame.midY)) { native = nativeScale(d.id) }
            if let region {
                let r = region.intersection(w.frame).integral
                guard !r.isNull, r.width >= 1, r.height >= 1 else { throw ToolError("A região está fora da janela.") }
                source = r.offsetBy(dx: -w.frame.minX, dy: -w.frame.minY)
                bounds = r
            }
        }

        let scale = max(0.05, min(maxScale, native, maxEdge / max(bounds.width, bounds.height)))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((bounds.width * scale).rounded()))
        config.height = max(1, Int((bounds.height * scale).rounded()))
        config.showsCursor = true
        if let source { config.sourceRect = source }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return Capture(image: image, bounds: bounds, target: target, region: region)
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.85) throws -> Data {
        try encode(image, type: .jpeg, quality: quality)
    }

    static func encode(_ image: CGImage, type: UTType, quality: Double = 0.85) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw ToolError("Falha ao codificar a imagem.")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("Falha ao codificar a imagem.") }
        return data as Data
    }

    /// Salva em disco (PNG se o caminho terminar em .png, senão JPEG). Devolve o caminho absoluto.
    static func save(_ image: CGImage, to path: String) throws -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let type: UTType = url.pathExtension.lowercased() == "png" ? .png : .jpeg
        try encode(image, type: type, quality: 0.92).write(to: url)
        return url.path
    }

    /// Bytes RGBA (sRGB) de uma imagem.
    static func rgba(_ image: CGImage) -> (bytes: [UInt8], width: Int, height: Int) {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (bytes, w, h)
    }

    /// Miniatura em tons de cinza, para comparar quadros.
    static func gray(_ image: CGImage, width: Int = 160, height: Int = 100) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        ctx?.interpolationQuality = .medium
        ctx?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    /// Diferença média entre duas miniaturas (0 = iguais, 1 = opostas).
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var sum = 0
        for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count) / 255
    }
}
