import Foundation

/// Lo que el asistente (⌃⌥⌘) sabe de ti antes de cada pedido: la fecha y hora de ahora, tu calendario
/// (7 días para atrás y 7 para adelante), lo último de tus reuniones grabadas (TL;DR, decisiones y tareas)
/// y tu memoria. Se arma solo cuando usas el asistente, fuera del hilo principal, y se queda bajo
/// ~25.000 caracteres para que Claude responda rápido. No sale de tu Mac salvo a Claude, junto al pedido.
enum ContextoAsistente {
    static let maximo = 25_000
    private static let maximoMemoria = 5_000
    private static let maximoCalendario = 8_000
    private static let reunionesMaximas = 15

    static func armar(_ ahora: Date = Date()) -> String {
        var partes = ["<ahora>\n\(fechaDeHoy(ahora))\n</ahora>"]
        let memoria = recortar(Memoria.leer(), a: maximoMemoria, desdeElFinal: true)
        partes.append("<memoria>\n\(memoria.isEmpty ? "(Todavía no hay nada anotado.)" : memoria)\n</memoria>")
        partes.append("<calendario>\n\(calendario(ahora))\n</calendario>")
        let usado = partes.reduce(0) { $0 + $1.count } + 40
        partes.append("<reuniones>\n\(reuniones(cabenEn: maximo - usado))\n</reuniones>")
        return partes.joined(separator: "\n\n")
    }

    /// "Hoy es lunes 14 de diciembre de 2026, 15:42 (America/Santiago)."
    static func fechaDeHoy(_ ahora: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_CL")
        f.dateFormat = "EEEE d 'de' MMMM 'de' y, HH:mm"
        return "Hoy es \(f.string(from: ahora)) (\(TimeZone.current.identifier))."
    }

    // MARK: Calendario

    /// Los últimos 7 días y los próximos 7 (desde el inicio de hoy), agrupados por día.
    private static func calendario(_ ahora: Date) -> String {
        let cal = Calendar.current
        let hoy = cal.startOfDay(for: ahora)
        guard let desde = cal.date(byAdding: .day, value: -7, to: hoy),
              let hasta = cal.date(byAdding: .day, value: 8, to: hoy) else { return "(No pude leer el calendario.)" }
        guard let eventos = Calendario.eventos(desde: desde, hasta: hasta) else {
            return "(Minuta no tiene permiso para ver el calendario: no sabes qué reuniones hay. Si te preguntan por una, dilo.)"
        }
        guard !eventos.isEmpty else { return "(No hay eventos en el calendario entre hace 7 días y 7 días más.)" }
        let pasados = eventos.filter { $0.inicio < hoy }
        let proximos = eventos.filter { $0.inicio >= hoy }
        // Lo que viene es lo más preguntado: va primero y, si hay que recortar, se recortan los días pasados.
        var texto = "Desde hoy, los próximos 7 días:\n" + (proximos.isEmpty ? "(nada)\n" : porDia(proximos))
        let pasado = "\nLos últimos 7 días:\n" + (pasados.isEmpty ? "(nada)\n" : porDia(pasados))
        texto = recortar(texto, a: maximoCalendario)
        if texto.count + pasado.count <= maximoCalendario { texto += pasado }
        return texto.trimmingCharacters(in: .newlines)
    }

    private static func porDia(_ eventos: [Evento]) -> String {
        let dia = DateFormatter()
        dia.locale = Locale(identifier: "es_CL")
        dia.dateFormat = "EEEE d 'de' MMMM"
        let hora = DateFormatter()
        hora.dateFormat = "HH:mm"
        var texto = ""
        var ultimoDia = ""
        for e in eventos {
            let nombreDia = dia.string(from: e.inicio)
            if nombreDia != ultimoDia {
                texto += "\(nombreDia.prefix(1).uppercased() + nombreDia.dropFirst()):\n"
                ultimoDia = nombreDia
            }
            var linea = e.todoElDia ? "- Todo el día: \(e.titulo)" : "- \(hora.string(from: e.inicio))–\(hora.string(from: e.fin)) \(e.titulo)"
            if !e.asistentes.isEmpty {
                let nombres = e.asistentes.prefix(8).map(\.nombre)
                linea += " · con " + nombres.joined(separator: ", ") + (e.asistentes.count > 8 ? " y \(e.asistentes.count - 8) más" : "")
            }
            if let lugar = e.lugar, lugar.count <= 80, lugar != e.link?.absoluteString { linea += " · lugar: \(lugar)" }
            if let link = e.link?.absoluteString, link.count <= 100 { linea += " · \(e.app ?? "link"): \(link)" }
            else if let app = e.app { linea += " · por \(app)" }
            if e.rechazado { linea += " (la rechazaste)" }
            texto += linea.replacingOccurrences(of: "\n", with: " ") + "\n"
        }
        return texto
    }

    // MARK: Reuniones

    /// Las últimas reuniones con resumen (la más nueva primero): de qué fue, con quién, en qué quedó y
    /// qué tareas salieron. Si no caben todas, quedan afuera las más viejas.
    private static func reuniones(cabenEn espacio: Int) -> String {
        let fm = FileManager.default
        let carpeta = Config.carpetaReuniones
        let formato = DateFormatter()
        formato.locale = Locale(identifier: "en_US_POSIX")
        formato.dateFormat = "yyyy-MM-dd-HHmm"
        let fecha = DateFormatter()
        fecha.locale = Locale(identifier: "es_CL")
        fecha.dateFormat = "EEEE d 'de' MMMM 'de' y, HH:mm"
        // Solo las carpetas "AAAA-MM-DD-HHMM-tema" (así queda afuera Dictados), de la más nueva a la más vieja.
        let nombres = ((try? fm.contentsOfDirectory(atPath: carpeta.path)) ?? [])
            .filter { $0.count >= 15 && formato.date(from: String($0.prefix(15))) != nil }
            .sorted(by: >)
        var texto = ""
        var cuantas = 0
        for nombre in nombres where cuantas < reunionesMaximas {
            let dir = carpeta.appendingPathComponent(nombre)
            guard let resumen = try? String(contentsOf: dir.appendingPathComponent("resumen.md"), encoding: .utf8),
                  let cuando = formato.date(from: String(nombre.prefix(15))) else { continue }
            let titulo = Reunion.titulo(de: resumen) ?? Reunion.tema(de: nombre)
            var bloque = "### \(titulo) · \(fecha.string(from: cuando))\n"
            if let con = invitados(dir), !con.isEmpty { bloque += "Con: \(con)\n" }
            if let tldr = Reunion.tldr(de: resumen) { bloque += "TL;DR: \(recortar(tldr, a: 500))\n" }
            let decisiones = seccion("decisiones", de: resumen)
            if !decisiones.isEmpty { bloque += "Decisiones: \(recortar(unir(decisiones), a: 600))\n" }
            let tareas = Reunion.tareas(de: resumen)
            if !tareas.isEmpty { bloque += "Tareas: \(recortar(unir(tareas), a: 600))\n" }
            guard texto.count + bloque.count + 1 <= espacio else { break }
            texto += bloque + "\n"
            cuantas += 1
        }
        return texto.isEmpty ? "(No hay reuniones grabadas con resumen.)" : texto.trimmingCharacters(in: .newlines)
    }

    /// Los invitados de info.json (según el calendario), por nombre.
    private static func invitados(_ dir: URL) -> String? {
        guard let datos = try? Data(contentsOf: dir.appendingPathComponent("info.json")),
              let info = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let lista = info["asistentes"] as? [[String: Any]] else { return nil }
        let nombres = lista.compactMap { ($0["nombre"] as? String)?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return nombres.prefix(8).joined(separator: ", ")
    }

    /// Las líneas de una sección "## …" del resumen, sin viñetas ni **. Sin "Nada en esta reunión".
    private static func seccion(_ nombre: String, de texto: String) -> [String] {
        let lineas = texto.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        guard let inicio = lineas.firstIndex(where: { $0.hasPrefix("## ") && $0.dropFirst(3).lowercased().hasPrefix(nombre) })
        else { return [] }
        return lineas[(inicio + 1)...].prefix { !$0.hasPrefix("#") }
            .map { $0.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"^(?:[-*•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "**", with: "") }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("nada en esta reuni") }
    }

    // MARK: Ayudas

    /// Varias líneas en una sola, separadas por "; " (sin el punto final de cada una).
    private static func unir(_ lineas: [String]) -> String {
        lineas.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }.joined(separator: "; ")
    }

    /// Corta un texto largo en `a` caracteres (con "…"). `desdeElFinal`: se queda con lo último (la memoria:
    /// lo más nuevo está abajo).
    private static func recortar(_ texto: String, a maximo: Int, desdeElFinal: Bool = false) -> String {
        guard texto.count > maximo else { return texto }
        return desdeElFinal ? "…" + String(texto.suffix(maximo - 1)) : String(texto.prefix(maximo - 1)) + "…"
    }
}

extension Asistente {
    /// Qué hacer con lo que respondió Claude. La primera línea puede traer una marca:
    /// "[[mostrar]]" (es una respuesta para leer: va a la tarjeta, no se pega), "[[recordar]] …" (anotar en
    /// la memoria) u "[[olvidar]] …" (borrar de la memoria). Sin marca, es texto para pegar donde está el cursor.
    enum Respuesta: Equatable {
        case pegar(String)
        case mostrar(String)
        case recordar([String])
        case olvidar([String])

        init(_ respuesta: String) {
            let texto = respuesta.trimmingCharacters(in: .whitespacesAndNewlines)
            func sinMarca(_ marca: String) -> [String] {
                texto.components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.lowercased().hasPrefix(marca) }
                    .map { String($0.dropFirst(marca.count)).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            let inicio = texto.lowercased()
            if inicio.hasPrefix("[[mostrar]]") {
                let cuerpo = String(texto.dropFirst("[[mostrar]]".count))
                    .replacingOccurrences(of: "**", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                self = .mostrar(cuerpo)
            } else if inicio.hasPrefix("[[recordar]]") {
                self = .recordar(sinMarca("[[recordar]]"))
            } else if inicio.hasPrefix("[[olvidar]]") {
                self = .olvidar(sinMarca("[[olvidar]]"))
            } else {
                self = .pegar(texto)
            }
        }
    }
}
