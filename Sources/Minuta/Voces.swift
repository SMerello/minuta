import Foundation

/// Las voces de cada reunión. procesar.py las separa ("Persona 1", "Persona 2" o el nombre, si ya la conoce) y deja la
/// huella de cada una en `voces.json` de la reunión. Al ponerle nombre a una, su huella pasa a
/// ~/Library/Application Support/Minuta/voces.json ({nombre: [huellas]}) y desde ahí se reconoce sola.
/// Para olvidar a alguien, se borra su nombre de ese archivo. Nada de esto sale del Mac.
enum Voces {
    private typealias Huellas = [String: [Double]]
    private static var conocidas: URL { Config.soporte.appendingPathComponent("voces.json") }
    private static let maximo = 10   // huellas por persona: las últimas

    private static func deReunion(_ carpeta: URL) -> Huellas {
        (try? Data(contentsOf: carpeta.appendingPathComponent("voces.json")))
            .flatMap { try? JSONDecoder().decode(Huellas.self, from: $0) } ?? [:]
    }

    /// Las de esta reunión, menos la tuya.
    static func nombrables(_ carpeta: URL) -> Set<String> { Set(deReunion(carpeta).keys).subtracting([Config.nombre]) }

    /// La transcripción separó voces de la pista de la llamada.
    static func enLlamada(_ transcripcion: String?) -> Bool {
        guard let t = transcripcion?.prefix(600) else { return false }
        return t.contains("\nVoces: ") && t.components(separatedBy: "\n").contains { $0.hasPrefix("Pistas: ") && $0.contains("Llamada") }
    }

    struct Problema: LocalizedError {
        let errorDescription: String?
    }

    /// Cambia `etiqueta` por `nombre` en la transcripción, las notas y la minuta, y guarda su huella.
    static func nombrar(_ etiqueta: String, como escrito: String, en carpeta: URL) throws {
        let nombre = escrito.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nombre.isEmpty, nombre.count <= 40, nombre.rangeOfCharacter(from: CharacterSet(charactersIn: ":[],\n")) == nil,
              nombre != "Llamada", nombre != "Alguien" else {
            throw Problema(errorDescription: "Escribe un nombre de hasta 40 letras, sin dos puntos, comas ni corchetes.")
        }
        var voces = deReunion(carpeta)
        guard let huella = voces[etiqueta], nombre != etiqueta else { return }

        // Primero las huellas conocidas: si ese archivo está dañado, no se toca nada.
        var todas: [String: [[Double]]] = [:]
        if FileManager.default.fileExists(atPath: conocidas.path) {
            todas = try JSONDecoder().decode([String: [[Double]]].self, from: Data(contentsOf: conocidas))
        }
        todas[nombre] = Array(((todas[nombre] ?? []) + [huella]).suffix(maximo))
        try JSONEncoder().encode(todas).write(to: conocidas, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: conocidas.path)

        let palabra = #"(?<![\p{L}\d])"# + NSRegularExpression.escapedPattern(for: etiqueta) + #"(?![\p{L}\d])"#
        let por = NSRegularExpression.escapedTemplate(for: nombre)
        for archivo in ["transcripcion.md", "resumen.md", "minuta.md"] {
            let url = carpeta.appendingPathComponent(archivo)
            guard var texto = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if archivo == "transcripcion.md" {
                texto = texto.reemplazando(#"(?m)^(\[[\d:]+\] )"# + NSRegularExpression.escapedPattern(for: etiqueta) + ":", por: "$1\(por):")
                texto = texto.reemplazando(#"(?m)^(Voces: .*?)"# + palabra, por: "$1\(por)")
                if etiqueta == "Llamada", !texto.prefix(600).contains("\nVoces: ") {
                    texto = texto.reemplazando(#"(?m)\A((?:.+\n)*?Pistas: .*)$"#, por: "$1\nVoces: \(por)")
                }
            } else if etiqueta.hasPrefix("Persona ") {
                texto = texto.reemplazando(palabra, por: por)   // "Llamada" es una palabra común: en las notas no se toca
            }
            try texto.write(to: url, atomically: true, encoding: .utf8)
        }
        voces[etiqueta] = nil
        voces[nombre] = huella
        try JSONEncoder().encode(voces).write(to: carpeta.appendingPathComponent("voces.json"), options: .atomic)
    }
}
