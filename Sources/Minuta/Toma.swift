import Foundation

/// Un dictado en curso. Junta el audio (16 kHz mono) y, mientras sigues hablando, lo corta en trozos
/// en los silencios: cada trozo se transcribe al tiro, así al terminar solo falta el último. Si es largo,
/// Claude lo ordena completo al final (ya abierto desde los 4 s, para no esperar a que parta): ordenarlo
/// por partes era más rápido, pero cuando divagabas el texto quedaba enredado.
final class Toma {
    let desde = Date()

    /// Un trozo se corta después de este largo, en el primer silencio…
    private static let trozoMinimo = 8 * 16_000
    /// …y si no hay silencio, igual se corta aquí (en el momento más callado de los últimos 2 s).
    private static let trozoMaximo = 20 * 16_000
    /// Desde este largo (≈ 3 minutos hablando) el ordenado pasa por una segunda revisión. Con la regla de
    /// "edición, no resumen", Opus ya no perdía nada en dictados de 2 minutos sin revisar, y revisar
    /// duplicaba la espera (25–40 s); se deja solo para los muy largos, donde más se escapa algo.
    static let palabrasParaRevisar = 250
    /// Claude se abre a los 4 s de dictado: lo más corto casi nunca llega a 25 palabras.
    private static let abrirClaude: TimeInterval = 4

    private let candado = NSLock()
    private var muestras: [Float] = []
    private var cortado = 0                  // hasta dónde ya se mandó a transcribir
    private var trozos = 0
    private var crudos: [Int: String] = [:]  // lo que entendió Whisper de cada trozo
    private var fallo: Error?
    private var ordenador: Ordenador?
    private var intentoClaude = false
    private var descartada = false
    /// Para el asistente: tu calendario, tus últimas reuniones y tu memoria (se arma mientras hablas).
    private var contexto: String?
    private let armandoContexto = DispatchGroup()
    private(set) var nivel: Float = 0

    private let colaTrozos = DispatchQueue(label: "ai.caravana.minuta.trozos")   // de a uno y en orden
    private var ultimoTexto = ""   // solo se usa dentro de colaTrozos
    private let transcribiendo = DispatchGroup()

    /// Llega desde el micrófono (hilo de audio).
    func agregar(_ nuevas: [Float]) {
        let energia = nuevas.reduce(0) { $0 + $1 * $1 } / Float(max(nuevas.count, 1))
        candado.lock()
        muestras.append(contentsOf: nuevas)
        nivel = nivelDeVoz(decibeles: 10 * log10(max(energia, 1e-16)))
        candado.unlock()
    }

    /// Cada 0,25 s (hilo principal).
    /// Es un pedido al asistente (⌃⌥⌘): Claude no ordena el texto, sino que hace lo que pediste.
    private(set) var esAsistente = false

    /// Desde ya es un pedido al asistente: se abre Claude con sus instrucciones (y se cierra el de ordenar).
    func pasarAAsistente() {
        candado.lock()
        guard !esAsistente else { return candado.unlock() }
        esAsistente = true
        intentoClaude = true
        let anterior = ordenador
        ordenador = nil
        candado.unlock()
        anterior?.cerrar()
        // Mientras sigues hablando: lo que el asistente tiene que saber de ti (fuera del hilo principal).
        armandoContexto.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let armado = ContextoAsistente.armar()
            candado.lock()
            contexto = armado
            candado.unlock()
            armandoContexto.leave()
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let nuevo = Ordenador(instrucciones: Dictado.instruccionesDelAsistente())
            candado.lock()
            if descartada { nuevo?.cerrar() } else { ordenador = nuevo }
            candado.unlock()
        }
    }

    func revisar() {
        if !intentoClaude, Dictado.ordenarConIA, Date().timeIntervalSince(desde) >= Self.abrirClaude {
            intentoClaude = true
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let nuevo = Ordenador()
                candado.lock()
                if descartada { nuevo?.cerrar() } else { ordenador = nuevo }
                candado.unlock()
            }
        }
        candado.lock()
        let total = muestras.count
        let pendiente = total - cortado
        var corte: Int?
        if pendiente >= Self.trozoMinimo {
            let ultimos = Array(muestras[(total - 6_400)..<total])   // 0,4 s
            if Self.decibeles(ultimos) < Self.umbralSilencio(muestras, desde: cortado, hasta: total) {
                corte = total - 3_200            // al medio del silencio
            } else if pendiente >= Self.trozoMaximo {
                corte = Self.momentoMasCallado(muestras, desde: total - 32_000, hasta: total)
            }
        }
        var trozo: [Float] = []
        var numero = 0
        if let corte {
            trozo = Array(muestras[cortado..<corte])
            cortado = corte
            numero = trozos
            trozos += 1
        }
        candado.unlock()
        if corte != nil { procesar(trozo, numero) }
    }

    /// Ya no se graba: manda el último trozo y, cuando todo esté listo, entrega el texto.
    /// `seleccion`: el texto que tenías seleccionado, solo para el asistente.
    func cerrar(seleccion: String? = nil, alOrdenar: @escaping () -> Void,
                alTerminar: @escaping (Result<Dictado.Entrega?, Error>) -> Void) {
        candado.lock()
        let segundos = Double(muestras.count) / 16_000
        let resto = Array(muestras[cortado...])
        let numero = trozos
        if resto.count >= 4_800 { trozos += 1 }   // menos de 0,3 s es un clic, no una palabra
        candado.unlock()
        guard segundos >= 0.6 else {
            cerrarClaude()
            return alTerminar(.success(nil))
        }
        guardarAudio()
        if resto.count >= 4_800 { procesar(resto, numero) }

        transcribiendo.notify(queue: .global(qos: .userInitiated)) { [self] in
            candado.lock()
            let crudo = (0..<trozos).compactMap { crudos[$0] }.filter { !$0.isEmpty }.joined(separator: " ")
            let error = fallo
            candado.unlock()
            if crudo.isEmpty {
                cerrarClaude()
                return alTerminar(error.map { .failure($0) } ?? .success(nil))
            }
            if esAsistente { return pedirAlAsistente(crudo, seleccion: seleccion, alPensar: alOrdenar, alTerminar: alTerminar) }
            // Corto: sale tal cual, sin esperar a Claude aunque ya estuviera ordenando.
            guard Dictado.valeLaPenaOrdenar(crudo) else {
                cerrarClaude()
                return alTerminar(.success(Dictado.Entrega(texto: crudo, original: nil, sinOrdenar: false)))
            }
            alOrdenar()
            let entregar = { [self] (ordenado: String?) in
                cerrarClaude()
                alTerminar(.success(Dictado.Entrega(texto: ordenado ?? crudo, original: ordenado == nil ? nil : crudo,
                                                    sinOrdenar: ordenado == nil)))
            }
            candado.lock()
            let ordenador = self.ordenador
            candado.unlock()
            // Todo el dictado de una vez, para que Claude vea las vueltas completas y junte cada tema.
            // Si el Claude ya abierto falla, se ordena con uno nuevo (unos segundos más).
            guard let ordenador else { return entregar(Dictado.ordenar(crudo)) }
            ordenador.ordenar(crudo) { resultado in
                guard let resultado, !resultado.isEmpty else {
                    return DispatchQueue.global(qos: .userInitiated).async { entregar(Dictado.ordenar(crudo)) }
                }
                // En los muy largos (~3 minutos o más), Claude revisa que no se le haya quedado nada afuera.
                guard crudo.split(whereSeparator: { $0.isWhitespace }).count >= Toma.palabrasParaRevisar else {
                    return entregar(resultado)
                }
                ordenador.revisar(resultado) { revisado in entregar(revisado ?? resultado) }
            }
        }
    }

    /// Le pasa el pedido (con tu contexto y lo seleccionado) a Claude y entrega su respuesta: texto para pegar
    /// donde está el cursor, una respuesta para la tarjeta o algo que anotar o borrar de la memoria.
    /// Si el Claude abierto mientras hablabas falló, prueba una vez con uno nuevo.
    private func pedirAlAsistente(_ pedido: String, seleccion: String?, alPensar: @escaping () -> Void,
                                  alTerminar: @escaping (Result<Dictado.Entrega?, Error>) -> Void) {
        alPensar()
        // El contexto casi siempre ya está listo (se armó mientras hablabas); si no, se espera un poco.
        _ = armandoContexto.wait(timeout: .now() + 3)
        candado.lock()
        let contexto = self.contexto
        candado.unlock()
        var mensaje = contexto.map { "<contexto>\n\($0)\n</contexto>\n\n" } ?? ""
        mensaje += "<pedido>\n\(pedido)\n</pedido>"
        if let seleccion, !seleccion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mensaje += "\n<seleccion>\n\(seleccion)\n</seleccion>"
        }
        let entregar = { [self] (respuesta: String?) in
            cerrarClaude()
            guard let respuesta, !respuesta.isEmpty else { return alTerminar(.failure(ErrorDictado.asistenteFallo)) }
            let interpretada = Asistente.Respuesta(respuesta)
            var texto = respuesta
            if case .pegar(let limpio) = interpretada { texto = limpio }
            alTerminar(.success(Dictado.Entrega(texto: texto, original: "Pedido: \(pedido)", sinOrdenar: false,
                                                respuesta: interpretada)))
        }
        candado.lock()
        let abierto = ordenador
        candado.unlock()
        let conUnoNuevo = {
            DispatchQueue.global(qos: .userInitiated).async {
                guard let nuevo = Ordenador(instrucciones: Dictado.instruccionesDelAsistente()) else { return entregar(nil) }
                nuevo.enviar(mensaje) { respuesta in nuevo.cerrar(); entregar(respuesta) }
            }
        }
        guard let abierto else { return conUnoNuevo() }
        abierto.enviar(mensaje) { respuesta in
            if let respuesta, !respuesta.isEmpty { return entregar(respuesta) }
            conUnoNuevo()
        }
    }

    /// Guarda el audio de los últimos 10 dictados en Application Support/Minuta/dictados-audio, solo en tu Mac:
    /// si un dictado sale mal, se puede revisar con tu voz real en vez de adivinar qué pasó.
    private func guardarAudio() {
        candado.lock()
        let todo = muestras
        candado.unlock()
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let carpeta = Config.soporte.appendingPathComponent("dictados-audio")
            try? fm.createDirectory(at: carpeta, withIntermediateDirectories: true)
            let nombre = DateFormatter()
            nombre.dateFormat = "yyyy-MM-dd-HHmmss"
            try? Dictado.escribirWAV(todo, en: carpeta.appendingPathComponent("\(nombre.string(from: Date())).wav"))
            let viejos = ((try? fm.contentsOfDirectory(atPath: carpeta.path)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
            for viejo in viejos.dropLast(10) { try? fm.removeItem(at: carpeta.appendingPathComponent(viejo)) }
        }
    }

    func descartar() {
        candado.lock()
        descartada = true
        candado.unlock()
        cerrarClaude()
    }

    // MARK: Interno

    private func procesar(_ trozo: [Float], _ numero: Int) {
        transcribiendo.enter()
        colaTrozos.async { [self] in
            defer { transcribiendo.leave() }
            let texto: String
            do { texto = try Dictado.transcribir(trozo, contexto: ultimoTexto) } catch {
                candado.lock(); fallo = error; candado.unlock()
                return
            }
            // Las últimas ~30 palabras pasan como contexto al trozo siguiente (la cola va de a uno y en orden).
            if !texto.isEmpty { ultimoTexto = texto.split(separator: " ").suffix(30).joined(separator: " ") }
            candado.lock()
            crudos[numero] = texto
            candado.unlock()
        }
    }

    private func cerrarClaude() {
        candado.lock()
        let ordenador = self.ordenador
        self.ordenador = nil
        candado.unlock()
        ordenador?.cerrar()
    }

    private static func decibeles(_ muestras: ArraySlice<Float>) -> Float {
        let energia = muestras.reduce(0) { $0 + $1 * $1 } / Float(max(muestras.count, 1))
        return 10 * log10(max(energia, 1e-16))
    }

    private static func decibeles(_ muestras: [Float]) -> Float { decibeles(muestras[...]) }

    /// Cuánto es "silencio" en este lugar: -40 dB en una pieza callada; con ruido de fondo (una tienda, la calle),
    /// un poco por encima de ese ruido. Con -40 fijo, en un lugar ruidoso nunca había silencio y el trozo se
    /// cortaba a la fuerza a los 20 s, en medio de una palabra.
    private static func umbralSilencio(_ muestras: [Float], desde: Int, hasta: Int) -> Float {
        var niveles: [Float] = []
        var i = max(desde, 0)
        while i + 1_600 <= hasta {
            niveles.append(decibeles(muestras[i..<(i + 1_600)]))
            i += 1_600
        }
        guard niveles.count >= 20 else { return -40 }
        let fondo = niveles.sorted()[niveles.count / 10]   // el 10 % más callado: el ruido de fondo
        return min(max(-40, fondo + 6), -30)
    }

    /// El tramo de 0,1 s más callado entre `desde` y `hasta`: ahí se corta si no hubo un silencio claro.
    private static func momentoMasCallado(_ muestras: [Float], desde: Int, hasta: Int) -> Int {
        var mejor = hasta, menor = Float.greatestFiniteMagnitude
        var i = max(desde, 0)
        while i + 1_600 <= hasta {
            let db = decibeles(muestras[i..<(i + 1_600)])
            if db < menor { menor = db; mejor = i + 800 }
            i += 800
        }
        return mejor
    }
}
