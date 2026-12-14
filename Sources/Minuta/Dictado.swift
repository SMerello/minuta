import AppKit
import ApplicationServices
import AVFoundation
import NaturalLanguage

/// Dictado: graba el micrófono, lo transcribe con Whisper y escribe el texto donde está el cursor.
/// El texto además queda en el portapapeles y en el historial ~/Reuniones/Dictados/AAAA-MM-DD.md.
/// Mientras hablas, el audio se corta en los silencios y cada trozo se transcribe (y, si es largo,
/// Claude lo ordena) al tiro: al terminar solo queda el último trozo.
final class Dictado {
    /// Lo que se escribe: el texto final y, si lo ordenó Claude, lo que dijiste tal cual.
    struct Entrega {
        let texto: String
        let original: String?
        /// Era largo pero Claude no pudo ordenarlo: va tal cual.
        let sinOrdenar: Bool
        /// Solo del asistente: si se pega, se muestra en la tarjeta o se anota en la memoria.
        var respuesta: Asistente.Respuesta? = nil
    }

    private var motor: AVAudioEngine?
    private var toma: Toma?
    private var revision: Timer?

    /// Se llama (en el hilo principal) cuando ya está transcrito y falta que Claude termine de ordenarlo.
    var alOrdenar: (() -> Void)?

    var activo: Bool { motor != nil }
    /// El dictado en curso es un pedido al asistente (⌃⌥⌘).
    var esAsistente: Bool { toma?.esAsistente ?? false }

    /// Sumaste ⌘ mientras dictabas: lo que llevas dicho y lo que sigue van al asistente.
    func pasarAAsistente() { toma?.pasarAAsistente() }
    var desde: Date? { motor == nil ? nil : toma?.desde }

    /// `asistente`: parte como pedido al asistente (⌃⌥⌘) en vez de dictado.
    func empezar(asistente: Bool = false) throws {
        let motor = AVAudioEngine()
        let entrada = motor.inputNode
        let formato = entrada.outputFormat(forBus: 0)
        // 16 kHz mono: lo que Whisper usa directo.
        guard formato.sampleRate > 0, let destino = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                                  channels: 1, interleaved: false),
              let convertidor = AVAudioConverter(from: formato, to: destino) else { throw ErrorDictado.noGraba }
        let toma = Toma()
        entrada.installTap(onBus: 0, bufferSize: 4096, format: formato) { buffer, _ in
            let capacidad = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / formato.sampleRate) + 32
            guard let salida = AVAudioPCMBuffer(pcmFormat: destino, frameCapacity: capacidad) else { return }
            var entregado = false
            convertidor.convert(to: salida, error: nil) { _, estado in
                if entregado { estado.pointee = .noDataNow; return nil }
                entregado = true
                estado.pointee = .haveData
                return buffer
            }
            guard salida.frameLength > 0, let canal = salida.floatChannelData?[0] else { return }
            toma.agregar(Array(UnsafeBufferPointer(start: canal, count: Int(salida.frameLength))))
        }
        motor.prepare()
        do { try motor.start() } catch { entrada.removeTap(onBus: 0); throw ErrorDictado.noGraba }
        ServidorWhisper.compartido.preparar()   // carga el modelo mientras hablas
        Volumen.bajar()                          // la música baja mientras dictas
        self.motor = motor
        self.toma = toma
        if asistente { toma.pasarAAsistente() }
        // Cuatro veces por segundo: ¿hay un silencio donde cortar un trozo? ¿ya conviene abrir Claude?
        revision = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in toma.revisar() }
    }

    /// Volumen del micrófono ahora mismo, de 0 (silencio) a 1.
    func nivel() -> Float { activo ? toma?.nivel ?? 0 : 0 }

    /// Corta sin transcribir ni escribir nada (el botón ✕ de la barra).
    func descartar() {
        detenerMotor()
        toma?.descartar()
        toma = nil
        ServidorWhisper.compartido.soltar()
    }

    /// Detiene, termina de transcribir (y ordenar) y entrega el texto, o nil si no se entendió nada, en el hilo principal.
    func terminar(alTerminar: @escaping (Result<Entrega?, Error>) -> Void) {
        guard let motor, let toma else { return }
        self.motor = nil
        self.toma = nil
        revision?.invalidate()
        revision = nil
        let alOrdenar = self.alOrdenar
        // Sigue grabando medio segundo más: la gente aprieta el atajo antes de terminar la última palabra.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            motor.inputNode.removeTap(onBus: 0)
            motor.stop()
            Volumen.devolver()
            // Para el asistente: lo que tenías seleccionado (las teclas ya están sueltas, así ⌘C no se mezcla).
            let seleccion = toma.esAsistente ? Seleccion.leer() : nil
            toma.cerrar(seleccion: seleccion, alOrdenar: { DispatchQueue.main.async { alOrdenar?() } }) { resultado in
                DispatchQueue.main.async { alTerminar(resultado) }
            }
        }
    }

    private func detenerMotor() {
        Volumen.devolver()
        revision?.invalidate()
        revision = nil
        motor?.inputNode.removeTap(onBus: 0)
        motor?.stop()
        motor = nil
    }

    /// Transcribe un trozo de audio (16 kHz mono). "" si no había voz.
    /// `contexto`: lo último que dijiste antes de este trozo (Whisper lo usa para entender cómo sigue).
    static func transcribir(_ muestras: [Float], contexto: String = "") throws -> String {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("minuta-trozo-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        try escribirWAV(muestras, en: wav)
        // Un trozo sin voz (silencio, ruido, música) no se le pasa a Whisper, que ahí inventa frases.
        guard tieneVoz(wav) else { return "" }
        let segundos = Double(muestras.count) / 16_000
        let bruto = try ServidorWhisper.compartido.transcribir(wav, segundos: segundos, contexto: contexto)
            ?? transcribirSinServidor(wav, contexto: contexto)
        let texto = bruto.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return esAlucinacion(texto) ? "" : Correcciones.aplicar(limpiarFrases(texto))
    }

    /// Saca, frase por frase, lo que Whisper inventa: frases en inglés (hablas en español), frases
    /// conocidas de subtítulos y frases repetidas en bucle. Lo dicho en español queda tal cual.
    static func limpiarFrases(_ texto: String) -> String {
        let texto = sinOtrosAlfabetos(texto)
        var vistas = Set<String>()
        var frases: [String] = []
        var todas: [String] = []
        texto.enumerateSubstrings(in: texto.startIndex..., options: .bySentences) { frase, _, _, _ in
            if let frase = frase?.trimmingCharacters(in: .whitespaces), !frase.isEmpty { todas.append(frase) }
        }
        let claveDe = { (frase: String) in frase.lowercased().filter { $0.isLetter || $0 == " " } }
        // Tres veces o más la misma frase en un pedazo no es énfasis: es Whisper pegado en bucle.
        let veces = Dictionary(todas.map { (claveDe($0), 1) }, uniquingKeysWith: +)
        for frase in todas {
            let clave = claveDe(frase)
            if veces[clave, default: 0] >= 3 { continue }
            // Un resto cortado de una sola palabra ("En…", "Y…") no aporta nada y suele ser ruido.
            let restoCortado = (frase.hasSuffix("...") || frase.hasSuffix("…")) && !clave.contains(" ")
            guard !clave.isEmpty, !restoCortado, !esAlucinacion(frase), !pareceIngles(frase), !otroIdioma(frase),
                  !vistas.contains(clave)
            else { continue }
            vistas.insert(clave)
            frases.append(frase)
        }
        return frases.joined(separator: " ")
    }

    /// ¿Whisper se quedó pegado? La misma palabra 5 veces seguidas ("6, 6, 6, 6, 6"), el mismo grupo de 2 palabras
    /// 4 veces ("a la, a la…"), uno de 3 o 4 palabras 3 veces ("of the end of the end…") o la misma frase 3 veces.
    static func tieneBucle(_ texto: String) -> Bool {
        let palabras = texto.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
        for (largo, veces) in [(1, 5), (2, 4), (3, 3), (4, 3)] where palabras.count >= largo * veces {
            for inicio in 0...(palabras.count - largo * veces) {
                let grupo = palabras[inicio..<(inicio + largo)]
                if (1..<veces).allSatisfy({ palabras[(inicio + largo * $0)..<(inicio + largo * ($0 + 1))] == grupo }) { return true }
            }
        }
        var frases: [String: Int] = [:]
        texto.enumerateSubstrings(in: texto.startIndex..., options: .bySentences) { frase, _, _, _ in
            let clave = (frase ?? "").lowercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces)
            if !clave.isEmpty { frases[clave, default: 0] += 1 }
        }
        return frases.values.contains { $0 >= 3 }
    }

    /// Whisper, con audio difícil, mete pedazos en otros idiomas y alfabetos ("eres真的 recto", "meterабот",
    /// "よし"). Si hablas en español: se bota la frase que trae letras que no son del alfabeto latino, o que
    /// el reconocedor de idiomas del Mac da claramente como otro idioma (palabras sueltas en inglés no cuentan).
    static func otroIdioma(_ frase: String) -> Bool {
        guard Config.idioma == "es" else { return false }
        if conOtroAlfabeto(frase) { return true }
        guard frase.split(whereSeparator: { $0.isWhitespace }).count >= 5 else { return false }
        let reconocedor = NLLanguageRecognizer()
        reconocedor.processString(frase)
        let probables = reconocedor.languageHypotheses(withMaximum: 3)
        return (probables[.spanish] ?? 0) < 0.15 && (probables.values.max() ?? 0) > 0.6
    }

    /// Saca solo los pedacitos (entre comas o punto y coma) que traen letras de otros alfabetos, sin botar la
    /// frase buena que venía pegada: "nos vemos el lunes, eres真的 recto" → "nos vemos el lunes".
    static func sinOtrosAlfabetos(_ texto: String) -> String {
        guard Config.idioma == "es", conOtroAlfabeto(texto) else { return texto }
        return texto.components(separatedBy: CharacterSet(charactersIn: ",;"))
            .filter { !conOtroAlfabeto($0) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private static func conOtroAlfabeto(_ texto: String) -> Bool {
        // Latino básico, con acentos y extendidos; todo lo demás (chino, japonés, cirílico…) es otro alfabeto.
        texto.unicodeScalars.contains { $0.properties.isAlphabetic && !($0.value < 0x0250 || (0x1E00...0x1EFF).contains($0.value)) }
    }

    /// "Thank you. Your welcome": más palabras típicas del inglés que del español. Una palabra suelta en
    /// inglés dentro de una frase en español ("el feature de la landing") no cuenta.
    static func pareceIngles(_ frase: String) -> Bool {
        guard Config.idioma == "es" else { return false }
        let ingles: Set<String> = ["the", "you", "your", "and", "is", "are", "of", "to", "for", "with", "this", "that",
                                   "it", "was", "be", "have", "what", "thank", "thanks", "watching", "success", "my", "we", "i"]
        let espanol: Set<String> = ["el", "la", "los", "las", "de", "que", "y", "en", "un", "una", "es", "por", "para", "con",
                                    "no", "se", "lo", "me", "te", "mi", "su", "al", "del", "como", "pero", "más", "ya", "sí"]
        let palabras = frase.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        let en = palabras.filter(ingles.contains).count, es = palabras.filter(espanol.contains).count
        return en >= 2 && en > es
    }

    /// ¿Hay voz humana en el trozo? Lo decide el detector Silero (whisper-vad-speech-segments), solo como
    /// filtro: el trozo entero va a Whisper, sin cortes. Permisivo (umbral 0,35): en la duda, transcribe.
    /// Sin el detector instalado, se transcribe todo como antes.
    static func tieneVoz(_ wav: URL) -> Bool {
        guard let detector = Config.detectorDeVoz,
              let herramienta = ["/opt/homebrew/bin/whisper-vad-speech-segments", "/usr/local/bin/whisper-vad-speech-segments"]
                .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return true }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: herramienta)
        p.arguments = ["-vm", detector, "-f", wav.path, "-vt", "0.35", "-np"]
        let salida = Pipe()
        p.standardOutput = salida
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return true }
        let texto = String(data: salida.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return true }
        return !texto.contains("Detected 0 speech segments")
    }

    static func escribirWAV(_ muestras: [Float], en url: URL) throws {
        let ajustes: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                                      AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                      AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let archivo = try AVAudioFile(forWriting: url, settings: ajustes, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: archivo.processingFormat,
                                            frameCapacity: AVAudioFrameCount(muestras.count)),
              let canal = buffer.floatChannelData?[0] else { throw ErrorDictado.whisperFallo }
        buffer.frameLength = AVAudioFrameCount(muestras.count)
        muestras.withUnsafeBufferPointer { canal.update(from: $0.baseAddress!, count: muestras.count) }
        try archivo.write(from: buffer)
    }

    /// Como antes del servidor: whisper-cli carga el modelo en cada dictado (unos segundos más).
    private static func transcribirSinServidor(_ wav: URL, contexto: String = "") throws -> String {
        guard let whisper = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw ErrorDictado.sinWhisper }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: whisper)
        let indicacion = [Config.vocabulario, contexto].filter { !$0.isEmpty }.joined(separator: " ")
        p.arguments = ["-m", Config.modelo, "-f", wav.path, "-l", Config.idioma, "-nt", "-np", "-bs", "5"]
            + (indicacion.isEmpty ? [] : ["--prompt", indicacion])
        let salida = Pipe()
        p.standardOutput = salida
        p.standardError = FileHandle.nullDevice
        try p.run()
        let datos = salida.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ErrorDictado.whisperFallo }
        return String(data: datos, encoding: .utf8) ?? ""
    }

    /// Frases que Whisper inventa cuando no escucha voz (igual que en procesar.py).
    private static func esAlucinacion(_ texto: String) -> Bool {
        // Con silencio, Whisper a veces devuelve letras sueltas: ", a, a, a,".
        if !texto.split(whereSeparator: { !$0.isLetter }).contains(where: { $0.count > 1 }) { return true }
        let t = texto.lowercased().replacingOccurrences(of: " ", with: "")
        let frases = ["amara.org", "subtítulosrealizados", "subtitulosrealizados", "graciasporver",
                      "suscríbete", "suscribete", "suscríbanse", "thanksforwatching", "[música]", "(música)"]
        return frases.contains { t.contains($0) }
    }

    // MARK: Escribir el texto

    /// Deja el texto en el portapapeles y lo pega donde está el cursor (simula ⌘V).
    /// Devuelve false si macOS no dio permiso de Accesibilidad: en ese caso queda solo copiado.
    @discardableResult
    static func escribir(_ texto: String) -> Bool {
        let portapapeles = NSPasteboard.general
        portapapeles.clearContents()
        portapapeles.setString(texto, forType: .string)

        let opciones = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(opciones) else { return false }
        let fuente = CGEventSource(stateID: .combinedSessionState)
        let v: CGKeyCode = 9   // tecla V
        for abajo in [true, false] {
            let evento = CGEvent(keyboardEventSource: fuente, virtualKey: v, keyDown: abajo)
            evento?.flags = .maskCommand
            evento?.post(tap: .cghidEventTap)
        }
        return true
    }

    /// El último dictado del historial (sirve aunque hayas cerrado Minuta entremedio).
    static func ultimo() -> String? { ultimoConOriginal()?.texto }

    /// Lo que dijiste tal cual en el último dictado, antes de que Claude lo ordenara (nil si no pasó por Claude).
    static func ultimoOriginal() -> String? {
        guard let original = ultimoConOriginal()?.original, !original.hasPrefix("Pedido:") else { return nil }   // el asistente no cuenta
        return original
    }

    private static func ultimoConOriginal() -> (texto: String, original: String?)? {
        let carpeta = Config.carpetaReuniones.appendingPathComponent("Dictados")
        guard let dias = try? FileManager.default.contentsOfDirectory(atPath: carpeta.path),
              let dia = dias.filter({ $0.hasSuffix(".md") }).max(),
              let texto = try? String(contentsOf: carpeta.appendingPathComponent(dia), encoding: .utf8),
              let marca = texto.range(of: #"(?m)^\[\d{2}:\d{2}\] "#, options: [.regularExpression, .backwards])
        else { return nil }
        // Un dictado ordenado puede tener varias líneas; termina donde empieza su "> Original:".
        var dictado = String(texto[marca.upperBound...])
        var original: String?
        if let r = dictado.range(of: "\n> Original:") {
            original = String(dictado[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            dictado = String(dictado[..<r.lowerBound])
        }
        dictado = dictado.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dictado.isEmpty else { return nil }
        return (dictado, original?.isEmpty == false ? original : nil)
    }

    // MARK: Ordenar con Claude

    /// Ordenar con Claude los dictados largos (se cambia en Ajustes).
    static var ordenarConIA: Bool {
        get { UserDefaults.standard.object(forKey: "ordenarDictados") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ordenarDictados") }
    }

    /// Desde cuántas palabras vale la pena ordenarlo: lo corto sale tal cual y al instante.
    static let palabrasParaOrdenar = 25

    static func valeLaPenaOrdenar(_ texto: String) -> Bool {
        ordenarConIA && texto.split(whereSeparator: { $0.isWhitespace }).count >= palabrasParaOrdenar
    }

    static func rutaClaude() -> String? {
        ["/opt/homebrew/bin/claude", "/usr/local/bin/claude",
         FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin/claude"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Tu versión en Application Support (si la hiciste) manda sobre la del repo.
    /// Las del asistente (⌃⌥⌘): tu copia en Application Support manda sobre la del repo, como las del dictado.
    static func instruccionesDelAsistente() -> String? {
        let propia = Config.soporte.appendingPathComponent("asistente.md")
        return (try? String(contentsOf: propia, encoding: .utf8))
            ?? Bundle.main.url(forResource: "asistente", withExtension: "md", subdirectory: "plantillas")
                .flatMap({ try? String(contentsOf: $0, encoding: .utf8) })
    }

    static func instruccionesParaOrdenar() -> String? {
        let propia = Config.soporte.appendingPathComponent("dictado.md")
        guard var instrucciones = (try? String(contentsOf: propia, encoding: .utf8))
                ?? Bundle.main.url(forResource: "dictado", withExtension: "md", subdirectory: "plantillas")
                    .flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) else { return nil }
        if !Config.vocabulario.isEmpty {
            instrucciones += "\nNombres y palabras que suele usar (escríbelos así): \(Config.vocabulario)\n"
        }
        return instrucciones
    }

    /// Con un Claude nuevo, cuando el que quedó abierto mientras dictabas falló. Tarda unos 6–10 s.
    /// Devuelve nil si Claude no está o no respondió: ahí se escribe tal cual.
    static func ordenar(_ texto: String) -> String? {
        guard let claude = rutaClaude(), let instrucciones = instruccionesParaOrdenar() else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = ["-p", "--model", Config.modeloDictado, "--tools", "", "--no-session-persistence",
                       "--strict-mcp-config", "--system-prompt", instrucciones]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        var entorno = ProcessInfo.processInfo.environment
        entorno["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (entorno["PATH"] ?? "/usr/bin:/bin")
        p.environment = entorno
        let entrada = Pipe(), salida = Pipe()
        p.standardInput = entrada
        p.standardOutput = salida
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        entrada.fileHandleForWriting.write(Data("<dictado>\n\(texto)\n</dictado>\n".utf8))
        try? entrada.fileHandleForWriting.close()
        // Si se cuelga, mejor escribir el dictado tal cual que dejarte esperando.
        let corte = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 40, execute: corte)
        let datos = salida.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        corte.cancel()
        guard p.terminationStatus == 0 else { return nil }
        let ordenado = (String(data: datos, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ordenado.isEmpty ? nil : ordenado
    }

    /// Agrega el dictado al historial del día.
    /// Si lo ordenó Claude, `original` es lo que dijiste tal cual: queda debajo, por si se perdió algo.
    static func guardar(_ texto: String, original: String? = nil) {
        let carpeta = Config.carpetaReuniones.appendingPathComponent("Dictados")
        try? FileManager.default.createDirectory(at: carpeta, withIntermediateDirectories: true)
        let dia = DateFormatter(), hora = DateFormatter()
        dia.dateFormat = "yyyy-MM-dd"
        hora.dateFormat = "HH:mm"
        let ahora = Date()
        let url = carpeta.appendingPathComponent("\(dia.string(from: ahora)).md")
        let linea = "[\(hora.string(from: ahora))] \(texto)\n" + (original.map { "> Original: \($0)\n" } ?? "") + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(linea.utf8))
            try? h.close()
        } else {
            try? ("# Dictados · \(dia.string(from: ahora))\n\n" + linea).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

enum ErrorDictado: LocalizedError {
    case noGraba, sinWhisper, whisperFallo, asistenteFallo

    var errorDescription: String? {
        switch self {
        case .noGraba: return "No pude usar el micrófono. Revisa el permiso de Micrófono de Minuta."
        case .sinWhisper: return "Falta whisper-cpp. Instálalo con: brew install whisper-cpp"
        case .whisperFallo: return "Whisper no pudo transcribir el dictado."
        case .asistenteFallo: return "Claude no respondió. Revisa que Claude Code tenga la sesión iniciada (escribe claude en la Terminal)."
        }
    }
}
