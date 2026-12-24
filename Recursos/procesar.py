#!/usr/bin/env python3
"""Transcribe y resume una reunión grabada con Minuta (o cualquier audio).

Uso:
  procesar.py --carpeta ~/Reuniones/2026-10-21-1530   # carpeta con microfono.caf y/o llamada.caf
  procesar.py --archivo ~/Downloads/nota-de-voz.m4a   # cualquier audio o video
  procesar.py --carpeta ~/Reuniones/... --en-vivo     # mientras se graba: transcribe a medida que se habla

En vivo, la app lo lanza al empezar a grabar y crea el archivo ".detener" en la carpeta al terminar:
mientras tanto va transcribiendo de a trozos las copias livianas del audio (microfono.pcm y llamada.pcm,
16 kHz mono que crecen mientras se graba). Así, al detener, solo falta el último trozo y el resumen.

Pasos: (1) convierte cada pista a WAV 16 kHz y detecta los silencios con ffmpeg,
(2) transcribe con whisper.cpp en el Mac, (3) junta las pistas por tiempo marcando quién habló,
(4) resume con Claude, (5) le pone un nombre a la carpeta según el tema.

Va avisando a la app por la salida estándar: "ETAPA: ...", "ERROR: ..." y al final "LISTO: <ruta de resumen.md>".
Solo usa la biblioteca estándar de Python (funciona con el python3 que trae macOS).
"""

import argparse
import array
import datetime as dt
import difflib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
import unicodedata
import urllib.request
import wave
from pathlib import Path

SOPORTE = Path.home() / "Library/Application Support/Minuta"
AQUI = Path(__file__).resolve().parent

CONFIG_INICIAL = {
    "carpeta": "~/Reuniones",
    "nombre": "Yo",                 # cómo se llama la pista del micrófono en la transcripción
    "idioma": "es",                 # "es", "en", ... o "auto"
    "modelo": str(SOPORTE / "ggml-large-v3-turbo-q8_0.bin"),
    "plantilla": None,              # None → SOPORTE/plantilla.md si existe, si no la que viene con la app
    "resumen_con": "claude",        # "claude" (Claude Code, usa tu suscripción) | "api" | "ninguno"
    "modelo_claude": "sonnet",      # para "claude"; para "api" usa un id como "claude-sonnet-5-5"
    "borrar_audio": False,          # True → borra los .caf cuando todo salió bien
    "vocabulario": "",              # nombres y palabras que Whisper debe reconocer (empresas, siglas, jerga)
}

# Frases que Whisper inventa en silencios (vienen de subtítulos de YouTube con que se entrenó).
ALUCINACIONES = (
    "amara.org", "subtítulos realizados", "subtitulos realizados", "subtítulos por la comunidad",
    "gracias por ver", "suscríbete", "suscribete", "suscríbanse", "dale like", "no olvides suscribirte", "thanks for watching",
)

_log = None


def decir(prefijo, texto):
    linea = f"{prefijo}: {texto}"
    try:
        print(linea, flush=True)
    except (BrokenPipeError, OSError):
        # La app se cerró o se reinició mientras procesaba: igual termino y dejo todo en la carpeta
        # (la ventana de Minuta lo muestra al abrirse). Sin esto el proceso se moría con la app.
        sys.stdout = open(os.devnull, "w")
    if _log:
        _log.write(f"{dt.datetime.now():%H:%M:%S} {linea}\n")
        _log.flush()


def cargar_config():
    config = dict(CONFIG_INICIAL)
    ruta = SOPORTE / "config.json"
    if ruta.exists():
        texto = ruta.read_text(encoding="utf-8")
        try:
            config.update(json.loads(texto))
        except json.JSONDecodeError:
            # TextEdit cambia las comillas rectas por curvas al escribir: si así no se lee, se enderezan.
            config.update(json.loads(re.sub("[“”„]", '"', texto)))
    config["carpeta"] = Path(os.path.expanduser(config["carpeta"]))
    config["modelo"] = Path(os.path.expanduser(config["modelo"]))
    return config


def herramienta(nombre):
    for carpeta in ("/opt/homebrew/bin", "/usr/local/bin"):
        ruta = Path(carpeta) / nombre
        if ruta.exists():
            return str(ruta)
    ruta = shutil.which(nombre)
    if not ruta:
        raise RuntimeError(f"No encontré '{nombre}'. Instálalo con: brew install "
                           + ("whisper-cpp" if nombre == "whisper-cli" else nombre))
    return ruta


# ---------- 1. Audio ----------

def preparar_pista(entrada, wav):
    """Convierte a WAV 16 kHz mono y devuelve (volumen máximo en dB, tramos de silencio, duración en s)."""
    r = subprocess.run(
        [herramienta("ffmpeg"), "-hide_banner", "-nostats", "-y", "-i", str(entrada),
         "-af", "silencedetect=noise=-40dB:d=0.8,volumedetect",
         "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(wav)],
        capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"ffmpeg no pudo leer {Path(entrada).name}: {r.stderr.strip()[-300:]}")
    maximo = re.search(r"max_volume: (-?[\d.]+|-inf) dB", r.stderr)
    volumen = float(maximo.group(1)) if maximo and maximo.group(1) != "-inf" else -999.0
    silencios, abierto = [], None
    for linea in r.stderr.splitlines():
        if m := re.search(r"silence_start: (-?[\d.]+)", linea):
            abierto = max(0.0, float(m.group(1)))
        elif (m := re.search(r"silence_end: ([\d.]+)", linea)) and abierto is not None:
            silencios.append((abierto, float(m.group(1))))
            abierto = None
    duracion = 0.0
    if m := re.search(r"time=(\d+):(\d+):([\d.]+)", r.stderr.replace("\r", "\n")):
        duracion = int(m.group(1)) * 3600 + int(m.group(2)) * 60 + float(m.group(3))
    if abierto is not None:
        silencios.append((abierto, max(duracion, abierto) + 1e9))
    return volumen, silencios, duracion


PAUSA = 1.0   # segundos de silencio entre tramos con voz en el audio compactado


def compactar(wav, silencios, duracion, destino):
    """Arma un WAV solo con los tramos con voz, separados por PAUSA segundos de silencio.
    Whisper se confunde con silencios largos: inventa frases y se salta lo que viene después.
    Devuelve el mapa [(inicio_compacto, fin_compacto, inicio_original)] para volver a la hora real,
    o None si no hay voz."""
    margen = 0.25
    tramos, cursor = [], 0.0
    for a, b in sorted(silencios):
        if a > cursor:
            tramos.append((cursor, a))
        cursor = max(cursor, b)
    if cursor < duracion:
        tramos.append((cursor, duracion))
    juntos = []
    # Tramos de menos de 0,3 s son clics o golpes (teclado, mesa), no voz.
    for a, b in ((max(0.0, a - margen), min(duracion, b + margen)) for a, b in tramos if b - a > 0.3):
        if juntos and a <= juntos[-1][1]:
            juntos[-1] = (juntos[-1][0], max(juntos[-1][1], b))
        else:
            juntos.append((a, b))
    if sum(b - a for a, b in juntos) < 0.5:
        return None

    with wave.open(str(wav), "rb") as entrada, wave.open(str(destino), "wb") as salida:
        salida.setparams(entrada.getparams())
        tasa, ancho = entrada.getframerate(), entrada.getsampwidth() * entrada.getnchannels()
        silencio = b"\x00" * (int(PAUSA * tasa) * ancho)
        mapa, posicion = [], 0.0
        for a, b in juntos:
            entrada.setpos(min(int(a * tasa), entrada.getnframes()))
            cuadros = entrada.readframes(int((b - a) * tasa))
            largo = len(cuadros) / ancho / tasa
            salida.writeframes(cuadros + silencio)
            mapa.append((posicion, posicion + largo, a))
            posicion += largo + PAUSA
    return mapa


def tramo_de(t, mapa):
    """Índice del tramo al que pertenece el instante t del audio compactado."""
    for i, (_, fin, _) in enumerate(mapa):
        if t < fin + PAUSA / 2:
            return i
    return len(mapa) - 1


ABREN = "¿¡«\"'(["   # puntuación que va pegada a la palabra que viene después


def palabras(fichas):
    """Junta las fichas de Whisper (pedazos de palabra: "Perfect" + "o", " ¿" + "Y") en palabras
    completas, para que una palabra nunca quede partida entre dos tramos.
    Devuelve [(desde, hasta, momento, texto)]: momento es el instante que decide el tramo."""
    juntas = []
    for desde, hasta, dtw, texto in fichas:
        letras = bool(re.search(r"\w", texto))
        # Abre palabra la ficha que empieza con espacio, salvo que sea puntuación de cierre (" ,")
        # o que la anterior sea solo un "¿" esperando su palabra.
        nueva = (not juntas or texto[:1].isspace() and (letras or texto.strip()[:1] in ABREN)
                 and re.search(r"\w", juntas[-1][3]))
        if nueva:
            juntas.append([desde, hasta, [], ""])
        p = juntas[-1]
        p[1] = max(p[1], hasta)
        p[3] += texto
        if letras:   # la puntuación no vota: Whisper le pone horas cualquiera, a veces dentro de la pausa
            p[2].append(dtw if dtw is not None else (desde + hasta) / 2)
    return [(a, b, votos[0] if votos else (a + b) / 2, t) for a, b, votos, t in juntas]


def a_hora_real(segmentos, mapa):
    """Pasa los segmentos de Whisper a la hora real. Cada palabra va al tramo con voz donde se dijo,
    y un segmento que cruza de un tramo a otro (dos intervenciones que en la reunión estaban
    separadas) se corta justo en el borde del tramo."""
    def real(t, i):
        inicio, fin, original = mapa[i]
        return original + min(max(0.0, t - inicio), fin - inicio)

    salida = []
    for desde, hasta, texto, fichas in segmentos:
        grupos, anterior = [], 0
        for p_desde, p_hasta, momento, p_texto in palabras(fichas):
            # Las palabras van en orden: un tramo nunca puede ser anterior al de la palabra previa.
            i = anterior = max(anterior, tramo_de(momento, mapa))
            # La hora de Whisper suele caer en la pausa de antes; la de DTW, un poco después: uso ambas.
            a, b = min(p_desde, momento), max(p_hasta, momento)
            if grupos and grupos[-1][0] == i:
                grupos[-1][2] = max(grupos[-1][2], b)
                grupos[-1][3] += p_texto
            else:
                grupos.append([i, a, b, p_texto])
        if not grupos:
            i = tramo_de((desde + hasta) / 2, mapa)
            grupos = [[i, desde, hasta, texto]]
        elif len(grupos) == 1:
            grupos[0][3] = texto   # el texto del segmento entero está mejor armado que la suma de fichas
        for i, a, b, t in grupos:
            if t.strip():
                inicio = real(a, i)
                salida.append((inicio, max(inicio, real(b, i)), t.strip()))
    return salida


def fraccion_con_voz(inicio, fin, silencios):
    largo = max(fin - inicio, 1e-3)
    en_silencio = sum(max(0.0, min(fin, b) - max(inicio, a)) for a, b in silencios)
    return 1 - en_silencio / largo


# ---------- 2. Whisper ----------

PRESETS_DTW = {"tiny", "tiny.en", "base", "base.en", "small", "small.en", "medium", "medium.en",
               "large.v1", "large.v2", "large.v3", "large.v3.turbo"}


def preset_dtw(modelo):
    """Nombre que whisper usa para el DTW de este modelo (ggml-large-v3-turbo.bin → large.v3.turbo),
    o None si no lo reconozco (entonces se usa la hora estimada de whisper)."""
    nombre = Path(modelo).stem
    nombre = re.sub(r"-q\d.*$", "", nombre[5:] if nombre.startswith("ggml-") else nombre)
    nombre = nombre.replace("-", ".")
    return nombre if nombre in PRESETS_DTW else None


# Formas de pedirle a Whisper un mismo pedazo. La normal lleva poco contexto (-mc 64): con el contexto completo,
# una frase repetida alimentaba a la siguiente y se quedaba pegado minutos enteros, tapando lo que se dijo.
NORMAL = ["-mc", "64", "--carry-initial-prompt"]
OTROS_INTENTOS = [(["-mc", "0"], False), (["-mc", "0", "-bs", "8", "-tp", "0.2"], False)]   # (opciones, ¿con vocabulario?)


def normalizadas(texto):
    return re.findall(r"\w+", texto.lower())


def repeticion(segmentos):
    """(parte repetida entre 0 y 1, cuántos grupos distintos de 3 palabras): un bucle repite mucho y dice poco."""
    p = normalizadas(" ".join(s[2] for s in segmentos))
    grupos = [tuple(p[i:i + 3]) for i in range(len(p) - 2)]
    return (1 - len(set(grupos)) / len(grupos) if grupos else 0.0), len(set(grupos))


def pegado(segmentos):
    parte, distintos = repeticion(segmentos)
    if parte > 0.25 and distintos / (1 - parte) >= 20:
        return True
    return any(bucle_en(normalizadas(t)) for t in [" ".join(s[2] for s in segmentos)])


def bucle_en(p):
    """Dónde hay un grupo de 1 a 12 palabras repetido seguido: (inicio, largo, veces), o None.
    Decir "no, no, no, no" o "sí, sí, sí" es normal: una palabra sola cuenta desde 8 veces."""
    for inicio in range(len(p)):
        for largo in range(1, 13):
            minimo = 8 if largo == 1 else 5 if largo == 2 else 4
            if inicio + largo * minimo > len(p):
                break
            grupo, veces = p[inicio:inicio + largo], 1
            while p[inicio + veces * largo:inicio + (veces + 1) * largo] == grupo:
                veces += 1
            if veces >= minimo:
                return inicio, largo, veces
    return None


NO_SE_ENTENDIO = "[aquí no se entendió el audio]"


def sin_bucles(segmentos):
    """Lo que siguió pegado después de los reintentos: queda una sola vez y con un aviso, para que las notas
    digan que ahí faltó algo en vez de creer que la persona repitió lo mismo 50 veces."""
    salida, i = [], 0
    while i < len(segmentos):
        inicio, fin, texto = segmentos[i]
        # Un bucle dentro de una misma frase.
        while b := bucle_en(normalizadas(texto)):
            desde, largo, veces = b
            sitios = [m.span() for m in re.finditer(r"\w+", texto)]
            corte, sigue = sitios[desde + largo - 1][1], sitios[desde + largo * veces - 1][1]
            texto = f"{texto[:corte]} {NO_SE_ENTENDIO} {texto[sigue:].lstrip(' ,.;')}".strip()
        # La misma frase en varios segmentos seguidos (o alternada con otra).
        j = i + 1
        for paso in (1, 2, 3):
            clave = [normalizadas(s[2]) for s in segmentos[i:i + paso]]
            k = i + paso
            while [normalizadas(s[2]) for s in segmentos[k:k + paso]] == clave:
                k += paso
            minimo = 4 if sum(map(len, clave)) > 1 else 8
            if (k - i) // paso >= minimo:
                texto = " ".join([texto] + [s[2] for s in segmentos[i + 1:i + paso]]) + " " + NO_SE_ENTENDIO
                fin, j = segmentos[k - 1][1], k
                break
        salida.append((inicio, fin, texto))
        i = j
    return salida


def transcribir(wav, config, etiqueta):
    """Transcribe y, si Whisper se quedó pegado, prueba de otras formas y se queda con la que más dice."""
    segmentos = whisper(wav, config, etiqueta, NORMAL)
    if not pegado(segmentos):
        return segmentos
    decir("ETAPA", f"Whisper se pegó en un tramo de {etiqueta}; lo repito")
    intentos = [segmentos]
    for opciones, con_vocabulario in OTROS_INTENTOS:
        try:
            intentos.append(whisper(wav, config if con_vocabulario else {**config, "vocabulario": ""}, etiqueta, opciones))
        except RuntimeError:
            continue
        if not pegado(intentos[-1]):
            break
    sanos = [x for x in intentos if x and not pegado(x)]
    return max(sanos or intentos, key=lambda x: repeticion(x)[1])


def whisper(wav, config, etiqueta, opciones, con_dtw=True):
    base = wav.with_suffix("")          # whisper agrega ".json" a este nombre
    salida_json = Path(f"{base}.json")
    comando = [herramienta("whisper-cli"), "-m", str(config["modelo"]), "-f", str(wav),
               "-l", config["idioma"], "-oj", "-ojf", "-of", str(base), "-pp", "-np", *opciones]
    if config.get("vocabulario"):
        comando += ["--prompt", config["vocabulario"]]
    preset = preset_dtw(config["modelo"]) if con_dtw else None
    if preset:
        # Hora de cada palabra alineada con el audio (DTW). Sin esto whisper la estima repartiendo
        # el segmento, y la primera palabra de cada intervención cae en la pausa de antes y se va
        # con la intervención anterior. DTW no funciona con flash attention: por eso -nfa.
        comando += ["-dtw", preset, "-nfa"]
    proceso = subprocess.Popen(comando, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    ultimo = -1
    cola = []
    for linea in proceso.stderr:
        cola = (cola + [linea])[-20:]
        if m := re.search(r"progress\s*=\s*(\d+)%", linea):
            avance = int(m.group(1))
            if avance >= ultimo + 10:
                ultimo = avance
                decir("ETAPA", f"transcribiendo {etiqueta} {avance}%")
    if proceso.wait() != 0:
        # El DTW de whisper.cpp a veces se cae con un pedazo de audio (abort en median_filter). Sin DTW
        # la hora de cada palabra es estimada, un poco menos precisa, pero la reunión no se pierde.
        if preset:
            decir("ETAPA", f"reintentando {etiqueta} sin la hora exacta por palabra")
            return whisper(wav, config, etiqueta, opciones, con_dtw=False)
        raise RuntimeError("whisper falló: " + "".join(cola).strip()[-300:])
    datos = json.loads(salida_json.read_text(encoding="utf-8", errors="replace"))
    salida_json.unlink(missing_ok=True)
    segmentos = []
    for s in datos.get("transcription", []):
        # Las frases inventadas se sacan aquí, antes de cortar el segmento en pedazos (después ya no se reconocen).
        if not s.get("text", "").strip() or es_alucinacion(s["text"]):
            continue
        # t_dtw viene en centésimas de segundo (−1 si whisper no lo calculó).
        fichas = [(t["offsets"]["from"] / 1000, t["offsets"]["to"] / 1000,
                   t["t_dtw"] / 100 if t.get("t_dtw", -1) >= 0 else None, t["text"])
                  for t in s.get("tokens", []) if not t.get("text", "").startswith("[_")]
        segmentos.append((s["offsets"]["from"] / 1000, s["offsets"]["to"] / 1000, s["text"].strip(), fichas))
    return segmentos


def es_alucinacion(texto):
    bajo = re.sub(r"\s+", " ", texto.lower())
    junto = bajo.replace(" ", "")
    return any(frase in bajo or frase.replace(" ", "") in junto for frase in ALUCINACIONES)


def limpiar(segmentos, silencios):
    limpios = []
    for inicio, fin, texto in segmentos:
        if es_alucinacion(texto):
            continue
        if re.fullmatch(r"[\W_]*|\[.*\]|\(.*\)", texto):   # "[Música]", "(risas)", puntuación suelta
            continue
        if fraccion_con_voz(inicio, fin, silencios) < 0.15:
            continue
        limpios.append((inicio, fin, texto))
    return sin_bucles(limpios)


# ---------- 2b. En vivo ----------

TASA_PCM = 16000 * 2        # bytes por segundo de las copias livianas (16 kHz, mono, 16 bits)
TROZO_MINIMO = 20           # segundos nuevos antes de transcribir un trozo (se corta en el último silencio)
TROZO_MAXIMO = 90           # si nadie hace una pausa en tanto rato, se corta igual, donde haya menos ruido
SIN_AUDIO_NUEVO = 120       # si el audio deja de crecer este rato sin ".detener", la app se cayó: termino igual


def segundos_pcm(ruta):
    return ruta.stat().st_size / TASA_PCM if ruta.exists() else 0.0


def recorte_wav(pcm, desde, hasta, destino):
    """Copia [desde, hasta) de la copia liviana a un WAV común."""
    with open(pcm, "rb") as f:
        f.seek(int(desde * 16000) * 2)
        datos = f.read(max(0, int(hasta * 16000) - int(desde * 16000)) * 2)
    with wave.open(str(destino), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(datos)


def transcribir_trozo(pcm, desde, hasta, config, etiqueta, carpeta):
    """Transcribe un trozo de la reunión. Devuelve (segmentos, silencios) con la hora real de la reunión."""
    crudo, wav, compacto = (carpeta / f"{pcm.stem}.trozo{x}.wav" for x in ("", ".16k", ".voz"))
    try:
        recorte_wav(pcm, desde, hasta, crudo)
        volumen, silencios, segundos = preparar_pista(crudo, wav)
        mapa = compactar(wav, silencios, segundos, compacto) if volumen >= -50 else None
        segmentos = limpiar(a_hora_real(transcribir(compacto, config, etiqueta), mapa), silencios) if mapa else []
    finally:
        for archivo in (crudo, wav, compacto):
            archivo.unlink(missing_ok=True)
    corridos = [(a + desde, b + desde, t) for a, b, t in segmentos]
    return corridos, [(a + desde, min(b + desde, hasta)) for a, b in silencios]


def donde_cortar(pcm, desde, hasta, carpeta):
    """El medio del último silencio entre lo pendiente, para no partir una frase; None si conviene esperar."""
    if hasta - desde < TROZO_MINIMO:
        return None
    muestra, wav = carpeta / f"{pcm.stem}.corte.wav", carpeta / f"{pcm.stem}.corte.16k.wav"
    try:
        recorte_wav(pcm, desde, hasta, muestra)
        _, silencios, _ = preparar_pista(muestra, wav)
    finally:
        muestra.unlink(missing_ok=True)
        wav.unlink(missing_ok=True)
    cortes = [desde + (a + min(b, hasta - desde)) / 2 for a, b in silencios if a > 10]
    if cortes:
        return cortes[-1]
    return mas_callado(pcm, hasta - 15, hasta) if hasta - desde > TROZO_MAXIMO - 0.5 else None


def mas_callado(pcm, desde, hasta):
    """El instante más callado entre desde y hasta (tramos de 0,3 s): con ruido de fondo nunca hay un silencio
    de verdad, y cortar en cualquier parte partía una palabra."""
    with open(pcm, "rb") as f:
        f.seek(int(desde * 16000) * 2)
        muestras = array.array("h", f.read(int((hasta - desde) * 16000) * 2))
    paso, mejor = 1600, (float("inf"), hasta)
    for i in range(0, len(muestras) - 3 * paso, paso):
        mejor = min(mejor, (sum(abs(m) for m in muestras[i:i + 3 * paso:4]), desde + (i + 1.5 * paso) / 16000))
    return mejor[1]


def en_vivo(carpeta, pistas, config):
    """Transcribe mientras se graba. pistas: [(ruta .pcm, quien)].
    Termina cuando aparece ".detener" (o si el audio deja de crecer mucho rato) con el último trozo.
    Devuelve ([(quien, segmentos)], duración, {quien: silencios})."""
    hecho = {quien: 0.0 for _, quien in pistas}
    segmentos = {quien: [] for _, quien in pistas}
    silencios = {quien: [] for _, quien in pistas}
    ultimo_largo, ultimo_cambio = -1.0, time.time()
    decir("ETAPA", "transcribiendo en vivo")
    while True:
        if not carpeta.exists():          # la descartaste: no queda nada que hacer
            sys.exit(0)
        detener = (carpeta / ".detener").exists()
        largos = {quien: segundos_pcm(pcm) for pcm, quien in pistas}
        if sum(largos.values()) != ultimo_largo:
            ultimo_largo, ultimo_cambio = sum(largos.values()), time.time()
        elif time.time() - ultimo_cambio > SIN_AUDIO_NUEVO:
            detener = True
        for pcm, quien in pistas:
            etiqueta = "tu micrófono" if pcm.name.startswith("micro") else "la llamada"
            # Lo pendiente va de a pedazos también al final (o al retomar una reunión entera): mientras más largo
            # el pedazo, más fácil que Whisper se pegue.
            tope = min(largos[quien], hecho[quien] + TROZO_MAXIMO)
            hasta = largos[quien] if detener and tope == largos[quien] else donde_cortar(pcm, hecho[quien], tope, carpeta)
            if hasta is None or hasta - hecho[quien] < 0.3:
                continue
            for intento in (1, 2):
                try:
                    nuevos, sil = transcribir_trozo(pcm, hecho[quien], hasta, config, etiqueta, carpeta)
                    break
                except Exception as e:
                    # Un trozo malo no puede botar la reunión entera: se prueba otra vez y, si no hay caso,
                    # queda avisado en la transcripción y se sigue con el resto.
                    decir("ETAPA", f"no pude transcribir un trozo de {etiqueta} ({e}); intento {intento} de 2")
                    nuevos, sil = [(hecho[quien], hasta, "[Minuta no pudo transcribir este tramo]")], []
            segmentos[quien] += nuevos
            silencios[quien] += sil
            hecho[quien] = hasta
            if not detener:
                decir("ETAPA", f"transcribiendo en vivo · {int(min(hecho.values()) // 60)} min listos")
        if detener:
            if all(largos[q] - hecho[q] < 0.3 for q in hecho):
                break
            continue
        time.sleep(3)
    return [(q, segmentos[q]) for _, q in pistas if segmentos[q]], max(largos.values(), default=0.0), silencios


# ---------- 2c. Correcciones ----------

def leer_correcciones():
    """Tu lista de ~/Library/Application Support/Minuta/correcciones.txt ("Bucines → Business").
    Misma regla que en la app: palabras o frases completas, sin importar mayúsculas a la izquierda."""
    ruta = SOPORTE / "correcciones.txt"
    reglas = []
    if not ruta.exists():
        return reglas
    for linea in ruta.read_text(encoding="utf-8").splitlines():
        linea = linea.strip()
        if not linea or linea.startswith("#"):
            continue
        for flecha in ("→", "->", "=>", "="):
            if flecha in linea:
                mal, _, bien = linea.partition(flecha)
                mal, bien = mal.strip(), bien.strip()
                if mal and bien:
                    frase = r"\s+".join(re.escape(p) for p in mal.split())
                    reglas.append((re.compile(rf"(?<!\w){frase}(?!\w)", re.IGNORECASE), bien))
                break
    return reglas


def corregir(texto, reglas):
    for expresion, bien in reglas:
        texto = expresion.sub(lambda _: bien, texto)
    return texto


# ---------- 3. Juntar pistas ----------

def quitar_eco(mic, llamada):
    """Si usas parlantes, el micrófono también capta la llamada: borra esas frases repetidas."""
    def parecido(a, b):
        return difflib.SequenceMatcher(None, a.lower(), b.lower()).ratio()
    # Las respuestas cortas ("sí", "perfecto", "hola, ¿cómo estás?") las dicen los dos: no son eco.
    return [s for s in mic
            if len(normalizadas(s[2])) < 6 or not any(l[0] < s[1] + 1 and s[0] < l[1] + 1 and parecido(s[2], l[2]) > 0.7 for l in llamada)]


# ---------- 2d. Voces ----------
# La pista de la llamada trae a todos los del otro lado juntos. minuta-voces dice quién habla cuándo y entrega la
# "huella" de cada voz; las que ya tienen nombre están en voces.json, que queda solo en este Mac.

VOZ_MINIMA = 10             # segundos hablados para contar como una persona (menos: ruido, música, un "gracias")
VOZ_PARA_NOMBRE = 20        # segundos para atreverse a reconocer a alguien por la voz
PARECIDO_MINIMO = 0.72      # medido en llamadas reales: la misma persona da 0,80 o más; otras, hasta 0,56
VENTAJA_MINIMA = 0.12       # y tiene que ganarle con claridad al segundo


def parecido_voz(a, b):
    largo = math.sqrt(sum(x * x for x in a) * sum(y * y for y in b))
    return sum(x * y for x, y in zip(a, b)) / largo if largo else 0.0


def voces_conocidas():
    """{nombre: huella promedio}, de voces.json ({nombre: [huella, …]})."""
    try:
        guardadas = json.loads((SOPORTE / "voces.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    promedio = {}
    for nombre, huellas in guardadas.items():
        unidad = []
        for h in huellas:
            largo = math.sqrt(sum(x * x for x in h))
            if largo:
                unidad.append([x / largo for x in h])
        if unidad:
            promedio[nombre] = [sum(c) for c in zip(*unidad)]
    return promedio


def escuchar_voces(pcm, carpeta):
    """[(desde, hasta, etiqueta)] de la llamada y {etiqueta: huella}. Vacíos si no se pudo: nunca bota la reunión."""
    programa, modelo = AQUI.parent / "MacOS/minuta-voces", SOPORTE / "voces-modelo"
    if not programa.exists() or not modelo.exists() or segundos_pcm(pcm) < VOZ_MINIMA:
        return [], {}
    decir("ETAPA", "separando las voces")
    wav = carpeta / f"{pcm.stem}.voces.wav"
    try:
        recorte_wav(pcm, 0, segundos_pcm(pcm), wav)
        r = subprocess.run([str(programa), str(modelo), str(wav)], capture_output=True, text=True, timeout=900)
        if r.returncode != 0:
            raise RuntimeError(r.stderr.strip()[-200:])
        datos = json.loads(r.stdout)
        return nombrar_voces(datos["tramos"], datos["huellas"], voces_conocidas())
    except Exception as e:
        decir("ETAPA", f"no pude separar las voces ({e}); sigo sin eso")
        return [], {}
    finally:
        wav.unlink(missing_ok=True)


def nombrar_voces(tramos, huellas, conocidas):
    hablado = {}
    for t in tramos:
        hablado[t["voz"]] = hablado.get(t["voz"], 0) + t["a"] - t["de"]
    nombres = {}
    for voz, huella in huellas.items():
        if hablado.get(voz, 0) < VOZ_PARA_NOMBRE:
            continue
        orden = sorted(((parecido_voz(huella, h), n) for n, h in conocidas.items()), reverse=True)
        if orden and orden[0][0] >= PARECIDO_MINIMO and (len(orden) < 2 or orden[0][0] - orden[1][0] >= VENTAJA_MINIMA):
            nombres[voz] = orden[0][1]      # dos voces pueden ser la misma persona (cambió de micrófono, se alejó)
    personas = [v for v, s in hablado.items() if s >= VOZ_MINIMA]   # por orden de aparición
    if len(personas) == 1 and not nombres:
        nombres[personas[0]] = "Llamada"    # hay una sola persona al otro lado: no hay nada que distinguir
    numero = 0
    for voz in personas:
        if voz not in nombres:
            numero += 1
            nombres[voz] = f"Persona {numero}"
    return ([(t["de"], t["a"], nombres.get(t["voz"], "Llamada")) for t in tramos],
            {nombres[v]: huellas[v] for v in sorted(huellas, key=lambda v: hablado.get(v, 0)) if v in nombres})


def presencial(por_quien, tu_nombre):
    """¿La conversación entera está en el micrófono? (en la llamada no habló nadie, o apenas ruido)"""
    return tu_nombre in por_quien and sum(len(s[2].split()) for s in por_quien.get("Llamada", [])) < 50


def separar_por_voz(segmentos, tramos, sin_calzar="Llamada"):
    """{etiqueta: segmentos}. Una línea de Whisper puede traer a dos personas: se reparte por frases, y la hora de
    cada frase sale de su lugar en la línea. Lo que no calza con ninguna voz queda como `sin_calzar`."""
    salida = {}
    for desde, hasta, texto in segmentos:
        frases = re.findall(r"\S.*?(?:[.?!…]+(?=\s|$)|$)", texto, re.S) or [texto]
        total, van, partes = sum(map(len, frases)) or 1, 0, []
        for frase in frases:
            a = desde + (hasta - desde) * van / total
            van += len(frase)
            b = max(desde + (hasta - desde) * van / total, a + 0.3)
            cuanto = {}
            for t_a, t_b, quien in tramos:
                if (cruce := min(b, t_b) - max(a, t_a)) > 0:
                    cuanto[quien] = cuanto.get(quien, 0) + cruce
            quien = max(cuanto, key=cuanto.get) if cuanto else (partes[-1][2] if partes else sin_calzar)
            if partes and partes[-1][2] == quien:
                partes[-1][1], partes[-1][3] = b, partes[-1][3] + " " + frase
            else:
                partes.append([a, b, quien, frase])
        for a, b, quien, frase in partes:
            salida.setdefault(quien, []).append((a, b, frase))
    return salida


def juntar(pistas):
    """pistas: [(quien, segmentos)] → texto con un párrafo por turno de habla."""
    todos = sorted((s[0], s[1], quien, s[2]) for quien, segs in pistas for s in segs)
    turnos = []
    for inicio, fin, quien, texto in todos:
        if turnos and turnos[-1][2] == quien and inicio - turnos[-1][1] < 2.5:
            turnos[-1] = (turnos[-1][0], fin, quien, turnos[-1][3] + " " + texto)
        else:
            turnos.append((inicio, fin, quien, texto))
    una_voz = len({q for q, segs in pistas if segs}) <= 1
    lineas = []
    for inicio, _, quien, texto in turnos:
        hora = str(dt.timedelta(seconds=int(inicio))).zfill(8)
        lineas.append(f"[{hora}] {texto}" if una_voz and quien == "Audio" else f"[{hora}] {quien}: {texto}")
    return "\n\n".join(lineas)


# ---------- 4. Resumen ----------

def plantilla(config):
    for ruta in (config.get("plantilla"), SOPORTE / "plantilla.md", AQUI / "plantillas/resumen.md"):
        if ruta and Path(os.path.expanduser(str(ruta))).exists():
            return Path(os.path.expanduser(str(ruta))).read_text(encoding="utf-8")
    raise RuntimeError("No encontré la plantilla del resumen.")


def clave_api():
    if os.environ.get("ANTHROPIC_API_KEY"):
        return os.environ["ANTHROPIC_API_KEY"]
    r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", "minuta-anthropic", "-w"],
                       capture_output=True, text=True)
    if r.returncode == 0 and r.stdout.strip():
        return r.stdout.strip()
    raise RuntimeError("Falta la clave de Anthropic. Guárdala con: "
                       "security add-generic-password -s minuta-anthropic -a minuta -w")


REPASO = """Ya se escribieron las notas de esta reunión y tu trabajo es revisar que no falte nada.
Recorre <transcripcion> de principio a fin, turno por turno, y compárala con <notas>. Busca:
- lo que tiene valor y no quedó: preguntas y sus respuestas, pedidos, necesidades, objeciones, compromisos, condiciones, números, precios, fechas, nombres;
- lo que quedó distinto a como se dijo, atribuido a otra persona, o que nadie dijo;
- lo que está en las notas y falta en la minuta que va después de "===MINUTA===" (si la hay).
Devuelve las notas COMPLETAS ya corregidas, con el mismo formato y las mismas secciones (también la línea TITULO y la minuta, si la hay). Conserva todo lo que ya estaba bien: corrige y agrega lo que falta en una frase corta, en la sección que le toca, sin repetir algo que ya está en otra. No agregues detalles sin valor ni más explicación del producto propio. Si no falta nada, devuélvelas igual. No expliques qué cambiaste."""


def resumir(transcripcion, datos, config, carpeta):
    """Dos pasadas: la primera escribe las notas; la segunda las compara con la transcripción y agrega lo que faltó."""
    reunion = f"{datos}\n\n<transcripcion>\n{transcripcion}\n</transcripcion>"
    notas = pedir_a_claude(reunion, config, carpeta)
    decir("ETAPA", "revisando que no falte nada en las notas")
    try:
        repasadas = pedir_a_claude(f"{reunion}\n\n<notas>\n{notas}\n</notas>\n\n{REPASO}", config, carpeta)
    except Exception as e:      # sin la revisión igual quedan las notas de la primera pasada
        decir("ETAPA", f"no pude revisar las notas ({e}); quedan las de la primera pasada")
        return notas
    return repasadas if repaso_sirve(notas, repasadas) else notas


def repaso_sirve(antes, despues):
    """El repaso solo agrega: si volvió más corto o sin alguna sección, algo salió mal y quedan las de antes."""
    def secciones(texto):
        return {linea.strip() for linea in texto.splitlines() if linea.startswith("## ") or "===MINUTA===" in linea}
    return len(despues.split()) >= 0.9 * len(antes.split()) and secciones(antes) <= secciones(despues)


def pedir_a_claude(mensaje, config, carpeta):
    instrucciones = plantilla(config)
    if config["resumen_con"] == "api":
        cuerpo = json.dumps({
            "model": config["modelo_claude"] if config["modelo_claude"].startswith("claude-") else "claude-sonnet-5-5",
            "max_tokens": 20000, "system": instrucciones,
            "messages": [{"role": "user", "content": mensaje}],
        }).encode()
        pedido = urllib.request.Request("https://api.anthropic.com/v1/messages", data=cuerpo, headers={
            "x-api-key": clave_api(), "anthropic-version": "2023-06-01", "content-type": "application/json"})
        with urllib.request.urlopen(pedido, timeout=600) as r:
            respuesta = json.load(r)
        return "".join(b.get("text", "") for b in respuesta["content"]).strip()

    r = subprocess.run(
        [herramienta("claude"), "-p", "--model", config["modelo_claude"], "--tools", "",
         "--no-session-persistence", "--system-prompt", instrucciones],
        input=mensaje, capture_output=True, text=True, timeout=900, cwd=str(carpeta))
    if r.returncode != 0 or not r.stdout.strip():
        raise RuntimeError("Claude no respondió: " + (r.stderr or r.stdout).strip()[-300:])
    return r.stdout.strip()


def separar_titulo(resumen):
    """La plantilla pide que la primera línea sea "TITULO: ..."; la saco del texto y la devuelvo aparte."""
    lineas = resumen.splitlines()
    for i, linea in enumerate(lineas[:3]):
        if m := re.match(r"\s*T[IÍ]TULO\s*:\s*(.+)", linea, re.IGNORECASE):
            resto = lineas[:i] + lineas[i + 1:]
            return m.group(1).strip(), "\n".join(resto).strip() + "\n"
    return None, resumen.strip() + "\n"


def slug(texto):
    texto = unicodedata.normalize("NFKD", texto).encode("ascii", "ignore").decode().lower()
    return re.sub(r"[^a-z0-9]+", "-", texto).strip("-")[:50]


# ---------- Calendario ----------

def del_calendario(carpeta):
    """Lo que la app anotó del Calendario del Mac en info.json al empezar a grabar: (texto para Claude, título).
    Sin info.json, o sin título ni invitados, devuelve ("", None)."""
    try:
        info = json.loads((carpeta / "info.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return "", None
    if not isinstance(info, dict):
        return "", None
    titulo = str(info.get("titulo") or "").strip() or None
    invitados = []
    for a in info.get("asistentes") or []:
        if not isinstance(a, dict):
            continue
        nombre, email = str(a.get("nombre") or "").strip(), str(a.get("email") or "").strip()
        quien = f"{nombre} <{email}>" if nombre and email and nombre != email else (nombre or email)
        if quien:
            invitados.append(quien + (" (organiza)" if a.get("organizador") else ""))
    if not titulo and not invitados:
        return "", None
    horario = ""
    try:
        inicio, fin = (dt.datetime.fromisoformat(info[k]) for k in ("inicio", "fin"))
        horario = f" (de {inicio:%H:%M} a {fin:%H:%M})"
    except (KeyError, TypeError, ValueError):
        pass
    texto = (f"Según el calendario, la reunión es «{titulo}»{horario}." if titulo
             else f"Según el calendario{horario}:")
    if invitados:
        texto += (f" Invitados: {', '.join(invitados)}. Úsalos para identificar a las personas; "
                  f"la pista \"Llamada\" puede incluir a varios de ellos.")
    return texto, titulo


# ---------- Principal ----------

def main():
    global _log
    args = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    grupo = args.add_mutually_exclusive_group(required=True)
    grupo.add_argument("--carpeta", type=Path)
    grupo.add_argument("--archivo", type=Path)
    args.add_argument("--en-vivo", action="store_true",
                      help="con --carpeta: transcribe mientras se graba, hasta que aparezca .detener")
    args.add_argument("--sin-resumen", action="store_true",
                      help="solo transcribe (para probar sin llamar a Claude)")
    args = args.parse_args()
    config = cargar_config()
    if args.sin_resumen:
        config["resumen_con"] = "ninguno"

    if args.carpeta:
        carpeta = args.carpeta.expanduser()
        pistas = [(carpeta / "microfono.caf", config["nombre"]), (carpeta / "llamada.caf", "Llamada")]
        pistas = [(ruta, quien) for ruta, quien in pistas if ruta.exists() and ruta.stat().st_size > 0]
        origen = "grabación de Minuta"
    else:
        archivo = args.archivo.expanduser().resolve()
        carpeta = config["carpeta"] / f"{dt.datetime.now():%Y-%m-%d-%H%M}-{slug(archivo.stem) or 'audio'}"
        carpeta.mkdir(parents=True, exist_ok=True)
        pistas = [(archivo, "Audio")] if archivo.exists() else []
        origen = f"archivo {archivo}"

    _log = open(carpeta / "proceso.log", "a", encoding="utf-8")
    try:
        if not pistas and not args.en_vivo:
            raise RuntimeError("No hay audio para procesar.")
        if not config["modelo"].exists():
            raise RuntimeError(f"Falta el modelo de Whisper en {config['modelo']}")

        transcritas, duracion = [], 0.0
        tramos_voz, huellas, en_sala = [], {}, False
        vivas = [(carpeta / f"{ruta.stem}.pcm", quien) for ruta, quien in pistas] if args.carpeta else []
        if args.en_vivo:
            # Espera a que la grabación cree sus copias livianas (o termine sin ellas: grabador antiguo).
            while not any(pcm.exists() for pcm, _ in vivas) and not (carpeta / ".detener").exists():
                time.sleep(1)
                vivas = [(carpeta / f"{n}.pcm", q) for n, q in (("microfono", config["nombre"]), ("llamada", "Llamada"))]
            vivas = [(pcm, quien) for pcm, quien in vivas if pcm.exists()]
            if vivas:
                transcritas, duracion, _ = en_vivo(carpeta, vivas, config)
                decir("ETAPA", "terminando la transcripción")
                en_sala = presencial(dict(transcritas), config["nombre"])
                tramos_voz, huellas = escuchar_voces(carpeta / f"{'microfono' if en_sala else 'llamada'}.pcm", carpeta)
            pistas = [(carpeta / f"{n}.caf", q) for n, q in (("microfono", config["nombre"]), ("llamada", "Llamada"))]
            pistas = [(ruta, quien) for ruta, quien in pistas if ruta.exists() and ruta.stat().st_size > 0]
        elif args.carpeta and pistas:
            # Reunión ya grabada: por pedazos, igual que en vivo.
            vivas = [(carpeta / f"{ruta.stem}.repaso.pcm", quien) for ruta, quien in pistas]
            for (ruta, _), (pcm, _) in zip(pistas, vivas):
                subprocess.run([herramienta("ffmpeg"), "-v", "error", "-y", "-i", str(ruta), "-ar", "16000", "-ac", "1",
                                "-f", "s16le", str(pcm)], check=True)
            (carpeta / ".detener").touch()
            try:
                transcritas, duracion, _ = en_vivo(carpeta, vivas, config)
                en_sala = presencial(dict(transcritas), config["nombre"])
                tramos_voz, huellas = escuchar_voces(carpeta / f"{'microfono' if en_sala else 'llamada'}.repaso.pcm", carpeta)
            finally:
                for pcm, _ in vivas:
                    pcm.unlink(missing_ok=True)
        for ruta, quien in ([] if vivas else pistas):
            etiqueta = "audio" if quien == "Audio" else ("tu micrófono" if ruta.name.startswith("micro") else "la llamada")
            decir("ETAPA", f"preparando {etiqueta}")
            wav = carpeta / f"{ruta.stem}.16k.wav"
            volumen, silencios, segundos = preparar_pista(ruta, wav)
            duracion = max(duracion, segundos)
            compacto = carpeta / f"{ruta.stem}.voz.wav"
            mapa = compactar(wav, silencios, segundos, compacto) if volumen >= -50 else None
            wav.unlink(missing_ok=True)
            if mapa is None:
                decir("ETAPA", f"{etiqueta}: sin voz, la salto")
                compacto.unlink(missing_ok=True)
                continue
            segmentos = a_hora_real(transcribir(compacto, config, etiqueta), mapa)
            compacto.unlink(missing_ok=True)
            transcritas.append((quien, limpiar(segmentos, silencios)))

        por_quien = dict(transcritas)
        if config["nombre"] in por_quien and "Llamada" in por_quien:
            por_quien[config["nombre"]] = quitar_eco(por_quien[config["nombre"]], por_quien["Llamada"])
        hablantes = ", ".join(por_quien) or "—"
        # En persona, sin reconocer tu voz no se sabe cuál eres tú: ahí queda todo a tu nombre, como siempre.
        tuyo, pista = config["nombre"], config["nombre"] if en_sala else "Llamada"
        if en_sala and not any(q == tuyo for _, _, q in tramos_voz):
            tramos_voz, huellas = [], {}
        if tramos_voz and por_quien.get(pista):
            separadas = separar_por_voz(por_quien[pista], tramos_voz, pista)
            if en_sala:   # voces de menos de 10 s: no se sabe de quién son
                separadas["Alguien"] = separadas.pop("Llamada", [])
            por_quien = {k: v for k, v in por_quien.items() if k != pista} | {k: v for k, v in separadas.items() if v}
        voces = [q for q in por_quien if q not in (tuyo, "Llamada", "Alguien")] if tramos_voz else []
        texto = corregir(juntar(list(por_quien.items())), leer_correcciones())
        if not texto.strip():
            raise RuntimeError("No se escuchó a nadie hablar en la grabación.")

        fecha = dt.datetime.now()
        if m := re.match(r"(\d{4}-\d{2}-\d{2})-(\d{2})(\d{2})", carpeta.name):
            fecha = dt.datetime.strptime(m.group(0), "%Y-%m-%d-%H%M")
        minutos = round(duracion / 60)
        encabezado = (f"Transcripción · {fecha:%Y-%m-%d %H:%M} · {minutos} min\n"
                      f"Origen: {origen}\nPistas: {hablantes}\n" + (f"Voces: {', '.join(voces)}\n" if voces else "") + "\n")
        (carpeta / "transcripcion.md").write_text(encabezado + texto + "\n", encoding="utf-8")
        if huellas:   # para ponerle nombre a una voz desde la app
            (carpeta / "voces.json").write_text(json.dumps(huellas, ensure_ascii=False), encoding="utf-8")
        # Las copias livianas ya no sirven: el audio bueno queda en los .caf.
        for sobra in (carpeta / "microfono.pcm", carpeta / "llamada.pcm", carpeta / ".detener"):
            sobra.unlink(missing_ok=True)

        resumen_md = carpeta / "resumen.md"
        if config["resumen_con"] == "ninguno":
            decir("LISTO", str(carpeta / "transcripcion.md"))
            return 0

        decir("ETAPA", "resumiendo con Claude")
        datos = (f"Fecha: {fecha:%Y-%m-%d %H:%M}. Duración: {minutos} min.\n"
                 f"Pistas: {hablantes}. "
                 f"\"{config['nombre']}\" es el micrófono del Mac (la persona que grabó; si la reunión fue "
                 f"presencial, también se escucha ahí al resto de la sala). \"Llamada\" es todo lo que sonó por "
                 f"el computador (puede ser más de una persona). \"Audio\" es un archivo de una sola pista.")
        if voces:
            datos += (f"\nSe distinguieron estas voces: {', '.join(voces)}. Las que tienen nombre se reconocieron "
                      "por la voz. \"Persona 1\", \"Persona 2\" son voces distintas sin nombre: si la conversación deja claro "
                      "quién es una, usa su nombre; si no, deja \"Persona 1\". No adivines. La separación puede fallar en "
                      "frases cortas o cuando hablan encima; lo que dice \"Llamada\" o \"Alguien\" es de alguien que no se pudo distinguir.")
        # Calendario: el nombre de la reunión y los invitados, si la app los encontró al grabar.
        sobre_calendario, titulo_calendario = del_calendario(carpeta)
        if sobre_calendario:
            datos += "\n" + sobre_calendario
        try:
            resumen = resumir(texto, datos, config, carpeta)
        except Exception as e:  # la transcripción ya quedó guardada: aviso y entrego eso
            decir("ERROR", f"El resumen falló ({e}). La transcripción quedó guardada.")
            decir("LISTO", str(carpeta / "transcripcion.md"))
            return 2
        titulo, resumen = separar_titulo(resumen)
        titulo = titulo or titulo_calendario   # si Claude no puso TITULO, la carpeta toma el del calendario
        # La plantilla puede agregar una minuta comercial después de "===MINUTA===": va en su propio archivo.
        resumen, _, minuta = resumen.partition("===MINUTA===")
        resumen_md.write_text(resumen.strip() + "\n", encoding="utf-8")
        if minuta.strip():
            (carpeta / "minuta.md").write_text(minuta.strip() + "\n", encoding="utf-8")

        if config["borrar_audio"] and args.carpeta:
            for ruta, _ in pistas:
                ruta.unlink(missing_ok=True)

        if titulo and slug(titulo) and re.fullmatch(r"\d{4}-\d{2}-\d{2}-\d{4}", carpeta.name):
            nueva = carpeta.with_name(f"{carpeta.name}-{slug(titulo)}")
            if not nueva.exists():
                _log.close()
                carpeta.rename(nueva)
                carpeta = nueva
                _log = open(carpeta / "proceso.log", "a", encoding="utf-8")
        decir("LISTO", str(carpeta / "resumen.md"))
        return 0
    except Exception as e:
        decir("ERROR", str(e))
        return 1
    finally:
        _log.close()


if __name__ == "__main__":
    sys.exit(main())
