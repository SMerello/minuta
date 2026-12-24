import Foundation

/// Las cifras de Inicio (por semana, mes o siempre, comparadas con el período anterior), "Tus pendientes" y
/// cuánto habló cada uno en una llamada. Todo se calcula en el Mac, con lo que ya está guardado.

/// El período de las cifras. "Antes" es el período anterior hasta el mismo momento: un jueves se compara con
/// el lunes a jueves de la semana pasada, no con la semana entera.
enum Periodo: String, CaseIterable {
    case semana, mes, siempre

    var nombre: String {
        switch self {
        case .semana: return "Esta semana"
        case .mes: return "Este mes"
        case .siempre: return "Siempre"
        }
    }

    func rangos(ahora: Date) -> (actual: Range<Date>, antes: Range<Date>?) {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        c.firstWeekday = 2   // la semana parte el lunes
        c.minimumDaysInFirstWeek = 4
        let hasta = ahora.addingTimeInterval(1)
        guard self != .siempre,
              let inicio = c.dateInterval(of: self == .semana ? .weekOfYear : .month, for: ahora)?.start,
              let inicioAntes = c.date(byAdding: self == .semana ? .weekOfYear : .month, value: -1, to: inicio),
              let hastaAntes = c.date(byAdding: self == .semana ? .weekOfYear : .month, value: -1, to: hasta)
        else { return (Date.distantPast..<hasta, nil) }
        return (inicio..<max(hasta, inicio), inicioAntes..<min(max(hastaAntes, inicioAntes), inicio))
    }
}

/// Cuánto habló cada uno en una llamada, en palabras, y cuántas preguntas hizo. Solo cuando se
/// distinguió tu voz de las demás: por la pista de la llamada o, en persona, porque Minuta reconoció tu voz.
struct Voz {
    let tuyas: Int
    let suyas: Int
    let tusPreguntas: Int
    let susPreguntas: Int

    var porcentajeTuyo: Int { Int((Double(tuyas) / Double(tuyas + suyas) * 100).rounded()) }

    init?(transcripcion: String) {
        // "Pistas: Ana, Llamada": la primera es la del micrófono, la tuya. En las líneas, los demás van como "Llamada"
        // o con el nombre de cada voz.
        let tu = transcripcion.grupos(#"(?m)^Pistas: ([^,\n]+)"#)?.first
        var palabras = [0, 0], preguntas = [0, 0]
        for linea in transcripcion.components(separatedBy: "\n") where linea.hasPrefix("[") {
            guard let fin = linea.range(of: "] "), let dos = linea.range(of: ": ", range: fin.upperBound..<linea.endIndex) else { continue }
            let quien = tu.map { linea[fin.upperBound..<dos.lowerBound] != $0 } == true ? 1 : 0
            // Lo que va entre corchetes lo escribió Minuta ("[aquí no se entendió el audio]").
            let dicho = String(linea[dos.upperBound...]).reemplazando(#"\[[^\]]*\]"#, por: "")
            palabras[quien] += dicho.split(whereSeparator: \.isWhitespace).count
            preguntas[quien] += dicho.filter { $0 == "?" }.count
        }
        // Con menos que esto fue una prueba, o alguien que no llegó.
        guard palabras[0] >= 50, palabras[1] >= 50 else { return nil }
        (tuyas, suyas) = (palabras[0], palabras[1])
        (tusPreguntas, susPreguntas) = (preguntas[0], preguntas[1])
    }
}

/// Lo que quedó a tu nombre en las reuniones de las últimas dos semanas y todavía no marcas como listo.
enum Pendientes {
    struct Pendiente {
        let id: String
        let tarea: Reunion.Tarea
        let reunion: Reunion
    }

    private static let clave = "pendientesListos"

    static func deTi(_ reuniones: [Reunion], nombre: String, ahora: Date = Date()) -> [Pendiente] {
        func normal(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        guard let tuyo = normal(nombre).split(whereSeparator: \.isWhitespace).first.map(String.init) else { return [] }
        let listos = Set(UserDefaults.standard.stringArray(forKey: clave) ?? [])
        let desde = ahora.addingTimeInterval(-14 * 86400)
        return reuniones.filter { $0.fecha >= desde }.flatMap { r in
            r.pendientes.compactMap { t -> Pendiente? in
                guard let quien = t.quien,
                      normal(quien).split(whereSeparator: { !$0.isLetter }).contains(where: { $0 == tuyo }) else { return nil }
                let id = "\(r.carpeta.lastPathComponent)|\(t.que)"
                return listos.contains(id) ? nil : Pendiente(id: id, tarea: t, reunion: r)
            }
        }
    }

    static func marcarListo(_ id: String) {
        var listos = UserDefaults.standard.stringArray(forKey: clave) ?? []
        guard !listos.contains(id) else { return }
        listos.append(id)
        UserDefaults.standard.set(Array(listos.suffix(1000)), forKey: clave)
    }
}

extension Pagina {
    /// Los números de un período.
    struct Cifras {
        let palabras: Int, dictados: Int, reuniones: Int, minutos: Int
        let ahorro: Double
        let hablaste: Int?     // % de las palabras que dijiste tú, sumando las llamadas

        init(dictados: [DictadoGuardado], reuniones: [Reunion], en rango: Range<Date>) {
            let d = dictados.filter { rango.contains($0.fecha) }
            let r = reuniones.filter { rango.contains($0.fecha) && $0.transcripcion != nil }   // una carpeta sin grabación no es reunión
            palabras = d.reduce(0) { $0 + $1.palabras }
            self.dictados = d.count
            self.reuniones = r.count
            minutos = r.reduce(0) { $0 + ($1.minutos ?? 0) }
            ahorro = Double(palabras) * (1 / Pagina.escritasPorMinuto - 1 / Pagina.habladasPorMinuto)
                + Double(r.filter { $0.resumen != nil && ($0.minutos ?? 0) >= 5 }.count) * Pagina.minutosPorNotas
            let voces = r.compactMap(\.voz)
            let tuyas = voces.reduce(0) { $0 + $1.tuyas }, suyas = voces.reduce(0) { $0 + $1.suyas }
            hablaste = tuyas + suyas > 0 ? Int((Double(tuyas) / Double(tuyas + suyas) * 100).rounded()) : nil
        }
    }

    /// Promedios conocidos: una persona escribe (teclado) unas 40 palabras por minuto y habla unas 150.
    static let escritasPorMinuto = 40.0
    static let habladasPorMinuto = 150.0
    /// Lo que cuesta pasar en limpio las notas de una reunión: un supuesto fijo, a propósito. Antes se contaba cada
    /// palabra que escribía Claude, y mientras más largas las notas, más "ahorrabas".
    static let minutosPorNotas = 10.0

    /// "Buenas tardes, Santiago.", el período y las cifras, cada una con la del período anterior.
    static func cabezaInicio(nombre: String, dictados: [DictadoGuardado], reuniones: [Reunion], periodo: Periodo,
                             ahora: Date = Date()) -> String {
        let h = Calendar.current.component(.hour, from: ahora)
        let saludo = (5..<12).contains(h) ? "Buenos días" : (12..<20).contains(h) ? "Buenas tardes" : "Buenas noches"
        let nombre = nombre.trimmingCharacters(in: .whitespaces)
        let rangos = periodo.rangos(ahora: ahora)
        let hoy = Cifras(dictados: dictados, reuniones: reuniones, en: rangos.actual)
        let antes = rangos.antes.map { Cifras(dictados: dictados, reuniones: reuniones, en: $0) }
        let cifras: [(rotulo: String, valor: (Cifras) -> String, ayuda: String)] = [
            ("Tiempo ahorrado", { duracionLarga($0.ahorro) },
             "Estimado: lo que te habrías demorado en escribir tus dictados (a \(Int(escritasPorMinuto)) palabras por minuto) " +
             "menos lo que tardaste en decirlos, más \(Int(minutosPorNotas)) minutos por cada reunión con notas."),
            ("Palabras dictadas", { numero($0.palabras) }, "En \(numero(hoy.dictados)) dictados."),
            ("Reuniones", { numero($0.reuniones) }, ""),
            ("En reuniones", { duracionLarga(Double($0.minutos)) }, "La suma de lo que duraron tus reuniones grabadas."),
            ("Hablaste tú", { $0.hablaste.map { "\($0)%" } ?? "—" },
             "De todo lo que se dijo en tus llamadas, cuánto dijiste tú. Las presenciales cuentan solo si Minuta " +
             "reconoció tu voz."),
        ]
        let comparado = periodo == .semana ? "La semana pasada, a esta misma altura" : "El mes pasado, a esta misma altura"
        let periodos = Periodo.allCases.map {
            #"<span class="periodo\#($0 == periodo ? " activo" : "")" role="button" data-accion="periodo" data-valor="\#($0.rawValue)">\#($0.nombre)</span>"#
        }.joined()
        let html = cifras.map { c -> String in
            let previa = antes.map { #"<div class="antes" title="\#(comparado)">antes \#(c.valor($0))</div>"# } ?? ""
            return #"<div class="cifra" title="\#(Markdown.escapar(c.ayuda))"><div class="numero">\#(c.valor(hoy))</div><div class="rotulo">\#(c.rotulo)</div>\#(previa)</div>"#
        }.joined()
        return """
        <div class="cabeza"><div class="saludo">\(Markdown.escapar(saludo + (nombre.isEmpty ? "" : ", " + nombre))).</div>\
        <div class="periodos">\(periodos)</div><div class="cifras">\(html)</div></div>
        """
    }

    /// "Tus pendientes": lo que quedó a tu nombre. La casilla lo marca como listo; la línea de abajo abre la reunión.
    static func pendientes(_ lista: [Pendientes.Pendiente], todos: Bool) -> String {
        guard !lista.isEmpty else { return "" }
        let filas = (todos ? lista : Array(lista.prefix(4))).map { p -> String in
            let sub = (p.tarea.cuando.map { [$0] } ?? []) + [p.reunion.titulo, Reunion.nombreDia(p.reunion.fecha).lowercased()]
            return """
            <div class="pendiente"><div class="casilla" role="button" title="Marcar como listo" data-accion="pendienteListo" data-valor="\(Markdown.escapar(p.id))"></div>\
            <div class="reunion-cuerpo"><div>\(Markdown.escapar(p.tarea.que))</div>\
            <div class="pendiente-sub" role="button" data-accion="abrir" data-valor="\(Markdown.escapar(p.reunion.carpeta.path))">\(Markdown.escapar(sub.joined(separator: " · ")))</div></div></div>
            """
        }.joined()
        let mas = lista.count <= 4 ? "" :
            #"<span class="enlace" role="button" data-accion="verPendientes"><span>\#(todos ? "Ver menos" : "Ver los \(lista.count)")</span></span>"#
        return #"<div class="pendientes"><div class="agenda-titulo">Tus pendientes</div>\#(filas)\#(mas)</div>"#
    }

    /// Bajo el título de una llamada: cuánto hablaste tú y cuántas preguntas hizo cada lado.
    static func habla(_ r: Reunion) -> String {
        guard let v = r.voz else { return "" }
        func preguntas(_ n: Int) -> String { n == 1 ? "1 pregunta" : "\(n) preguntas" }
        return """
        <div class="habla"><div class="habla-barra"><div style="width:\(v.porcentajeTuyo)%"></div></div>\
        Hablaste tú el \(v.porcentajeTuyo)% · hiciste \(preguntas(v.tusPreguntas)) · te hicieron \(preguntas(v.susPreguntas))</div>
        """
    }
}
