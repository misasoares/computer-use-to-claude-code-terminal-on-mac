import Carbon.HIToolbox
import Foundation

/// Tecla física de cada caractere no layout em uso (ABNT2, US, AZERTY...).
enum KeyboardLayout {
    struct Stroke: Equatable {
        let code: CGKeyCode
        let shift: Bool
    }

    private static let lock = NSLock()
    private static var map: [String: Stroke] = [:]

    static func stroke(_ char: String) -> Stroke? { lock.withLock { map[char] } }

    /// Chamar na main thread: as APIs de layout do Carbon exigem.
    static func start() {
        reload()
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { _ in reload() }
    }

    static func reload() {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        let new = build(data, keyboardType: UInt32(LMGetKbdType()))
        lock.withLock { map = new }
    }

    static func build(_ data: Data, keyboardType: UInt32) -> [String: Stroke] {
        var out: [String: Stroke] = [:]
        data.withUnsafeBytes { raw in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for shift in [false, true] {
                // 0–50 e 93–95 são as teclas de caracteres; o resto é teclado numérico, setas e funções.
                for code in Array(0...50) + [93, 94] where ![36, 48, 49].contains(code) {
                    var dead: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var n = 0
                    let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), shift ? UInt32(shiftKey >> 8) : 0,
                                                keyboardType, OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &n, &chars)
                    guard status == noErr, n > 0 else { continue }
                    let s = String(utf16CodeUnits: chars, count: n)
                    // Com shift, letras são a mesma tecla em maiúscula: não entram.
                    if s.lowercased() != s || s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    if out[s] == nil { out[s] = Stroke(code: CGKeyCode(code), shift: shift) }
                }
            }
        }
        return out
    }
}
