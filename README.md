# Minuta

Graba tus reuniones desde la barra de arriba del Mac, las transcribe **en tu propio computador** con Whisper y te deja un resumen con Claude. Sin bots que se meten a la llamada, sin video, sin suscripciones.

```
● ⌃⌥R Grabar reunión  →  ⌃⌥R Detener y resumir  →  ~/Reuniones/2026-10-21-1530-propuesta-acme/
                                              ├── resumen.md        (TL;DR, puntos clave, decisiones, tareas)
                                              ├── minuta.md         (solo si fue reunión comercial)
                                              ├── transcripcion.md
                                              ├── microfono.caf   (tu voz)
                                              └── llamada.caf     (lo que sonó por el Mac)
```

## Cómo funciona

1. **Graba dos pistas separadas** con ScreenCaptureKit: tu micrófono y el audio del Mac (Meet, Zoom, Teams, WhatsApp, lo que sea). No graba la pantalla.
2. **Transcribe cada pista con [whisper.cpp](https://github.com/ggml-org/whisper.cpp)** (modelo `large-v3-turbo`) en el Mac. El audio no sale de tu computador.
3. **Junta las pistas por tiempo**, así la transcripción dice quién habló: tú o la llamada. Saca los silencios, las frases que Whisper inventa ("subtítulos por la comunidad de Amara.org") y el eco si usas parlantes.
4. **Resume con Claude** al estilo de las notas de reunión: TL;DR, resumen general, puntos clave, decisiones, tareas y preguntas abiertas, con una plantilla que puedes editar. Por defecto usa [Claude Code](https://claude.com/claude-code) (`claude -p`) con tu suscripción; también puede usar la API de Anthropic.
5. **Le pone nombre a la carpeta** según el tema de la reunión.

**Dictado:** para algo corto, mantén apretadas `⌃⌥` (Control + Opción) mientras hablas y suéltalas. Para algo largo, aprieta `⌃⌥Espacio`, habla todo lo que quieras y termina con ⌃⌥Espacio otra vez o con Detener (mientras tanto puedes seguir escribiendo; terminar con solo Espacio es una opción de Ajustes); si partiste manteniendo ⌃⌥ y te alargaste, aprieta Espacio sin soltar y sigue como largo. El texto se escribe solo donde está el cursor (un chat, un correo, cualquier campo), queda copiado en el portapapeles y se guarda en `~/Reuniones/Dictados/AAAA-MM-DD.md`. Para que se escriba solo, macOS pide el permiso de **Accesibilidad** la primera vez; sin él, el texto queda copiado y lo pegas con ⌘V. Al empezar a dictar, Minuta carga Whisper en memoria (`whisper-server`) mientras hablas y lo deja cargado 2 minutos después del último dictado, así el texto aparece en un segundo o dos; pasado ese rato lo cierra para liberar ~1,7 GB. Mientras hablas, el audio se corta en los silencios y cada trozo se transcribe al tiro. Si el dictado pasa de 25 palabras, al terminar Claude (Opus) lo ordena completo de una vez: en puntos por tema cuando hay varias ideas, y como texto normal si es un mensaje para otra persona (saca muletillas, titubeos y repeticiones, junta lo de cada tema aunque lo hayas dicho salteado, sin asteriscos, y deja los encargos como un pedido claro, sin cumplirlos). Es una edición, no un resumen: cada dato, nombre, número, lista y pedido tiene que quedar; en los dictados muy largos (unos 3 minutos o más), Claude además revisa su versión contra lo que dijiste y agrega lo que se le haya quedado afuera. Un dictado de 2 minutos queda listo unos 15 s después. Claude se abre mientras hablas para no esperar a que parta: un dictado de 45 s que divaga queda listo unos 10 s después. Se apaga en Ajustes. En el historial queda también lo que dijiste tal cual. Las instrucciones están en `Recursos/plantillas/dictado.md`; si creas `~/Library/Application Support/Minuta/dictado.md`, se usa esa.

**Asistente:** mantén `⌃⌥⌘` (Control + Opción + Comando), pide algo en voz alta y suelta: Claude (Opus) lo hace y escribe el resultado donde está el cursor. Si tienes texto seleccionado, el pedido es sobre ese texto ("respóndele que sí", "tradúcelo al inglés", "hazlo más corto") y el resultado lo reemplaza; Minuta lo lee por Accesibilidad o, si la app no lo dice, copiándolo y dejando el portapapeles como estaba. Si partiste dictando con `⌃⌥` y quieres que lo haga Claude, suma `⌘` sin soltar. Las instrucciones están en `Recursos/plantillas/asistente.md` (tu copia en Application Support manda; si haces una, deja las marcas `[[mostrar]]`, `[[recordar]]` y `[[olvidar]]`). Se apaga en Ajustes.

**Preguntas y tarjeta:** si lo que pides es una pregunta para ti ("¿cuándo es mi reunión con Ana?", "¿qué tengo mañana?", "¿en qué quedé con el cliente de ayer?", "¿cuánto es 0,5 UF por 6 autos?") y no un texto para escribir, la respuesta no se pega: aparece en una tarjeta negra arriba al centro de la pantalla, con un botón **Copiar**. Se cierra con la ×, con Esc, con un clic afuera o sola a los 25 s (espera si tienes el mouse encima). Claude decide: su respuesta parte con la marca `[[mostrar]]` cuando es para leer. Si tienes texto seleccionado y pides reescribirlo, siempre se pega. Para responder, cada pedido lleva tu contexto, que se arma mientras hablas y solo cuando usas el asistente: la fecha y hora de ahora, tu calendario de los últimos 7 días y los próximos 7 (hora, título, invitados, lugar o link; sin permiso del Calendario, Claude lo dice), el TL;DR, las decisiones y las tareas de tus últimas ~15 reuniones y tu memoria, todo bajo ~25.000 caracteres.

**Memoria:** di "acuérdate de que…", "recuerda que…" o "anota que…" y el asistente lo anota con la fecha en `~/Library/Application Support/Minuta/memoria.md` (la tarjeta confirma "Anotado: …"); "olvida que…" borra las líneas que calzan. La memoria va en el contexto de cada pedido. Para verla o corregirla a mano: Ajustes › Memoria › Ver lo que recuerda… (se abre en TextEdit). Queda solo en tu Mac.

**Que no se pierda nada de la reunión:** si Whisper se queda pegado repitiendo una frase, ese tramo se transcribe de nuevo de otra forma; si igual no se entiende, queda escrito "[aquí no se entendió el audio]" en vez de inventar. Después de escribir las notas, Claude las compara con la transcripción completa y agrega lo que faltó (toma 1 a 2 minutos más).

**Las cifras de Inicio:** tiempo ahorrado, palabras dictadas, reuniones, horas en reuniones y cuánto hablaste tú, por semana, mes o siempre, comparadas con el período anterior a la misma altura. El tiempo ahorrado es una estimación: escribir tus dictados a 40 palabras por minuto menos decirlos a 150, más 10 minutos por reunión con notas. Debajo, **Tus pendientes**: las tareas a tu nombre de las últimas dos semanas, con casilla para marcarlas como listas. En cada llamada se ve también cuánto habló cada lado y cuántas preguntas hizo. Todo se calcula en tu Mac.

**Quién habla:** al terminar la reunión, Minuta separa las voces del otro lado ("Persona 1", "Persona 2"). En la pestaña Transcripción, haz clic en una voz para ponerle nombre: desde ahí la reconoce sola. En persona también separa, si ya reconoce tu propia voz (`"nombre"` en `config.json`). Prefiere no poner nombre antes que equivocarse, y puede fallar en frases cortas o cuando hablan encima. Las huellas de voz quedan solo en tu Mac (`~/Library/Application Support/Minuta/voces.json`); para olvidar a alguien, borra su nombre de ahí. Avísale a la gente antes de guardar su voz. Usa [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache 2.0) y el modelo [speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml) (CC BY 4.0, basado en pyannote community-1).

**Barra flotante:** mientras grabas o dictas aparece abajo una barra con unas barritas que se mueven con tu voz (si quedan planas mientras hablas, el micrófono no está captando), el tiempo y tres botones: pausa (solo en reuniones: no graba nada mientras dura), detener y ✕ para descartar (la reunión descartada va a la Papelera, sin resumen). En reuniones presenciales, el botón − achica la barra a un puntito con las barritas en la esquina de abajo a la derecha (clic en el punto para volver), y se recuerda para las próximas; en Ajustes › Discreción se puede ocultar del todo y queda solo el ícono rojo de arriba. Si un dictado se pegó en el lugar equivocado, ícono › **Copiar último dictado**; si Claude, al ordenarlo, se comió algo, ícono › **Escribir lo que dije tal cual** pone tu dictado sin ordenar donde está el cursor.

**Cómo se usa:** la ventana de Minuta tiene una página **Cómo se usa** (se abre sola la primera vez) con el estado de cada permiso y un botón para activar el que falte, cómo dictar y grabar con tus atajos, y botones para abrir lo que se personaliza: Ajustes, correcciones, plantilla del resumen, instrucciones del dictado y config.json. En Inicio, **Tiempo ahorrado** calcula lo que te habrías demorado escribiendo (40 palabras por minuto) tus dictados, menos lo que tardaste en decirlos (150 por minuto), más las notas y minutas de tus reuniones.

**Transcripción en vivo:** mientras grabas una reunión, Minuta guarda además una copia liviana del audio (`microfono.pcm`, `llamada.pcm`) y la va transcribiendo de a trozos de ~20 s cortados en los silencios. Al detener solo falta el último trozo y el resumen, así que la espera ya no depende del largo de la reunión (unos 45 s en una de prueba). Las copias livianas se borran al terminar.

**Ver los dictados y las reuniones:** ícono › **Abrir Minuta…** (⌘O) abre una ventana con barra lateral y tarjetas. En **Inicio** están el saludo, tus cifras (dictados, palabras, reuniones y horas) y todos los dictados y reuniones por día, en máximo 3 líneas cada uno: clic en un dictado lo copia, clic en una reunión la abre. En **Reuniones** está la lista con buscador y el botón para grabar; cada reunión se ve en pestañas Notas, Minuta y Transcripción, con botones para copiar el correo de seguimiento o las notas. Se actualiza sola cuando termina de procesarse una reunión.

**Llamadas:** cuando Zoom, Teams, Meet (en el navegador), WhatsApp o FaceTime abren el micrófono, Minuta pregunta si graba; al terminar la llamada ofrece "Detener y resumir". Si a los 30 s de grabar tu micrófono no ha captado voz, avisa qué micrófono está usando el Mac. Se apaga en Ajustes.

**Dock y volumen:** Minuta puede quedar fija en el Dock; al hacerle clic (o al abrirla de nuevo desde Spotlight) se abre su ventana, y mientras la ventana está abierta aparece en ⌘Tab. Al dictar, el volumen del Mac baja a un cuarto (música, videos) y vuelve como estaba al terminar; en reuniones no se toca. Se apaga en Ajustes.

**Calendario:** si das permiso al Calendario, al empezar a grabar Minuta busca la reunión que está ocurriendo (prefiere la que tiene link de Meet, Zoom o Teams) y guarda en `info.json` su título, invitados y horario. Claude usa los nombres para saber quién es quién, la carpeta toma ese nombre si hace falta, y el cartel de llamada dice «Empezó «Reunión de prueba» en Google Meet». Se apaga en Ajustes.

**Menos frases inventadas:** Whisper inventa frases cuando le llega ruido, música o silencio ("Gracias por ver el video") y lo hace con total confianza. Por eso el dictado pasa primero por un detector de voz (Silero, `ggml-silero-v5.1.2.bin`, <1 MB, lo baja el instalador) y Whisper solo recibe los pedazos donde alguien habla. Además se botan, frase por frase, las que salen en inglés, las frases típicas de subtítulos, las repetidas en bucle y los restos de una palabra cortada ("En…"); y al ordenar, Claude saca lo que no tiene sentido sin adivinar palabras.

**Tu día:** arriba en Inicio aparecen las reuniones que te quedan hoy según el calendario, con botones para entrar a la llamada y para grabar, y "La última vez": lo que quedó en la reunión anterior con esas mismas personas (resumen y tareas). Un minuto antes de cada reunión con link de video aparece "¿La grabo?". Se apaga en Ajustes.

**Correcciones:** tu lista de palabras que Whisper escribe mal está en `~/Library/Application Support/Minuta/correcciones.txt` (ícono › Ajustes… › Correcciones › Editar mi lista…), una por línea: `Bucines → Business`. Se aplica a los dictados y a las reuniones nuevas, solo a palabras o frases completas y sin importar mayúsculas.

**Abrir al iniciar:** Minuta se abre sola al prender el Mac (queda en Ajustes del Sistema › General › Ítems de inicio de sesión), así los atajos y el aviso de llamadas están siempre listos. Se apaga en Ajustes.

**Atajos:** ⌃⌥R (reunión) y ⌃⌥Espacio (dictado largo) son los de fábrica; los cambias en ícono › **Ajustes…** (haz clic en el atajo y aprieta la combinación nueva). Ahí también se apaga el dictado corto con ⌃⌥.

También sirve para **cualquier audio que ya tengas** (notas de voz, grabaciones viejas): menú › *Procesar un audio…*

## Instalar

Necesitas un Mac con Apple Silicon y macOS 15 o más nuevo, [Homebrew](https://brew.sh) y Xcode o sus Command Line Tools.

```bash
git clone <este repo> && cd minuta
scripts/instalar.sh          # instala ffmpeg y whisper-cpp, baja el modelo de Whisper (~830 MB) y el detector de voz, y arma la app
open ~/Applications/Minuta.app
```

La primera vez que grabes, macOS te pide dos permisos: **Micrófono** y **Grabación de pantalla y audio del sistema** (este último es el que deja captar la llamada). Si después de una actualización deja de grabar, revisa esos permisos en *Ajustes del Sistema › Privacidad y seguridad*.

Para el resumen necesitas una de estas dos:
- **Claude Code** instalado y con sesión iniciada (`claude` en la terminal). Es la opción por defecto.
- **Una clave de la API de Anthropic**: guárdala en el llavero con
  `security add-generic-password -s minuta-anthropic -a minuta -w` y pon `"resumen_con": "api"` en la configuración.

## Configurar

`~/Library/Application Support/Minuta/config.json` (todo es opcional):

```json
{
  "carpeta": "~/Reuniones",
  "nombre": "Santiago",
  "idioma": "es",
  "modelo": "~/Library/Application Support/Minuta/ggml-large-v3-turbo-q8_0.bin",
  "resumen_con": "claude",
  "modelo_claude": "sonnet",
  "borrar_audio": false,
  "vocabulario": "Caravana, UF, RUT, TAG, Acme"
}
```

- `nombre`: cómo aparece tu micrófono en la transcripción.
- `idioma`: `es`, `en`, … o `auto`.
- `resumen_con`: `claude` (Claude Code), `api` (API de Anthropic, con `modelo_claude` tipo `claude-sonnet-5-5`) o `ninguno` (solo transcribe).
- `borrar_audio`: borra los `.caf` después de resumir.
- `vocabulario`: nombres y siglas que Whisper debe reconocer (empresas, productos, jerga local).

**La plantilla del resumen** es un texto común: copia `Recursos/plantillas/resumen.md` a `~/Library/Application Support/Minuta/plantilla.md` y cámbiala como quieras (secciones, idioma, tono). Su primera línea de respuesta debe ser `TITULO: …`, que se usa para nombrar la carpeta.

**Sin la app**, desde la terminal:

```bash
python3 Recursos/procesar.py --archivo ~/Downloads/nota-de-voz.m4a
python3 Recursos/procesar.py --carpeta ~/Reuniones/2026-10-21-1530
```

## Consejos

- **Usa audífonos** en las llamadas: así tu micrófono capta solo tu voz y la transcripción sabe mejor quién habló.
- En reuniones **presenciales**, todo queda en la pista del micrófono; el resumen distingue a las personas por el contexto.
- Una reunión de una hora tarda unos minutos en transcribirse. Puedes grabar la siguiente mientras tanto.
- **Avisa que estás grabando.** Es lo correcto y en muchos países es obligatorio.

## Limitaciones

- La pista "Llamada" junta a todas las personas remotas: no separa voces dentro de ella (el resumen lo deduce por contexto).
- El instalador firma la app con tu certificado "Apple Development" si lo tienes en el llavero (lo crea Xcode al entrar con tu Apple ID), o con el que indiques en `MINUTA_FIRMA`. Así macOS la reconoce como la misma app y los permisos se mantienen al reinstalar. Sin certificado usa firma *ad hoc*, y los permisos hay que darlos de nuevo en cada reinstalación. Para repartirla ya armada a otros hay que firmarla con "Developer ID" y notarizarla.

## Licencia

MIT. Ver [LICENSE](LICENSE).
