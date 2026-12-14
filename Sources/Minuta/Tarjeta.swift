import AppKit

/// Tarjeta flotante arriba al centro de la pantalla con la respuesta del asistente (⌃⌥⌘) cuando le
/// preguntaste algo para leer ("¿cuándo es mi reunión con Ana?") en vez de pedirle un texto para pegar.
/// También confirma lo que anotó o borró de la memoria. Fondo negro, detalle amarillo, texto blanco.
/// No le quita el foco a la app donde estás. Se cierra con la ×, con Esc, con un clic afuera o sola a los
/// 25 s (si tienes el mouse encima, espera a que lo saques).
final class Tarjeta {
    static let amarillo = NSColor(red: 0xF5 / 255, green: 0xE6 / 255, blue: 0x63 / 255, alpha: 1)

    private var panel: NSPanel?
    /// La que se acaba de esconder: se suelta al mostrar la próxima, no mientras su propio botón está respondiendo.
    private var anterior: NSPanel?
    private var texto = ""
    private var copiar: NSButton?
    private var accion: (() -> Void)?
    private var esconder: DispatchWorkItem?
    private var monitores: [Any] = []

    private static let ancho: CGFloat = 440
    private static let margen: CGFloat = 18

    /// `titulo`: lo de arriba en amarillo ("Asistente", "Memoria"). `boton`: el botón amarillo de abajo
    /// ("Copiar" copia `texto`; otro título corre `accion`).
    func mostrar(titulo: String, texto: String, boton: String = "Copiar", accion: (() -> Void)? = nil,
                 durante segundos: TimeInterval = 25) {
        ocultar()
        anterior = nil
        self.texto = texto
        self.accion = accion
        // Una ventana nueva cada vez: una escondida queda amarrada al escritorio donde se mostró la última
        // vez, y al volver a mostrarla podía aparecer allá en vez de en el escritorio donde estás.
        let panel = armar(titulo: titulo, texto: texto, boton: boton)
        self.panel = panel
        ubicar(panel)
        panel.orderFrontRegardless()
        vigilar()
        programar(en: segundos)
    }

    func ocultar() {
        esconder?.cancel()
        esconder = nil
        monitores.forEach(NSEvent.removeMonitor)
        monitores = []
        panel?.orderOut(nil)
        if panel != nil { anterior = panel }
        panel = nil
    }

    // MARK: Armar

    private func armar(titulo: String, texto: String, boton titulo2: String) -> NSPanel {
        let ancho = Tarjeta.ancho, m = Tarjeta.margen
        let anchoTexto = ancho - 2 * m

        // El texto: seleccionable, con saltos de línea; si es muy largo, con barra para bajar.
        let cuerpo = NSTextView(frame: NSRect(x: 0, y: 0, width: anchoTexto, height: 10))
        cuerpo.isEditable = false
        cuerpo.isSelectable = true
        cuerpo.drawsBackground = false
        cuerpo.textContainerInset = .zero
        cuerpo.textContainer?.lineFragmentPadding = 0
        cuerpo.textContainer?.widthTracksTextView = true
        let parrafo = NSMutableParagraphStyle()
        parrafo.lineSpacing = 3
        cuerpo.textStorage?.setAttributedString(NSAttributedString(string: texto, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.white, .paragraphStyle: parrafo]))
        cuerpo.selectedTextAttributes = [.backgroundColor: Tarjeta.amarillo.withAlphaComponent(0.35)]
        var altoTexto: CGFloat = 20
        if let contenedor = cuerpo.textContainer, let diseno = cuerpo.layoutManager {
            diseno.ensureLayout(for: contenedor)
            altoTexto = ceil(diseno.usedRect(for: contenedor).height) + 2
        }
        let mouse = NSEvent.mouseLocation
        let zona = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame
        let altoMaximo = max(160, (zona?.height ?? 800) * 0.6)
        let altoVisible = min(altoTexto, altoMaximo)
        cuerpo.frame = NSRect(x: 0, y: 0, width: anchoTexto, height: altoTexto)
        let desplazable = NSScrollView(frame: NSRect(x: m, y: 0, width: anchoTexto, height: altoVisible))
        desplazable.drawsBackground = false
        desplazable.hasVerticalScroller = altoTexto > altoVisible
        desplazable.scrollerStyle = .overlay
        desplazable.documentView = cuerpo

        let altoCabeza: CGFloat = 40, altoPie: CGFloat = 52
        let alto = altoCabeza + altoVisible + altoPie

        let panel = PanelTarjeta(contentRect: NSRect(x: 0, y: 0, width: ancho, height: alto),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.alEsc = { [weak self] in self?.ocultar() }

        let fondo = NSView(frame: NSRect(x: 0, y: 0, width: ancho, height: alto))
        fondo.wantsLayer = true
        fondo.layer?.backgroundColor = NSColor.black.cgColor
        fondo.layer?.cornerRadius = 16
        fondo.layer?.borderWidth = 1
        fondo.layer?.borderColor = Tarjeta.amarillo.withAlphaComponent(0.35).cgColor
        fondo.layer?.masksToBounds = true
        fondo.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = fondo

        // Arriba: ✦ Asistente (en amarillo) y la ×.
        let icono = NSImageView(frame: NSRect(x: m, y: alto - 28, width: 16, height: 16))
        icono.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        icono.contentTintColor = Tarjeta.amarillo
        let cabeza = NSTextField(labelWithString: titulo)
        cabeza.font = .systemFont(ofSize: 12, weight: .bold)
        cabeza.textColor = Tarjeta.amarillo
        cabeza.sizeToFit()
        cabeza.frame.origin = NSPoint(x: m + 22, y: alto - 28 + (16 - cabeza.frame.height) / 2)
        let cerrar = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Cerrar")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .bold)) ?? NSImage(), target: self, action: #selector(cerrarTodo))
        cerrar.isBordered = false
        cerrar.contentTintColor = NSColor.white.withAlphaComponent(0.7)
        cerrar.frame = NSRect(x: ancho - m - 20, y: alto - 31, width: 22, height: 22)
        cerrar.toolTip = "Cerrar (Esc)"

        desplazable.frame.origin.y = altoPie

        // Abajo: el botón amarillo con letra negra.
        let boton = NSButton(title: "", target: self, action: #selector(apretar))
        boton.isBordered = false
        boton.wantsLayer = true
        boton.layer?.backgroundColor = Tarjeta.amarillo.cgColor
        boton.layer?.cornerRadius = 13
        boton.attributedTitle = Tarjeta.tituloBoton(titulo2)
        boton.sizeToFit()
        let anchoBoton = boton.frame.width + 28
        boton.frame = NSRect(x: m, y: 14, width: anchoBoton, height: 26)
        copiar = boton

        for v in [icono, cabeza, cerrar, desplazable, boton] { fondo.addSubview(v) }
        return panel
    }

    private static func tituloBoton(_ texto: String) -> NSAttributedString {
        NSAttributedString(string: texto, attributes: [
            .foregroundColor: NSColor.black, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
    }

    /// Arriba al centro de la pantalla donde está el mouse, bajo la barra de menús.
    private func ubicar(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let pantalla = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let zona = pantalla?.visibleFrame else { return }
        let tam = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: zona.midX - tam.width / 2, y: zona.maxY - tam.height - 14))
    }

    // MARK: Cerrar

    /// Clic fuera de la tarjeta o Esc (en otra app; si la tarjeta tiene el foco, lo ve el panel).
    private func vigilar() {
        if let clic = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            guard let self, let panel = self.panel else { return }
            // Los clics del monitor global son siempre en otra app, o sea, fuera de la tarjeta.
            if !NSMouseInRect(NSEvent.mouseLocation, panel.frame, false) { self.ocultar() }
        }) { monitores.append(clic) }
        if let tecla = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] evento in
            if evento.keyCode == 53 { self?.ocultar() }   // 53 = Esc
        }) { monitores.append(tecla) }
    }

    /// Se esconde sola; si llega la hora con el mouse encima, espera unos segundos más.
    private func programar(en segundos: TimeInterval) {
        esconder?.cancel()
        let tarea = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.panel else { return }
            if NSMouseInRect(NSEvent.mouseLocation, panel.frame, false) { return self.programar(en: 3) }
            self.ocultar()
        }
        esconder = tarea
        DispatchQueue.main.asyncAfter(deadline: .now() + segundos, execute: tarea)
    }

    @objc private func cerrarTodo() { ocultar() }

    @objc private func apretar() {
        if let accion {
            ocultar()
            return accion()
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(texto, forType: .string)
        copiar?.attributedTitle = Tarjeta.tituloBoton("Copiado")
        programar(en: 4)
    }
}

/// El panel de la tarjeta: puede tomar el foco si le haces clic (para seleccionar texto o cerrarla con Esc),
/// sin activar Minuta ni sacar del frente a la app donde estabas.
private final class PanelTarjeta: NSPanel {
    var alEsc: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { alEsc?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { alEsc?() } else { super.keyDown(with: event) }
    }
}
