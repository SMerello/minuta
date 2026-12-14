import AppKit

/// Lo que le pides al asistente que recuerde ("acuérdate de que…", "anota que…"), en
/// ~/Library/Application Support/Minuta/memoria.md: una línea por cosa, con la fecha. Queda solo en tu Mac,
/// va en el contexto de cada pedido al asistente y se puede editar a mano (Ajustes › Memoria).
enum Memoria {
    static var archivo: URL { Config.soporte.appendingPathComponent("memoria.md") }

    private static let candado = NSLock()

    private static let encabezado = """
    # Lo que Minuta recuerda

    Una cosa por línea. El asistente (⌃⌥⌘) lee este archivo antes de cada pedido.
    Puedes agregar, cambiar o borrar líneas a mano y guardar.


    """

    /// Lo que hay anotado, sin el encabezado. "" si no hay nada.
    static func leer() -> String {
        candado.lock()
        defer { candado.unlock() }
        return notas().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Agrega una línea "- 2026-12-14: …" al final.
    static func anotar(_ hecho: String) {
        let limpio = hecho.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !limpio.isEmpty else { return }
        let fecha = DateFormatter()
        fecha.locale = Locale(identifier: "en_US_POSIX")
        fecha.dateFormat = "yyyy-MM-dd"
        candado.lock()
        defer { candado.unlock() }
        guardar(notas() + ["- \(fecha.string(from: Date())): \(limpio)"])
    }

    /// Borra las líneas que contienen `texto` (sin importar mayúsculas ni tildes). Devuelve cuántas borró.
    @discardableResult
    static func olvidar(_ texto: String) -> Int {
        let buscado = normal(texto.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:\"«»“”").union(.newlines)))
        guard buscado.count >= 3 else { return 0 }   // un trozo tan corto calzaría con casi todo
        candado.lock()
        defer { candado.unlock() }
        let todas = notas()
        let quedan = todas.filter { !normal($0).contains(buscado) }
        guard quedan.count < todas.count else { return 0 }
        guardar(quedan)
        return todas.count - quedan.count
    }

    /// Crea el archivo con el encabezado si no existe y lo abre en TextEdit (para el botón de Ajustes).
    static func abrir() {
        candado.lock()
        if !FileManager.default.fileExists(atPath: archivo.path) { guardar([]) }
        candado.unlock()
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        if FileManager.default.fileExists(atPath: textEdit.path) {
            NSWorkspace.shared.open([archivo], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(archivo)
        }
    }

    // MARK: Interno (con el candado tomado)

    /// Las líneas que escribiste (o anotó el asistente), sin el encabezado ni las líneas vacías del final.
    private static func notas() -> [String] {
        var texto = ((try? String(contentsOf: archivo, encoding: .utf8)) ?? "").replacingOccurrences(of: "\r", with: "")
        if texto.hasPrefix(encabezado.trimmingCharacters(in: .newlines)) {
            texto = String(texto.dropFirst(encabezado.trimmingCharacters(in: .newlines).count))
        }
        var lineas = texto.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        while lineas.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lineas.removeLast() }
        return lineas
    }

    /// Escribe el encabezado y después tus líneas.
    private static func guardar(_ notas: [String]) {
        try? FileManager.default.createDirectory(at: Config.soporte, withIntermediateDirectories: true)
        try? (encabezado + notas.joined(separator: "\n") + (notas.isEmpty ? "" : "\n")).write(to: archivo, atomically: true, encoding: .utf8)
    }

    private static func normal(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
