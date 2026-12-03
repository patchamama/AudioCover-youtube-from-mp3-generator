#!/usr/bin/env bash
# Crea un MP4 por cada MP3 (portada + título + duración), los une en un único
# vídeo final, genera el índice de capítulos para YouTube y un visor web
# (index.html) con servidor local para reordenar, renombrar y reproducir pistas.
#
# Uso: ./audiocover.sh [opciones] [archivo.mp3]
#   (sin archivo: procesa todos los .mp3; ignora metadatos macOS ._*)
#   --serve        solo arrancar el visor/servidor (no convierte)
#   --no-serve     no arrancar el servidor al terminar
#   --no-open      no abrir el navegador
#   --port N       puerto del servidor (8765)
#   --model NAME   modelo Whisper: tiny|base|small|medium|large-v3|turbo (small)
#   --keep-names   conservar los nombres de archivo como títulos (no usar Whisper)
#   --whisper-titles  generar títulos con Whisper (por defecto)
#   --force        regenerar todos los MP4 aunque estén al día
#   --regen-html   sobrescribir index.html con la versión de este script
#
# Los .mp4 y .mov que no tengan .mp3 equivalente se recodifican (1280x720, 30 fps,
# H.264/AAC, giro y HDR normalizados) y se añaden al vídeo final
# (en el índice aparecen como "Video [nombre]").
#
# Los índices Audible con nombre y duración en líneas separadas se convierten
# al confirmar su origen; se conserva el original en <archivo>.txt.chapters.bak.
# Si un TXT con el mismo nombre que el MP3 tiene líneas "HH:MM:SS título",
# esos instantes cambian la portada/título dentro de la pista. Ej.: podcast.txt
#
# Los botones «Editar subtítulos», «Editar capítulos» y «Editar índice» abren
# un editor con guardado validado y copia original .editor.bak. El índice manual
# se conserva hasta regenerarlo; cerrar el editor recarga subtítulos y pistas.
# En Subtítulos, «Descargar texto» y «Descargar Markdown» exportan la vista
# seleccionada sin tiempos, con párrafos unidos y encabezados de capítulo.
# Los capítulos del índice se muestran debajo de cada pista en el visor;
# se puede pulsar cada capítulo para reproducirlo desde su tiempo de inicio.
# Las tareas largas muestran un indicador giratorio en el botón de origen;
# la transcripción de subtítulos informa el avance real del audio procesado.
# El botón «Detectar / corregir capítulos» del índice usa la transcripción completa
# para detectar capítulos y ajustar sus tiempos; después reconstruye el vídeo.
#
# Requisitos (se instalan solos si faltan): ffmpeg y python3 (brew / apt),
# un entorno virtual en ~/.cache/mp3-cover con Pillow y Whisper
# (mlx-whisper en Apple Silicon -> GPU Metal; faster-whisper en el resto).

set -euo pipefail
# ffconcat exige punto decimal. En locales como de_DE, awk puede emitir 318,049333.
export LC_NUMERIC=C

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
APP_HOME="${MP3COVER_HOME:-$HOME/.cache/mp3-cover}"
VENV="$APP_HOME/venv"
PY="$VENV/bin/python"
APP_PY="$APP_HOME/mp3cover.py"
STATE_DIR=".mp3cover"
OS_NAME="$(uname -s)"
ARCH="$(uname -m)"

REF_WIDTH="1280"
REF_HEIGHT="720"
REF_AUDIO_BITRATE_KBPS="133"
REF_AUDIO_SR="44100"
# Una portada fija no necesita 29,97 fotogramas idénticos por segundo. Con 1 fps
# el trabajo se reduce drásticamente. Todas las pistas deben compartir fps para
# poder unirse sin recodificar; se puede cambiar con TRACK_FPS=29.97
TRACK_FPS="${TRACK_FPS:-${CHAPTER_VIDEO_FPS:-1}}"
DEFAULT_COVER="${DEFAULT_COVER:-$HOME/Documents/cover.png}"
FONT_FILE="${FONT_FILE:-}"
# Vídeo final: por defecto <nombre de la carpeta>.mp4 (se fija en main). FINAL_NAME=x.mp4 lo cambia.
FINAL_NAME="${FINAL_NAME:-}"
# Parámetros de compatibilidad (sin B-frames, escala de tiempo común): solo se activan
# si hay MP4 externos que unir con los generados. Sin ellos se usa la vía rápida.
COMPAT_ARGS=""
# Vídeos .mp4/.mov sin .mp3 equivalente: se recodifican a 1280x720 con este fps para poder unirlos.
VIDEO_FPS="${VIDEO_FPS:-30}"
# Título automático: Whisper transcribe los primeros INTRO_SECONDS segundos del
# audio. Se guarda en <nombre>.title.txt: edítalo y se reutiliza.
INTRO_SECONDS="${INTRO_SECONDS:-10}"
WHISPER_MODEL="${WHISPER_MODEL:-small}"
WHISPER_LANGUAGE="${WHISPER_LANGUAGE:-}"  # ej. de; vacío = autodetectar
NO_WHISPER="${NO_WHISPER:-0}"
# Si es 1 se conservan los nombres de archivo y no se generan títulos con Whisper
# (vacío/0 = generarlos).
KEEP_NAMES="${KEEP_NAMES:-}"
VIEWER_MARK="mp3cover-viewer:38"  # debe coincidir con <meta name="generator"> del HTML

PORT=8765
SERVE=1
SERVE_ONLY=0
OPEN_BROWSER=1
FORCE=0
REGEN_HTML=0
INPUT_FILE=""
HEADER_FILE=""
TRACK_TITLE=""
TRACK_FULL_TITLE=""
stems=()
kinds=()
# Progreso visible en la web (.mp3cover/progress.json + progress.log), textos en inglés.
PROGRESS_FILE=""
PROGRESS_DONE=0
PROGRESS_PHASE="Working"
PROGRESS_DETAIL=""
UNIT_PCT_START=0
UNIT_PCT_SPAN=100
SERVER_PID=""
INTERRUPTED=0
LAST_ERROR=""

die() { LAST_ERROR="$*"; echo "Error: $*" >&2; exit 1; }

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n\t' '  '; }

progress_set() {
    # Uso: progress_set PORCENTAJE "fase" "detalle"  (escritura atómica de progress.json)
    [ -n "$PROGRESS_FILE" ] || return 0
    printf '{"running":true,"pid":%s,"percent":%s,"phase":"%s","detail":"%s"}\n' "$$" "$1" \
        "$(json_escape "$2")" "$(json_escape "${3:-}")" > "$PROGRESS_FILE.tmp" \
        && mv -f "$PROGRESS_FILE.tmp" "$PROGRESS_FILE" || true
}

progress_log() {
    if [ -n "$PROGRESS_FILE" ]; then printf '%s\n' "$1" >> "$STATE_DIR/progress.log"; fi
    return 0
}

progress_finish() {
    # Uso: progress_finish ESTADO_DE_SALIDA
    if [ -z "$PROGRESS_FILE" ] || [ "$PROGRESS_DONE" = "1" ]; then return 0; fi
    PROGRESS_DONE=1
    if [ "$1" -eq 0 ]; then
        printf '{"running":false,"pid":%s,"percent":100,"phase":"Done","detail":""}\n' "$$" > "$PROGRESS_FILE"
    elif [ "$INTERRUPTED" = "1" ]; then
        printf '{"running":false,"pid":%s,"percent":0,"phase":"Stopped","detail":""}\n' "$$" > "$PROGRESS_FILE"
    else
        printf '{"running":false,"pid":%s,"percent":100,"phase":"Failed","detail":"","error":"%s"}\n' "$$" \
            "$(json_escape "${LAST_ERROR:-The build failed; see the terminal for details.}")" > "$PROGRESS_FILE"
    fi
}

on_exit() {
    local status=$?
    trap - EXIT
    progress_finish "$status"
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        if [ "$status" -ne 0 ] && [ "$INTERRUPTED" != "1" ]; then
            echo "El proceso falló, pero el visor sigue disponible para ver el error (Ctrl+C para salir)." >&2
            trap 'kill "$SERVER_PID" 2>/dev/null; exit 130' INT TERM
            wait "$SERVER_PID" 2>/dev/null || true
        fi
        kill "$SERVER_PID" 2>/dev/null || true
    fi
}

is_apple_silicon() { [ "$OS_NAME" = "Darwin" ] && [ "$ARCH" = "arm64" ]; }

usage() { sed -n '2,26p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'; }

# ------------------------------------------------------------------ requisitos
run_privileged() {
    if [ "$(id -u)" -eq 0 ]; then "$@"
    elif command -v sudo >/dev/null 2>&1; then sudo "$@"
    else die "Hacen falta privilegios de root para instalar paquetes (sudo no está disponible)."
    fi
}

find_font() {
    local f
    for f in "/System/Library/Fonts/Supplemental/Arial Unicode.ttf" "/Library/Fonts/Arial Unicode.ttf" \
             /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf /usr/share/fonts/dejavu/DejaVuSans.ttf \
             /usr/share/fonts/truetype/noto/NotoSans-Regular.ttf /usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf; do
        if [ -f "$f" ]; then printf '%s\n' "$f"; return 0; fi
    done
    return 1
}

pick_python() {
    # Prefiere versiones con ruedas de mlx; en Apple Silicon exige Python arm64.
    local c candidate
    for c in python3.12 python3.13 python3.11 python3.10 python3.14 python3; do
        for candidate in "$(command -v "$c" 2>/dev/null || true)" "/opt/homebrew/bin/$c" "/usr/local/bin/$c"; do
            [ -n "$candidate" ] && [ -x "$candidate" ] || continue
            "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null || continue
            if is_apple_silicon && [ "$("$candidate" -c 'import platform; print(platform.machine())')" != "arm64" ]; then continue; fi
            printf '%s\n' "$candidate"; return 0
        done
    done
    return 1
}

ensure_system_packages() {
    local missing=0
    command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1 || missing=1
    pick_python >/dev/null 2>&1 || missing=1
    case "$OS_NAME" in
        Darwin)
            if [ "$missing" -eq 1 ]; then
                command -v brew >/dev/null 2>&1 || die "Falta ffmpeg/python3 y Homebrew no está instalado (https://brew.sh). Instálalo y vuelve a ejecutar."
                echo "Instalando ffmpeg y python con Homebrew..."
                brew install ffmpeg python
            fi ;;
        Linux)
            local pkgs=()
            command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1 || pkgs+=(ffmpeg)
            python3 -c 'import ensurepip, venv' >/dev/null 2>&1 || pkgs+=(python3 python3-venv python3-pip)
            find_font >/dev/null 2>&1 || pkgs+=(fonts-dejavu-core)
            if [ "${#pkgs[@]}" -gt 0 ]; then
                command -v apt-get >/dev/null 2>&1 || die "Faltan paquetes (${pkgs[*]}) y este script solo sabe instalarlos con apt (Ubuntu/Debian)."
                echo "Instalando paquetes: ${pkgs[*]}..."
                run_privileged apt-get update -qq
                run_privileged apt-get install -y "${pkgs[@]}"
            fi ;;
        *) die "Sistema no soportado: $OS_NAME (solo macOS y Linux/Ubuntu)." ;;
    esac
    command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1 || die "ffmpeg no se pudo instalar."
}

ensure_whisper() {
    # Apple Silicon: mlx-whisper (GPU Metal, el modelo queda en memoria unificada).
    # Resto de plataformas, o si mlx falla: faster-whisper (CPU/CUDA).
    if is_apple_silicon && ! "$PY" -c 'import mlx_whisper' >/dev/null 2>&1; then
        echo "Instalando mlx-whisper (Apple Silicon)..."
        progress_set 5 "Installing requirements" "mlx-whisper (Apple Silicon GPU) — this can take a few minutes"; progress_log "Installing mlx-whisper..."
        "$PY" -m pip install --quiet mlx-whisper || echo "Aviso: no se pudo instalar mlx-whisper; se usará faster-whisper."
    fi
    if ! "$PY" -c 'import mlx_whisper' >/dev/null 2>&1 && ! "$PY" -c 'import faster_whisper' >/dev/null 2>&1; then
        echo "Instalando faster-whisper..."
        progress_set 6 "Installing requirements" "faster-whisper"; progress_log "Installing faster-whisper..."
        "$PY" -m pip install --quiet faster-whisper || echo "Aviso: no se pudo instalar Whisper; no habrá título automático."
    fi
}

ensure_venv() {
    local base
    mkdir -p "$APP_HOME"
    if [ ! -x "$PY" ]; then
        base=$(pick_python) || die "No se encontró Python 3.9+."
        echo "Creando entorno Python en $VENV ($base)..."
        "$base" -m venv "$VENV" || die "No se pudo crear el entorno virtual (en Ubuntu: sudo apt install python3-venv)."
    fi
}

ensure_python_packages() {
    if ! "$PY" -c 'import PIL' >/dev/null 2>&1; then
        echo "Instalando Pillow..."
        progress_set 3 "Installing requirements" "Pillow (image rendering)"; progress_log "Installing Pillow..."
        "$PY" -m pip install --quiet Pillow
    fi
    if [ "$NO_WHISPER" != "1" ]; then ensure_whisper; fi
    if ! "$PY" -c 'import yt_dlp' >/dev/null 2>&1; then
        echo "Instalando yt-dlp (subtítulos de YouTube)..."
        progress_set 7 "Installing requirements" "yt-dlp (YouTube subtitles)"; progress_log "Installing yt-dlp..."
        "$PY" -m pip install --quiet yt-dlp || echo "Aviso: no se pudo instalar yt-dlp; no se podrán descargar subtítulos."
    fi
}

ensure_font() {
    if [ -z "$FONT_FILE" ]; then FONT_FILE=$(find_font) || die "No se encontró ninguna fuente TrueType; define FONT_FILE=/ruta/fuente.ttf"; fi
    [ -f "$FONT_FILE" ] || die "La fuente no existe: $FONT_FILE"
}

write_if_changed() {
    # Uso: write_if_changed DESTINO < contenido
    local dest="$1" tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/mp3cover.XXXXXX")
    cat > "$tmp"
    chmod 644 "$tmp"
    if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then rm -f "$tmp"; else mv -f "$tmp" "$dest"; fi
}

emit_python() {
cat <<'PYEOF'
#!/usr/bin/env python3
"""Helper embedded in audiocover.sh (generated file, do not edit).

Subcommands: order, stamp, titles, finalize, serve.
"""
import argparse
import hashlib
import html
import json
import mimetypes
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import unicodedata
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

STATE = ".mp3cover"
FINAL = os.environ.get("FINAL_NAME", "final.mp4")
ROOT = None  # carpeta donde se lanzó el servidor; cada proyecto es una subcarpeta suya


def final_name_for(folder):
    """El vídeo final de la carpeta raíz usa FINAL; el de un proyecto, «<proyecto>.mp4»."""
    name = FINAL if (ROOT is None or folder == ROOT) else folder.name + ".mp4"
    stem = name[:-4]
    # Si hay un MP3 con ese nombre, su MP4 se llamaría igual que el final y se pisarían.
    if (folder / f"{stem}.mp3").exists() and not stem.endswith(" (final)"):
        name = f"{stem} (final).mp4"
    return name

# name: (mlx repo, faster-whisper name)
MODELS = {
    "tiny": ("mlx-community/whisper-tiny-mlx", "tiny"),
    "base": ("mlx-community/whisper-base-mlx", "base"),
    "small": ("mlx-community/whisper-small-mlx", "small"),
    "medium": ("mlx-community/whisper-medium-mlx", "medium"),
    "large-v3": ("mlx-community/whisper-large-v3-mlx", "large-v3"),
    "turbo": ("mlx-community/whisper-large-v3-turbo", "large-v3-turbo"),
}
LANGUAGES = ["auto", "de", "en", "es", "fr", "it", "pt"]


# --------------------------------------------------------------------- helpers
def read_text(path):
    try:
        return Path(path).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def load_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def write_atomic(path, text):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    # Nombre temporal único: dos peticiones simultáneas no deben pisarse.
    tmp = path.with_name(f"{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def fmt_time(seconds):
    s = int(seconds)
    h, m, x = s // 3600, s % 3600 // 60, s % 60
    return f"{h}:{m:02d}:{x:02d}" if h else f"{m}:{x:02d}"


def strip_special(text):
    """Quita caracteres raros (hangul, CJK, cirílico, emojis, control...) que
    Whisper inventa cuando se equivoca de idioma. Se conservan letras latinas
    (con acentos, ß, ñ...), dígitos, puntuación y espacios."""
    out = []
    for ch in unicodedata.normalize("NFC", text or ""):
        cat = unicodedata.category(ch)
        if ch.isspace():
            out.append(" ")
        elif cat[0] == "L":
            if unicodedata.name(ch, "").startswith("LATIN"):
                out.append(ch)
        elif cat == "Nd" or cat[0] == "P" or ch in "+&%€$@#":
            out.append(ch)
    return " ".join("".join(out).split())


def clean_title(text, limit=100):
    text = strip_special(text)
    if len(text) > limit:
        text = text[:limit].rsplit(" ", 1)[0]
    return text


def clean_subtitle(text):
    text = "".join(ch for ch in (text or "") if unicodedata.category(ch)[0] != "C" or ch == " ")
    return " ".join(text.split())


def full_title(title, name, video=False, with_name=True, with_title=True):
    """Título + [archivo]; los vídeos externos llevan «Video» delante del nombre.
    Sin título (o con with_title=False) no se omite el nombre (la línea quedaría vacía)."""
    if not with_title:
        title = ""
    if with_name or not title:
        label = f"Video [{name}]" if video else f"[{name}]"
    else:
        label = "Video" if video else ""
    return f"{title} {label}".strip()


def list_projects(root):
    """La carpeta raíz y sus subcarpetas que parecen proyectos (con .mp3cover o MP3/MP4)."""
    items = [{"id": "", "name": root.name, "tracks": len(source_stems(root)),
              "processed": (root / STATE / "built.json").is_file()}]
    for d in sorted(root.iterdir(), key=lambda x: x.name.lower()):
        if not d.is_dir() or d.name.startswith((".", "_")):
            continue
        if (d / STATE).is_dir() or any(d.glob("*.mp3")) or any(p.suffix.lower() in VIDEO_EXTS for p in d.iterdir()):
            items.append({"id": d.name, "name": d.name, "tracks": len(source_stems(d)),
                          "processed": (d / STATE / "built.json").is_file()})
    return items


def load_yt_url(folder):
    """URL de YouTube con la que se trabaja (carpeta sin MP3/MP4, o vídeo asociado)."""
    return read_text(folder / STATE / "youtube-url.txt")


def chapter_stamp(seconds):
    seconds = int(seconds)
    return f"{seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d}"


def chapter_seconds(stamp):
    parts = [int(p) for p in stamp.split(":")]
    if len(parts) not in (2, 3) or any(p >= 60 for p in parts[1:]):
        raise ValueError(f"Invalid chapter time: {stamp}")
    return sum(p * 60 ** i for i, p in enumerate(reversed(parts)))


def parse_chapter_text(text, audible=False):
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if not lines:
        return "absolute", []
    stamp = r"\d+(?::\d{1,2}){1,2}"
    paired = len(lines) % 2 == 0 and all(
        re.fullmatch(stamp, lines[i]) for i in range(1, len(lines), 2))
    chapters = []
    if paired:
        elapsed = 0
        for name, duration in zip(lines[::2], lines[1::2]):
            seconds = chapter_seconds(duration)
            if not seconds:
                raise ValueError(f"Chapter duration must be positive: {name}")
            chapters.append((elapsed, name))
            elapsed += seconds
        if not audible:
            raise ValueError("Audible duration index needs confirmation before conversion")
    else:
        for line in lines:
            match = re.fullmatch(rf"({stamp})\s+(.+?)", line)
            if not match:
                continue  # Legacy indexes may contain headers and notes.
            name = re.sub(r"\s+---\s*$", "", match[2]).strip()
            if not name:
                raise ValueError("Chapter title is empty")
            chapters.append((chapter_seconds(match[1]), name))
    if not chapters:
        raise ValueError("No valid chapter lines found")
    if any(b[0] <= a[0] for a, b in zip(chapters, chapters[1:])):
        raise ValueError("Chapter start times must be strictly ascending")
    return ("audible" if paired else "absolute"), chapters


def save_chapters(path, chapters):
    path = Path(path)
    text = "".join(f"{chapter_stamp(start)} {title}\n" for start, title in chapters)
    # Validate the whole replacement before backing up or changing any bytes.
    parse_chapter_text(text)
    backup = Path(str(path) + ".chapters.bak")
    if path.exists() and not backup.exists():
        shutil.copy2(path, backup)
    write_atomic(path, text)


def is_link_text(text):
    """True si el texto es solo un enlace (una línea http/https): no es un índice de capítulos."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return len(lines) == 1 and re.match(r"^https?://\S+$", lines[0]) is not None


def cmd_chapters(args):
    path = Path(args.path)
    try:
        text = path.read_text(encoding="utf-8-sig")
        if is_link_text(text):  # «<nombre>.txt» con solo un enlace (p. ej. un vídeo de YouTube ya descargado)
            if args.inspect:
                print("link")
            return
        kind, chapters = parse_chapter_text(text, audible=True)
        if args.inspect:
            print(kind)
            return
        if kind == "audible":
            if not args.convert_audible:
                raise ValueError("Confirm the Audible duration format before converting this index")
            save_chapters(path, chapters)
            text = path.read_text(encoding="utf-8")
        for line in text.splitlines():
            match = re.match(r"^\s*(\d+(?::\d{1,2}){1,2})\s+(.+)", line)
            if match:
                title = re.sub(r"\s+---\s*$", "", match[2])
                if title.strip():
                    print(f"{match[1]}\t{title}")
    except (OSError, ValueError) as exc:
        raise SystemExit(f"Error: {exc}")


def chapter_words(text):
    text = unicodedata.normalize("NFKD", text.casefold())
    text = "".join(c for c in text if not unicodedata.combining(c))
    return " ".join(re.findall(r"[^\W_]+", text))


_CHAPTER_NUMBERS = {}
for _words in (
    "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty",
    "cero uno dos tres cuatro cinco seis siete ocho nueve diez once doce trece catorce quince dieciseis diecisiete dieciocho diecinueve veinte",
    "null eins zwei drei vier funf sechs sieben acht neun zehn elf zwolf dreizehn vierzehn funfzehn sechzehn siebzehn achtzehn neunzehn zwanzig",
):
    _CHAPTER_NUMBERS.update({word: i for i, word in enumerate(_words.split())})


def chapter_marker(text):
    match = re.match(r"^(capitulo|chapter|kapitel) (\w+)\b", chapter_words(text))
    if not match:
        return None
    number = int(match[2]) if match[2].isdigit() else _CHAPTER_NUMBERS.get(match[2])
    return (number, match[1]) if number is not None else None


def retime_unmatched_chapters(chapters, anchors, duration=None, nominal_duration=None):
    """Keep valid estimates; fit conflicting gaps between confirmed boundaries."""
    starts = [start for start, _ in chapters]
    if not anchors:
        return chapters
    for index, start in anchors:
        starts[index] = start
    source_end = max(nominal_duration or duration or starts[-1] + 1, chapters[-1][0] + 1)
    last_index, last_start = anchors[-1]
    target_end = int(duration) if duration else source_end + last_start - chapters[last_index][0]
    boundaries = [(-1, 0, 0)] + [(i, chapters[i][0], start) for i, start in anchors]
    boundaries.append((len(chapters), source_end, target_end))
    for (left_i, source_left, target_left), (right_i, source_right, target_right) in zip(boundaries, boundaries[1:]):
        low = -1 if left_i == -1 else target_left
        gap = range(left_i + 1, right_i)
        if all(low < starts[i] < target_right for i in gap):
            continue
        previous = low
        for i in gap:
            minimum, maximum = previous + 1, target_right - (right_i - i)
            if minimum > maximum or source_right <= source_left:
                raise ValueError("Not enough room between chapter matches at one-second precision; index unchanged")
            ratio = (chapters[i][0] - source_left) / (source_right - source_left)
            estimate = round(target_left + ratio * (target_right - target_left))
            starts[i] = min(maximum, max(minimum, estimate))
            previous = starts[i]
    return [(start, chapters[i][1]) for i, start in enumerate(starts)]


def chapter_nominal_duration(path):
    """Read the original Audible duration sum without changing its backup."""
    try:
        text = Path(str(path) + ".chapters.bak").read_text(encoding="utf-8-sig")
        kind, original = parse_chapter_text(text, audible=True)
        if kind == "audible" and original:
            return original[-1][0] + chapter_seconds(text.split()[-1])
    except (OSError, ValueError):
        pass
    return None


def chapter_line(text, limit=50):
    """Full spoken heading line, capped to its first ``limit`` characters."""
    return " ".join(text.split())[:limit].rstrip()


def align_chapters(chapters, segments, duration=None, nominal_duration=None):
    windows = []
    for i, (start, end, text) in enumerate(segments):
        words, raw = chapter_words(text), " ".join(text.split())
        # A heading may be split over adjacent Whisper segments.
        for nxt in segments[i + 1:i + 3]:
            if nxt[0] - end > 2 or nxt[1] - start > 12:
                break
            words += " " + chapter_words(nxt[2])
            raw += " " + " ".join(nxt[2].split())
            end = nxt[1]
        windows.append((int(start), words, raw))
    missed, aligned, spoken = [], [], {}
    if chapters:
        anchors = []
        for index, (estimate, title) in enumerate(chapters):
            marker, target = chapter_marker(title), chapter_words(title)
            matches = [(start, raw) for start, words, raw in windows
                       if (chapter_marker(words) and chapter_marker(words)[0] == marker[0]
                           if marker else words == target or words.startswith(target + " "))]
            found = next(((s, raw) for s, raw in matches if not anchors or s > anchors[-1][1]), None)
            if found is None:
                missed.append(title)
            else:
                anchors.append((index, found[0]))
                if marker:
                    spoken[index] = chapter_line(found[1])
        aligned = retime_unmatched_chapters(chapters, anchors, duration, nominal_duration)
        aligned = [(start, spoken.get(i, title)) for i, (start, title) in enumerate(aligned)]
    else:
        seen = set()
        for start, words, raw in windows:
            marker = chapter_marker(words)
            if marker and marker[0] not in seen and (not aligned or start > aligned[-1][0]):
                seen.add(marker[0])
                aligned.append((start, chapter_line(raw)))
    if any(b[0] <= a[0] for a, b in zip(aligned, aligned[1:])):
        raise ValueError("Chapter matches conflict with unmatched estimates; index unchanged. Review the transcript and TXT.")
    return aligned, missed


def chapter_index_text(folder, built, opts):
    return "\n".join(line for _, line in chapter_index_lines(folder, built, opts))


def chapter_index_lines(folder, built, opts):
    """[(nombre de pista, línea de índice)] con un renglón por capítulo."""
    lines = []
    for track in (built or {}).get("tracks", []):
        name, offset, duration = track["name"], track["start"], track["duration"]
        path = folder / f"{name}.txt"
        try:
            _, chapters = parse_chapter_text(path.read_text(encoding="utf-8-sig")) if path.exists() else ("absolute", [])
        except ValueError:
            chapters = []  # Startup conversion will explain invalid/unconfirmed input.
        if duration:
            chapters = [(s, t) for s, t in chapters if s < duration]
        entries = chapters if chapters and chapters[0][0] == 0 else [(0, title_of(folder, name))] + chapters
        for i, (start, title) in enumerate(entries):
            end = entries[i + 1][0] if i + 1 < len(entries) else duration
            synthetic = not chapters or chapters[0][0] != 0
            label = full_title(title, name, track.get("video", False), opts["filename"],
                               opts.get("title", True) or not (synthetic and i == 0))
            lines.append((name, f"{fmt_time(offset + start)} {label}"
                          + (f" ({fmt_time(max(0, end - start))})" if opts["duration"] else "")))
    return lines


def load_index_opts(folder):
    """Opciones del índice de YouTube: incluir [nombre de archivo] y/o la duración de cada pista."""
    saved = load_json(folder / STATE / "index-options.json") or {}
    return {"title": bool(saved.get("title", True)), "filename": bool(saved.get("filename", True)), "duration": bool(saved.get("duration", True))}


PAGE_RE = re.compile(r"^(\d+)")


def media_page(stem):
    """Número de página del libro: los dígitos con los que empieza el nombre («010_Audio…» -> 10)."""
    match = PAGE_RE.match(stem)
    return int(match[1]) if match else None


def pdf_files(folder):
    return sorted(p.name for p in folder.iterdir()
                  if p.is_file() and p.suffix.lower() == ".pdf" and not p.name.startswith("."))


def load_pdf_opts(folder):
    """PDF elegido, si se muestran sus páginas y el desfase: página PDF = número del medio + desfase."""
    saved = load_json(folder / STATE / "pdf-options.json") or {}
    name = saved.get("file") if saved.get("file") in pdf_files(folder) else ""
    try:
        offset = max(-9999, min(9999, int(saved.get("offset", 0))))
    except (TypeError, ValueError):
        offset = 0
    return {"file": name, "show": bool(saved.get("show")) and bool(name), "offset": offset}


def update_pdf_opts(folder, data):
    """Aplica pdf_file / pdf_show / pdf_offset. Devuelve (opciones, error o None)."""
    opts = load_pdf_opts(folder)
    before = dict(opts)
    if "pdf_file" in data:
        name = str(data["pdf_file"] or "")
        if name and name not in pdf_files(folder):
            return opts, "unknown PDF"
        opts["file"] = name
    if "pdf_offset" in data:
        try:
            opts["offset"] = max(-9999, min(9999, int(data["pdf_offset"])))
        except (TypeError, ValueError):
            return opts, "invalid page offset"
    if "pdf_show" in data:
        opts["show"] = bool(data["pdf_show"])
    opts["show"] = opts["show"] and bool(opts["file"])
    write_atomic(folder / STATE / "pdf-options.json", json.dumps(opts))
    if opts != before and (before["show"] or opts["show"]):
        # the page is drawn into each track's MP4: the video must be rebuilt
        write_atomic(folder / STATE / "chapters-dirty", "Rebuild to update PDF pages.\n")
    return opts, None


def pdf_page_for_track(folder, stem):
    """(PDF path, real page) when page display is on and the track name starts with digits; else None."""
    opts, page = load_pdf_opts(folder), media_page(stem)
    if not (opts["show"] and opts["file"]) or page is None:
        return None
    return folder / opts["file"], page + opts["offset"]


def render_pdf_page(pdf_path, number, out_png, size=(1280, 720)):
    """Dibuja una página del PDF centrada en un lienzo del tamaño del vídeo (pypdfium2, se instala solo)."""
    try:
        import pypdfium2 as pdfium
    except ImportError:
        ensure_ca_bundle()
        subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "pypdfium2"], check=True)
        import pypdfium2 as pdfium
    from PIL import Image
    pdf = pdfium.PdfDocument(str(pdf_path))
    try:
        if not 1 <= number <= len(pdf):
            return False
        page = pdf[number - 1]
        width, height = page.get_size()
        scale = min(size[0] / width, size[1] / height)
        image = page.render(scale=scale).to_pil().convert("RGB")
    finally:
        pdf.close()
    canvas = Image.new("RGB", size, (24, 26, 32))
    canvas.paste(image, ((size[0] - image.width) // 2, (size[1] - image.height) // 2))
    canvas.save(out_png, "PNG")
    return True


# ------------------------------------------------- PDF enriquecido (enlaces a los audios en el margen)
ENRICHED_SUFFIX = "_enriquecido"
ENRICH_MARK = b"/AudioCoverEnriched"


def label_from_stem(stem):
    """Nombre del audio sin el número de página inicial: «010_Audio_2.8_LB» -> «Audio 2.8 LB»."""
    return re.sub(r"\s+", " ", re.sub(r"^\d+[\s_.\-]*", "", stem).replace("_", " ")).strip()


def link_service(url):
    host = (urlparse(url).netloc or "").lower()
    if "spotify" in host:
        return "spotify"
    if "youtu" in host:
        return "youtube"
    return "link"


def enrich_plan(folder, final_name, yt_id=""):
    """{página real del PDF: [ {label, url, kind} ]} para insertar en el PDF.
    - Cada pista cuyo nombre empieza por dígitos: enlace a su sección del vídeo en YouTube
      (https://youtu.be/<id>?t=<segundos>) si hay id; si no, al archivo local: el .mp3 si existe
      (no el MP4 generado de él) o, si la pista es un vídeo, ese vídeo.
    - Cada .txt que solo contiene un enlace (Spotify, YouTube, ejercicios en línea) con dígitos al inicio."""
    offset = load_pdf_opts(folder)["offset"]
    order = effective_order(folder)
    built = load_json(folder / STATE / "built.json") or {}
    starts = {t["name"]: t["start"] for t in built.get("tracks", [])}
    if yt_id:
        running = 0.0
        for stem in order:   # sin vídeo final construido: se estima sumando duraciones en orden
            starts.setdefault(stem, running)
            running = starts[stem] + duration_of(source_media(folder, stem))
    plan = {}
    for stem in order:
        page = media_page(stem)
        if page is None:
            continue
        if yt_id:
            item = {"kind": "youtube", "url": f"https://youtu.be/{yt_id}?t={int(starts.get(stem, 0))}"}
        else:
            # el audio original (.mp3) si existe; solo las pistas que son vídeo enlazan su vídeo,
            # nunca el MP4 generado a partir de un MP3
            item = {"kind": "local", "url": source_media(folder, stem).resolve().as_uri()}
        plan.setdefault(page + offset, []).append(dict(item, label=label_from_stem(stem) or stem))
    for stem, url in link_files(folder, with_downloaded=True):
        page = media_page(stem)
        if page is None:
            continue
        service = link_service(url)
        name = {"spotify": "Spotify", "youtube": "YouTube"}.get(service, "Link")
        plan.setdefault(page + offset, []).append(
            {"kind": service, "url": url, "label": f"{name}: {label_from_stem(stem) or stem}"})
    return plan


def enriched_pdf_path(folder, pdf_name):
    """«<pdf>_enriquecido.pdf». Se reemplaza un PDF enriquecido generado por esta app, pero nunca uno que
    no lo sea (p. ej. hecho a mano): en ese caso se usa «… (2).pdf», «… (3).pdf»."""
    stem = Path(pdf_name).stem
    for n in range(1, 100):
        path = folder / (f"{stem}{ENRICHED_SUFFIX}.pdf" if n == 1 else f"{stem}{ENRICHED_SUFFIX} ({n}).pdf")
        if not path.exists() or ENRICH_MARK in path.read_bytes():
            return path
    raise ValueError("Too many enriched PDFs")


def enriched_pdf_files(folder, pdf_name):
    stem = Path(pdf_name).stem if pdf_name else ""
    return sorted(p.name for p in folder.glob("*.pdf")
                  if stem and p.name.startswith(stem + ENRICHED_SUFFIX) and not p.name.startswith("."))


def write_enriched_pdf(src, plan, out, check=lambda: None, progress=lambda fraction, line: None):
    """Copia el PDF añadiendo, a la derecha de cada página con enlaces, una etiqueta vertical clicable por enlace.
    Esas páginas se ensanchan lo justo para que las etiquetas queden fuera del contenido (nunca lo tapan).
    El original no se modifica. Devuelve {"pages", "links", "skipped"} (páginas del plan que no existen)."""
    try:
        import pypdf  # noqa: F401
        import reportlab  # noqa: F401
    except ImportError:
        ensure_ca_bundle()
        subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "pypdf", "reportlab"], check=True)
    import io
    import pypdf
    from pypdf import PdfReader, PdfWriter, Transformation
    from pypdf.annotations import Link
    from reportlab.pdfbase.pdfmetrics import stringWidth
    from reportlab.pdfgen import canvas

    colors = {"youtube": ((1, .93, .93), (.7, 0, 0)), "local": ((.92, .95, 1), (0, .2, .6)),
              "spotify": ((.9, 1, .92), (0, .45, .15)), "link": ((.95, .95, .95), (.25, .25, .25))}
    writer = PdfWriter(clone_from=PdfReader(str(src)))
    total, pages, links, skipped = len(writer.pages), 0, 0, []
    numbers = sorted(plan)
    for k, number in enumerate(numbers):
        check()
        progress(k / max(1, len(numbers)), f"PDF page {number} ({k + 1}/{len(numbers)})")
        if not 1 <= number <= total:
            skipped.append(number)
            continue
        page = writer.pages[number - 1]
        if page.get("/Rotate", 0):
            page.transfer_rotation_to_content()
        box = page.mediabox
        left, bottom, width, height = float(box.left), float(box.bottom), float(box.width), float(box.height)
        items = plan[number]
        strip, font = 11.0, 6.6
        extra = len(items) * strip + 6          # new strip of paper on the right, outside the page content
        for name in ("mediabox", "cropbox"):
            edge = getattr(page, name)
            setattr(page, name, pypdf.generic.RectangleObject(
                [float(edge.left), float(edge.bottom), float(edge.right) + extra, float(edge.top)]))
        total_width = width + extra
        buffer = io.BytesIO()
        pen = canvas.Canvas(buffer, pagesize=(total_width, height))
        for i, item in enumerate(items):
            text = item["label"].encode("latin-1", "replace").decode("latin-1")
            while stringWidth(text, "Helvetica", font) > min(300, height * 0.45) and len(text) > 4:
                text = text[:-2].rstrip() + "…" if not text.endswith("…") else text[:-2] + "…"
            text_width = stringWidth(text, "Helvetica", font)
            x, y = width + 3 + i * strip, 22.0
            background, foreground = colors.get(item["kind"], colors["link"])
            pen.saveState()
            pen.setFillColorRGB(*background); pen.setStrokeColorRGB(*foreground); pen.setLineWidth(.4)
            pen.roundRect(x, y - 3, strip - 1.5, text_width + 8, 2, stroke=1, fill=1)
            pen.setFillColorRGB(*foreground)
            pen.translate(x + strip - 1.5 - (strip - 1.5 - font * 0.72) / 2, y + 1)
            pen.rotate(90)
            pen.setFont("Helvetica", font)
            pen.drawString(0, 0, text)
            pen.restoreState()
            rect = (left + x, bottom + y - 3, left + x + strip - 1.5, bottom + y - 3 + text_width + 8)
            writer.add_annotation(page_number=number - 1, annotation=Link(rect=rect, url=item["url"]))
            links += 1
        pen.save()
        buffer.seek(0)
        page.merge_transformed_page(PdfReader(buffer).pages[0], Transformation().translate(left, bottom))
        pages += 1
    writer.add_metadata({ENRICH_MARK.decode(): "1"})
    partial = Path(str(out) + ".partial")
    try:
        with open(partial, "wb") as handle:
            writer.write(handle)
        os.replace(partial, out)
    finally:
        partial.unlink(missing_ok=True)
    progress(1.0, "OK")
    return {"pages": pages, "links": links, "skipped": skipped}


def cmd_pdf_cover(args):
    """Imprime la ruta del PNG con la página del PDF de esta pista, o nada si no aplica."""
    target = pdf_page_for_track(Path("."), args.stem)
    if target and render_pdf_page(target[0], target[1], args.out):
        print(args.out)


def cmd_pdf_stamp(args):
    """Huella de la página que se dibujará en la portada (vacía si no aplica): invalida el MP4 si cambia."""
    target = pdf_page_for_track(Path("."), args.stem)
    if target and target[0].is_file():
        st = target[0].stat()
        print(f"pdf:{target[0].name}:{st.st_size}:{st.st_mtime_ns}:{target[1]}")


def load_cover_opts(folder):
    """Opciones de portada: escribir (o no) la cabecera y los títulos de capítulo sobre la imagen."""
    saved = load_json(folder / STATE / "cover-options.json") or {}
    return {"titles": bool(saved.get("titles", True))}


def title_of(folder, stem):
    text = read_text(folder / f"{stem}.title.txt")
    return text.splitlines()[0].strip() if text else ""


# ------------------------------------------------------- tracks (mp3 and video)
VIDEO_EXTS = (".mp4", ".mov")  # .mov se recodifica a MP4 antes de unirse
KARAOKE_SUFFIX = " (karaoke).mp4"  # vídeo con el karaoke incrustado: nunca es una pista


def source_stems(folder):
    """Pistas: todos los .mp3 y los .mp4 sin .mp3 equivalente (vídeos externos)."""
    # AppleDouble files contain macOS metadata, not playable audio or video.
    mp3 = {p.stem for p in folder.glob("*.mp3") if not p.name.startswith("._")}
    legacy = folder / STATE / "final.stamp"  # final.mp4 creado por versiones anteriores
    videos = {p.stem for p in folder.iterdir()
              if p.is_file() and p.suffix.lower() in VIDEO_EXTS and not p.name.startswith(".")
              and p.stem not in mp3 and p.name != final_name_for(folder)
              and not p.name.endswith(KARAOKE_SUFFIX)
              and not (p.name == "final.mp4" and legacy.exists())}
    return sorted(mp3 | videos)


LINK_RE = re.compile(r"^https?://\S+$")
LINK_SKIP = {"order.txt", "youtube-index.txt"}


def link_files(folder, with_downloaded=False):
    """[(stem, url)] de los .txt cuyo único contenido es un enlace (p. ej. ejercicios online).
    Se ignoran los .title.txt y los .txt con el nombre de una pista (esos son capítulos),
    salvo con with_downloaded=True: enlaces de YouTube ya descargados como vídeo (pista del mismo nombre)."""
    stems = set(source_stems(folder))
    found = []
    for p in sorted(folder.glob("*.txt")):
        if p.name in LINK_SKIP or p.name.endswith(".title.txt") or p.name.startswith("."):
            continue
        if p.stem in stems and not (with_downloaded and is_video(folder, p.stem)):
            continue
        lines = [l.strip() for l in read_text(p).splitlines() if l.strip()]
        if len(lines) == 1 and LINK_RE.match(lines[0]):
            found.append((p.stem, lines[0]))
    return found


def index_with_links(folder, lines_by_track, tracks, total):
    """Mezcla los enlaces en el índice: «Link: <url>» (sin hora, para no romper los
    capítulos de YouTube) justo antes de la primera pista que va después por nombre."""
    links = link_files(folder, with_downloaded=True)
    if not links:
        return [l for _, l in lines_by_track]
    out, pending = [], sorted(links)
    for name, line in lines_by_track:
        while pending and pending[0][0] <= name:
            out.append(f"Link: {pending.pop(0)[1]}")
        out.append(line)
    out += [f"Link: {u}" for _, u in pending]
    return out


def is_video(folder, stem):
    return not (folder / f"{stem}.mp3").exists()


def source_media(folder, stem):
    """Archivo original de la pista: .mp3, o el vídeo (.mp4 si existe; si no, .mov)."""
    if not is_video(folder, stem):
        return folder / f"{stem}.mp3"
    for ext in VIDEO_EXTS:
        for p in (folder / f"{stem}{ext}", folder / f"{stem}{ext.upper()}"):
            if p.exists():
                return p
    return folder / f"{stem}.mp4"


def track_mp4_rel(folder, stem):
    """MP4 listo para unir: el generado desde el MP3, o el vídeo recodificado."""
    return f"{STATE}/video/{stem}.mp4" if is_video(folder, stem) else f"{stem}.mp4"


_durations = {}


def duration_of(path):
    try:
        st = path.stat()
    except OSError:
        return 0.0
    key = (str(path), st.st_mtime_ns, st.st_size)
    if key not in _durations:
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=noprint_wrappers=1:nokey=1", str(path)],
            capture_output=True, text=True).stdout.strip()
        try:
            _durations[key] = float(out)
        except ValueError:
            _durations[key] = 0.0
    return _durations[key]


def effective_order(folder):
    stems = source_stems(folder)
    saved = [l.strip() for l in read_text(folder / "order.txt").splitlines() if l.strip()]
    order = [s for s in saved if s in stems]
    # Las pistas nuevas (no están en order.txt) van tras la última pista ordenada
    # que las precede por nombre, no al final; sin predecesora, al principio.
    for stem in (s for s in stems if s not in saved):
        pos = max((i + 1 for i, o in enumerate(order) if o < stem), default=0)
        order.insert(pos, stem)
    return order


def write_order(folder, order):
    write_atomic(folder / "order.txt", "\n".join(order) + "\n")


# ------------------------------------------------- whisper subtitles (per track)
def track_subs_path(folder, stem):
    return folder / STATE / "subs" / f"{stem}.json"


def load_track_subs(folder, stem):
    return load_json(track_subs_path(folder, stem))


def srt_time(seconds):
    ms = max(0, round(seconds * 1000))
    h, ms = divmod(ms, 3600000)
    m, ms = divmod(ms, 60000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def srt_name(final_name, lang=None):
    """«<proyecto>.srt», o «<proyecto>_<idioma>.srt» para una traducción (p. ej. proyecto_es.srt)."""
    return Path(final_name).stem + (f"_{lang}" if lang else "") + ".srt"


def translated_srt_files(folder, final_name):
    """[{lang, file}] de los SRT traducidos que existen. Los creados con el nombre antiguo
    («<proyecto>.es.srt») se renombran a «<proyecto>_es.srt»."""
    stem, found = Path(final_name).stem, []
    for lang in TRANSLATE_LANGS:
        current, legacy = folder / f"{stem}_{lang}.srt", folder / f"{stem}.{lang}.srt"
        if legacy.is_file() and not current.exists():
            try:
                legacy.rename(current)
            except OSError:
                pass
        if current.is_file():
            found.append({"lang": lang, "file": current.name})
    return found


TRANSLATE_LANGS = ["de", "en", "es", "fr", "it", "pt"]


def tr_subs_path(folder, stem, lang):
    return folder / STATE / "subs-tr" / lang / f"{stem}.json"


def translation_langs(folder):
    root = folder / STATE / "subs-tr"
    if not root.is_dir():
        return []
    return sorted(p.name for p in root.iterdir() if p.name in TRANSLATE_LANGS and any(p.glob("*.json")))


def ensure_ca_bundle():
    """Python de python.org en macOS no trae certificados raíz (CERTIFICATE_VERIFY_FAILED);
    se usa el paquete certifi para las descargas (índice y modelos de idioma)."""
    try:
        import certifi
    except ImportError:
        subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "certifi"], check=True)
        import certifi
    bundle = certifi.where()
    for name in ("SSL_CERT_FILE", "REQUESTS_CA_BUNDLE"):
        if not Path(os.environ.get(name, "")).is_file():
            os.environ[name] = bundle
    return bundle


def reset_argos_caches(translate):
    """Make Argos see packages installed moments ago. It caches the installed languages (lru_cache) and a
    module-level list of loaded translations that keeps pointing at the OLD language objects, so a pivot
    through English is never built and translate() fails with "'NoneType' object has no attribute 'translate'"."""
    clear = getattr(translate.get_installed_languages, "cache_clear", None)
    if clear:
        clear()
    loaded = getattr(translate, "installed_translates", None)
    if hasattr(loaded, "clear"):
        loaded.clear()


def argos_translate(texts, src, dst):
    """Traducción local con Argos Translate (se instala solo; los paquetes de idioma se descargan una vez)."""
    ensure_ca_bundle()
    try:
        import argostranslate.package as package
        import argostranslate.translate as translate
    except ImportError:
        subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "argostranslate"], check=True)
        import argostranslate.package as package
        import argostranslate.translate as translate

    def ready(a, b):
        langs = {lang.code: lang for lang in translate.get_installed_languages()}
        return a in langs and b in langs and langs[a].get_translation(langs[b]) is not None

    if not ready(src, dst):
        package.update_package_index()
        available = package.get_available_packages()
        for a, b in ((src, dst),) if any(p.from_code == src and p.to_code == dst for p in available) \
                else ((src, "en"), ("en", dst)):
            if a == b or ready(a, b):
                continue
            pkg = next((p for p in available if p.from_code == a and p.to_code == b), None)
            if pkg is None:
                raise ValueError(f"No translation package for {a} -> {b}")
            package.install_from_path(pkg.download())
            reset_argos_caches(translate)
    if not ready(src, dst):
        raise ValueError(f"Argos has no usable translation from {src} to {dst}")
    return [translate.translate(text, src, dst) for text in texts]


TRANSLATE_ENGINES = {"argos": None,
                     "llm-3b": "mlx-community/Qwen2.5-3B-Instruct-4bit",
                     "llm-7b": "mlx-community/Qwen2.5-7B-Instruct-4bit"}
LANG_NAMES = {"de": "German", "en": "English", "es": "Spanish", "fr": "French", "it": "Italian", "pt": "Portuguese"}
_llm_cache = {}


def parse_numbered(output, count):
    """{n: texto} de líneas «n| texto» (tolera «n.», «n:», «n)» y comentarios sueltos)."""
    found = {}
    for line in str(output).splitlines():
        match = re.match(r"^\s*(\d+)\s*[|.:)\-]\s*(.*\S)\s*$", line)
        if match and 1 <= int(match[1]) <= count and int(match[1]) not in found:
            found[int(match[1])] = match[2].strip()
    return found


def translate_with_llm(texts, src, dst, generate, job=None, batch=10):
    """Traduce por lotes numerados con un LLM. generate(messages) -> texto.
    Si el modelo se salta líneas, se reintentan una a una; si aun así falla, se conserva el original."""
    names = (LANG_NAMES.get(src, src), LANG_NAMES.get(dst, dst))
    system = (f"You are a professional subtitle translator. Translate each numbered line from {names[0]} to {names[1]}. "
              "Keep exactly the same numbering and the same number of lines, one translation per line in the form "
              "'N| translation'. Translate only; no notes, no explanations, no merging or splitting of lines. "
              "Keep names and numbers, and keep each line short enough to read as a subtitle.")
    out = []
    for start in range(0, len(texts), batch):
        if job is not None:
            job.check()
        chunk = texts[start:start + batch]
        prompt = "\n".join(f"{i}| {text}" for i, text in enumerate(chunk, 1))
        found = parse_numbered(generate([{"role": "system", "content": system}, {"role": "user", "content": prompt}]), len(chunk))
        for i, text in enumerate(chunk, 1):
            if i not in found:
                if job is not None:
                    job.check()
                single = parse_numbered(generate([{"role": "system", "content": system},
                                                  {"role": "user", "content": f"1| {text}"}]), 1)
                found[i] = single.get(1, text)
        out.extend(found[i] for i in range(1, len(chunk) + 1))
    return out


def llm_translate(texts, src, dst, repo, job=None):
    """Traducción con un LLM local en Apple Silicon (mlx-lm). El modelo se descarga la primera vez."""
    if not (sys.platform == "darwin" and os.uname().machine == "arm64"):
        raise ValueError("The local LLM engine needs a Mac with Apple Silicon (use Argos instead)")
    ensure_ca_bundle()
    try:
        import mlx_lm
    except ImportError:
        subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "mlx-lm"], check=True)
        import mlx_lm
    if repo not in _llm_cache:
        if job is not None:
            job.line = f"Loading {repo} (the first time it downloads the model)…"
        _llm_cache.clear()  # one model at a time: unified memory is shared with Whisper
        _llm_cache[repo] = mlx_lm.load(repo)
    model, tokenizer = _llm_cache[repo]

    def generate(messages):
        prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        return mlx_lm.generate(model, tokenizer, prompt=prompt, max_tokens=1500, verbose=False)

    return translate_with_llm(texts, src, dst, generate, job)


def compose_srt(folder, final_name, lang=None):
    """SRT para YouTube: los subtítulos de cada pista desplazados a su instante
    dentro del vídeo final (según built.json). Devuelve (hechas, total)."""
    built = load_json(folder / STATE / "built.json")
    if not built:
        return 0, 0
    lines, n, done = [], 0, 0
    for t in built["tracks"]:
        data = load_json(tr_subs_path(folder, t["name"], lang)) if lang else load_track_subs(folder, t["name"])
        if not data:
            continue
        done += 1
        for start, end, text in data["segments"]:
            if not text:
                continue
            n += 1
            lines.append(f"{n}\n{srt_time(t['start'] + start)} --> {srt_time(t['start'] + end)}\n{text}\n")
    try:
        compose_ass(folder, final_name, lang)
    except Exception:
        pass  # el ASS es un extra: nunca debe impedir el SRT
    target = folder / srt_name(final_name, lang)
    if n:
        write_atomic(target, "\n".join(lines))
    elif target.exists():
        target.unlink()
    return done, len(built["tracks"])


EDITOR_LIMIT = 8 << 20


class EditorError(ValueError):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def safe_editor_path(folder, relative):
    path = folder / relative
    try:
        path.resolve().relative_to(folder.resolve())
    except ValueError:
        raise EditorError(403, "The editor target is outside this project")
    current = path
    while current != folder:
        if current.is_symlink():
            raise EditorError(403, "Symbolic links are not editable")
        current = current.parent
    if folder.is_symlink() or (path.exists() and not path.is_file()):
        raise EditorError(403, "Not an editable regular file")
    return path


def file_revision(path):
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else "absent"


def backup_editor_file(folder, path):
    backup = safe_editor_path(folder, str(path.relative_to(folder)) + ".editor.bak")
    if path.exists() and not backup.exists():
        shutil.copy2(path, backup)


def strict_subtitle_segments(text, vtt=False):
    text = text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    if not text.strip():
        return []
    if vtt and not text.startswith("WEBVTT"):
        raise ValueError("VTT must start with WEBVTT")
    stamp = r"(?:(\d+):)?(\d{2}):(\d{2})[.,](\d{3})"
    timing = re.compile(rf"^({stamp})\s+-->\s+({stamp})(?:[ \t]+[^\n]+)?$")
    def seconds(value):
        match = re.fullmatch(stamp, value)
        if not match or int(match[2]) >= 60 or int(match[3]) >= 60:
            raise ValueError(f"Invalid subtitle timestamp: {value}")
        return int(match[1] or 0) * 3600 + int(match[2]) * 60 + int(match[3]) + int(match[4]) / 1000
    segments = []
    for block in re.split(r"\n[ \t]*\n+", text.strip()):
        lines = block.splitlines()
        if vtt and (lines[0].startswith("WEBVTT") or lines[0].startswith("NOTE") or lines[0] in ("STYLE", "REGION")):
            continue
        index = 0 if "-->" in lines[0] else 1
        if index >= len(lines) or not timing.fullmatch(lines[index]):
            raise ValueError("Each subtitle block needs a valid timestamp range")
        bounds = lines[index].split("-->")
        start, end = seconds(bounds[0].strip()), seconds(bounds[1].strip().split()[0])
        body = "\n".join(lines[index + 1:]).strip()
        if end <= start or not body or (segments and start < segments[-1][0]):
            raise ValueError("Subtitle times must be ordered, have positive duration and nonempty text")
        segments.append([start, end, body])
    return segments


def editable_srt(segments):
    return "\n".join(f"{i}\n{srt_time(start)} --> {srt_time(end)}\n{text}\n"
                     for i, (start, end, text) in enumerate(segments, 1))


def strict_chapter_document(text):
    for line in text.splitlines():
        if re.match(r"^\s*\d", line) and not re.fullmatch(r"\s*\d+(?::\d{1,2}){1,2}\s+\S.*", line):
            raise ValueError(f"Invalid chapter line: {line}")
    return parse_chapter_text(text)[1]


def editor_resource(app, data):
    if data.get("project") != app.project_id:
        raise EditorError(409, "The project changed; close and reopen the editor")
    kind, name = data.get("kind"), data.get("name")
    if kind in ("chapters", "whisper"):
        if name not in effective_order(app.folder):
            raise EditorError(404, "Unknown track")
        relative = f"{name}.txt" if kind == "chapters" else f"{STATE}/subs/{name}.json"
    elif kind == "index":
        relative = "youtube-index.txt"
    elif kind == "youtube":
        relative = f"yt-{data.get('video', '')}.{data.get('lang', '')}.vtt"
        if not SUB_FILE.fullmatch(relative):
            raise EditorError(400, "Invalid subtitle selection")
    else:
        raise EditorError(400, "Unknown editor document type")
    path = safe_editor_path(app.folder, relative)
    if kind in ("whisper", "youtube") and not path.exists():
        raise EditorError(404, "Generate or download the subtitles before editing")
    return kind, path


def chapter_record(app, data):
    _, path = editor_resource(app, dict(data, kind="chapters"))
    if data.get("revision") != file_revision(path):
        raise EditorError(409, "The chapter index changed; reload the track list")
    _, chapters = parse_chapter_text(path.read_text(encoding="utf-8-sig"))
    start = data.get("chapter_start")
    if isinstance(start, bool) or not isinstance(start, (int, float)):
        raise ValueError("Invalid chapter start")
    index = next((i for i, item in enumerate(chapters) if item[0] == start), None)
    if index is None:
        raise EditorError(404, "Unknown chapter")
    end = chapters[index + 1][0] if index + 1 < len(chapters) else duration_of(source_media(app.folder, data["name"]))
    if end <= start:
        raise ValueError("Cannot determine the chapter interval")
    return path, chapters, index, start, end


def save_chapter_titles(app, path, chapters):
    safe_editor_path(app.folder, str(path.relative_to(app.folder)))
    safe_editor_path(app.folder, str(path.relative_to(app.folder)) + ".chapters.bak")
    safe_editor_path(app.folder, f"{STATE}/chapters-dirty")
    safe_editor_path(app.folder, "youtube-index.txt")
    backup_editor_file(app.folder, path)
    save_chapters(path, chapters)
    write_atomic(app.folder / STATE / "chapters-dirty", "Rebuild to update chapter covers.\n")
    write_index_file(app.folder, app.final)


def merge_chapter_subtitles(old, new, start, end):
    merged = []
    for a, b, text in old:
        if b <= start or a >= end:
            merged.append([a, b, text])
        else:
            if a < start:
                merged.append([a, start, text])
            if b > end:
                merged.append([end, b, text])
    for a, b, text in new:
        a, b = max(start, start + a), min(end, start + b)
        if b > a and text:
            merged.append([a, b, text])
    return sorted(merged, key=lambda segment: segment[0])


def ensure_editor_idle(app):
    if app.job.running or progress_state(app.folder).get("running"):
        raise EditorError(409, "A task is running; wait before editing files")


def read_editor_document(app, data):
    with app.job.lock:
        ensure_editor_idle(app)
        kind, path = editor_resource(app, data)
        if path.exists() and path.stat().st_size > EDITOR_LIMIT:
            raise EditorError(413, "The document exceeds the editor size limit")
        raw = path.read_text(encoding="utf-8-sig") if path.exists() else ""
        if kind == "whisper":
            saved = json.loads(raw)
            raw = editable_srt(saved["segments"])
        elif kind == "index" and not path.exists():
            raw = build_state(app.folder, app.final)["index_text"]
        return {"kind": kind, "name": data.get("name"), "video": data.get("video"), "lang": data.get("lang"),
                "project": app.project_id, "revision": file_revision(path), "file": path.name,
                "format": "srt" if kind == "whisper" else "vtt" if kind == "youtube" else "chapters",
                "text": raw}


def save_editor_document(app, data):
    with app.job.lock:
        ensure_editor_idle(app)
        kind, path = editor_resource(app, data)
        if data.get("revision") != file_revision(path):
            raise EditorError(409, "This file changed; reopen it before saving")
        text = data.get("text")
        if not isinstance(text, str) or len(text.encode("utf-8")) > EDITOR_LIMIT or "\x00" in text:
            raise ValueError("Invalid or oversized editor text")
        text = text.replace("\r\n", "\n").replace("\r", "\n")
        # Resolve all derived write targets before making a backup or changing data.
        manual = safe_editor_path(app.folder, f"{STATE}/manual-index")
        safe_editor_path(app.folder, "youtube-index.txt")
        if kind == "whisper":
            segments = strict_subtitle_segments(text)
            duration = duration_of(source_media(app.folder, data["name"]))
            if duration and any(end > duration + 0.05 for _, end, _ in segments):
                raise ValueError("A subtitle ends after the source media")
            saved = json.loads(path.read_text(encoding="utf-8"))
            saved["segments"] = segments
            replacement = json.dumps(saved, ensure_ascii=False)
            safe_editor_path(app.folder, srt_name(app.final))
        elif kind == "youtube":
            strict_subtitle_segments(text, vtt=True)
            replacement = text
        else:
            chapters = strict_chapter_document(text)
            if kind == "chapters":
                duration = duration_of(source_media(app.folder, data["name"]))
                if duration and chapters and chapters[-1][0] >= duration:
                    raise ValueError("A chapter starts after the source media")
                safe_editor_path(app.folder, f"{STATE}/chapters-dirty")
            replacement = text
        backup_editor_file(app.folder, path)
        if kind == "index":
            # Establish manual ownership before automatic refreshes can overwrite it.
            write_atomic(manual, "Manual index; explicit regeneration clears this marker.\n")
        write_atomic(path, replacement)
        if kind == "whisper":
            compose_srt(app.folder, app.final)
        elif kind == "chapters":
            write_atomic(app.folder / STATE / "chapters-dirty", "Rebuild to update chapter covers.\n")
            write_index_file(app.folder, app.final)
        return {"ok": True, "revision": file_revision(path)}


# ------------------------------------------------------------ karaoke (ASS + vídeo incrustado)
KARAOKE_YELLOW = (255, 212, 0)


def cue_words(seg, words):
    """[(inicio, fin, palabra)] de un subtítulo: tiempos reales de Whisper si aún
    coinciden con el texto; si no, las palabras se reparten por longitud."""
    start, end, text = float(seg[0]), float(seg[1]), str(seg[2])
    if words:
        joined = "".join(str(w[2]) for w in words)
        if re.sub(r"\s+", "", joined) == re.sub(r"\s+", "", text):
            real = [(float(w[0]), float(w[1]), str(w[2]).strip()) for w in words if str(w[2]).strip()]
            if real:
                return real
    tokens = text.split()
    if not tokens:
        return []
    weights = [len(w) + 1 for w in tokens]
    total, span, acc, out = sum(weights), max(0.1, end - start), 0, []
    for token, weight in zip(tokens, weights):
        out.append((start + span * acc / total, start + span * (acc + weight) / total, token))
        acc += weight
    return out


def karaoke_cues(folder, lang=None):
    """[(inicio, fin, [(inicio, fin, palabra)])] en la línea de tiempo del vídeo final."""
    built = load_json(folder / STATE / "built.json") or {}
    cues = []
    for track in built.get("tracks", []):
        data = load_json(tr_subs_path(folder, track["name"], lang)) if lang else load_track_subs(folder, track["name"])
        if not data:
            continue
        words, offset = data.get("words") or [], track["start"]
        for k, seg in enumerate(data["segments"]):
            if not seg[2]:
                continue
            found = cue_words(seg, words[k] if k < len(words) else None)
            if found:
                last = max(float(seg[1]), found[-1][1])
                cues.append((offset + float(seg[0]), offset + last, [(offset + a, offset + b, w) for a, b, w in found]))
    cues.sort(key=lambda cue: cue[0])
    return cues


def ass_time(seconds):
    cs = max(0, round(seconds * 100))
    h, cs = divmod(cs, 360000)
    m, cs = divmod(cs, 6000)
    s, cs = divmod(cs, 100)
    return f"{h}:{m:02d}:{s:02d}.{cs:02d}"


def karaoke_ass_name(final_name, lang=None):
    return Path(final_name).stem + (f".{lang}" if lang else "") + ".karaoke.ass"


def karaoke_video_name(final_name, lang=None):
    return Path(final_name).stem + (f".{lang}" if lang else "") + KARAOKE_SUFFIX


def compose_ass(folder, final_name, lang=None):
    """Subtítulos ASS con efecto karaoke (\\kf): amarillo = ya dicho, blanco = pendiente,
    sobre una caja oscura. Se muestran al reproducir con VLC, mpv, etc.; no tocan el MP4."""
    cues = karaoke_cues(folder, lang)
    target = folder / karaoke_ass_name(final_name, lang)
    if not cues:
        target.unlink(missing_ok=True)
        return 0
    yellow = "&H%02X%02X%02X&" % (KARAOKE_YELLOW[2], KARAOKE_YELLOW[1], KARAOKE_YELLOW[0])
    out = ["[Script Info]", "ScriptType: v4.00+", "PlayResX: 1280", "PlayResY: 720", "WrapStyle: 0", "",
           "[V4+ Styles]",
           "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, "
           "Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, "
           "MarginL, MarginR, MarginV, Encoding",
           # BorderStyle 3 = caja opaca con el color de contorno (negro al 70 %): contraste en cualquier fondo.
           f"Style: Karaoke,Arial,44,{yellow.rstrip('&')},&H00FFFFFF,&H4D000000,&H4D000000,-1,0,0,0,100,100,0,0,3,14,0,5,90,90,0,1",
           "", "[Events]", "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"]
    for start, end, words in cues:
        parts = []
        if words[0][0] - start > 0.01:
            parts.append("{\\k%d}" % round((words[0][0] - start) * 100))
        for i, (ws, we, word) in enumerate(words):
            nxt = words[i + 1][0] if i + 1 < len(words) else max(end, we)
            clean = word.replace("{", "(").replace("}", ")").replace("\\", "/")
            parts.append("{\\kf%d}%s%s" % (max(1, round((nxt - ws) * 100)), clean, " " if i + 1 < len(words) else ""))
        out.append(f"Dialogue: 0,{ass_time(start)},{ass_time(end)},Karaoke,,0,0,0,,{''.join(parts)}")
    write_atomic(target, "\n".join(out) + "\n")
    return len(cues)


def find_font_file():
    for candidate in (os.environ.get("FONT_FILE", ""), "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
                      "/Library/Fonts/Arial Unicode.ttf", "/System/Library/Fonts/Helvetica.ttc",
                      "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/dejavu/DejaVuSans.ttf",
                      "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
                      "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf"):
        if candidate and Path(candidate).is_file():
            return candidate
    raise ValueError("No TrueType font found; set FONT_FILE=/path/font.ttf")


def render_karaoke_state(words, current, size, font):
    """PNG RGBA transparente con la frase centrada sobre una caja oscura.
    current = índice de la palabra que se dice (-1 = aún ninguna)."""
    from PIL import Image, ImageDraw
    width, height = size
    image = Image.new("RGBA", size, (0, 0, 0, 0))
    draw = ImageDraw.Draw(image, "RGBA")
    space, max_width = draw.textlength(" ", font=font), width * 0.86
    lines, line, used = [], [], 0.0
    for index, word in enumerate(words):
        w = draw.textlength(word, font=font)
        if line and used + space + w > max_width:
            lines.append(line)
            line, used = [], 0.0
        used += (space if line else 0) + w
        line.append((index, word, w))
    if line:
        lines.append(line)
    line_height = int(font.size * 1.35)
    block_h = line_height * len(lines)
    block_w = max(sum(w for _, _, w in ln) + space * (len(ln) - 1) for ln in lines)
    pad_x, pad_y = 34, 20
    left, top = (width - block_w) / 2, (height - block_h) / 2
    draw.rounded_rectangle((left - pad_x, top - pad_y, left + block_w + pad_x, top + block_h + pad_y),
                           radius=18, fill=(0, 0, 0, 200))
    for row, ln in enumerate(lines):
        x = (width - (sum(w for _, _, w in ln) + space * (len(ln) - 1))) / 2
        for index, word, w in ln:
            color = ((255, 255, 255, 255) if index < current
                     else KARAOKE_YELLOW + (255,) if index == current else (255, 255, 255, 150))
            draw.text((x, top + row * line_height), word, font=font, fill=color)
            x += w + space
    return image


def karaoke_timeline(cues):
    """[(inicio, fin, índice de cue, palabra actual)] sin solapes, para encadenar imágenes."""
    steps, cursor = [], 0.0
    for ci, (start, end, words) in enumerate(cues):
        start = max(start, cursor)
        marks = [(start, -1)] if words[0][0] - start > 0.05 else []
        marks += [(max(start, ws), k) for k, (ws, _, _) in enumerate(words)]
        for i, (t0, k) in enumerate(marks):
            t1 = marks[i + 1][0] if i + 1 < len(marks) else max(end, start + 0.05)
            t0 = max(t0, cursor)
            if t1 - t0 >= 0.02:
                steps.append((t0, t1, ci, k))
                cursor = t1
    return steps


def burn_karaoke(folder, final_name, lang, progress=lambda fraction, line: None, spawn=subprocess.Popen):
    """Incrusta el karaoke en un MP4 nuevo «<final> (karaoke).mp4» sin tocar el final.
    Recodifica el vídeo (el audio se copia). No usa libass: dibuja con Pillow y superpone."""
    from PIL import ImageFont
    final = folder / final_name
    if not final.is_file():
        raise ValueError("Build the final video first")
    cues = karaoke_cues(folder, lang)
    if not cues:
        raise ValueError("No subtitles to burn in; generate (or translate) subtitles first")
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "stream=width,height", "-of", "csv=p=0", str(final)], capture_output=True, text=True).stdout.strip()
    try:
        width, height = (int(v) for v in probe.split(",")[:2])
    except ValueError:
        width, height = 1280, 720
    font = ImageFont.truetype(find_font_file(), max(18, round(height * 0.058)))
    total = duration_of(final)
    steps = karaoke_timeline(cues)
    output = folder / karaoke_video_name(final_name, lang)
    with tempfile.TemporaryDirectory(prefix="mp3cover-karaoke-") as tmp:
        tmp = Path(tmp)
        from PIL import Image
        blank = tmp / "blank.png"
        Image.new("RGBA", (width, height), (0, 0, 0, 0)).save(blank)
        entries, cursor = [], 0.0
        for n, (t0, t1, ci, k) in enumerate(steps):
            if t0 - cursor > 0.02:
                entries.append((blank, t0 - cursor))
            png = tmp / f"s{n:06d}.png"
            render_karaoke_state([w for _, _, w in cues[ci][2]], k, (width, height), font).save(png, compress_level=1)
            entries.append((png, t1 - t0))
            cursor = t1
            if n % 50 == 0:
                progress(0.4 * n / len(steps), f"Rendering karaoke {n}/{len(steps)}")
        if total - cursor > 0.02:
            entries.append((blank, total - cursor))
        listing = "ffconcat version 1.0\n" + "".join(f"file '{p.name}'\nduration {d:.3f}\n" for p, d in entries)
        listing += f"file '{entries[-1][0].name}'\n"
        (tmp / "list.txt").write_text(listing, encoding="utf-8")
        partial = folder / (output.stem + ".partial.mp4")
        command = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-progress", "pipe:1",
                   "-i", str(final), "-f", "concat", "-safe", "0", "-i", str(tmp / "list.txt"),
                   "-filter_complex", "[0:v]fps=10[b];[1:v]format=rgba,fps=10[o];"
                   "[b][o]overlay=0:0:format=auto:eof_action=pass,format=yuv420p[v]",
                   "-map", "[v]", "-map", "0:a?", "-c:v", "libx264", "-preset", "veryfast", "-crf", "20",
                   "-c:a", "copy", "-movflags", "+faststart", str(partial)]
        proc = spawn(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            for line in proc.stdout:
                if line.startswith("out_time_us=") and total:
                    try:
                        done = int(line.split("=", 1)[1]) / 1e6
                    except ValueError:
                        continue
                    progress(0.4 + 0.6 * min(1.0, done / total), f"Encoding {fmt_time(done)} / {fmt_time(total)}")
            error = proc.stderr.read()
        except BaseException:
            proc.kill()
            proc.wait()
            partial.unlink(missing_ok=True)
            raise
        if proc.wait() != 0 or not partial.is_file():
            partial.unlink(missing_ok=True)
            raise ValueError("ffmpeg failed: " + error.strip()[-200:])
        os.replace(partial, output)
    return output.name


# ------------------------------------------------------------------- state
def build_state(folder, final_name):
    order = effective_order(folder)
    built = load_json(folder / STATE / "built.json")
    built_tracks = {t["name"]: t for t in (built or {}).get("tracks", [])}
    tracks = []
    for stem in order:
        rel = track_mp4_rel(folder, stem)
        mp4 = folder / rel
        bt = built_tracks.get(stem)
        tracks.append({
            "name": stem,
            "title": title_of(folder, stem),
            "video": is_video(folder, stem),
            "duration": round(duration_of(mp4), 3) if mp4.exists() else (bt["duration"] if bt else 0),
            "mp4": rel if mp4.exists() else None,
            "start": bt["start"] if bt else None,
            "subs": track_subs_path(folder, stem).exists(),
            "page": media_page(stem),
        })
        chapter_file = folder / f"{stem}.txt"
        try:
            _, chapters = parse_chapter_text(chapter_file.read_text(encoding="utf-8-sig"))
        except (OSError, ValueError):
            chapters = []
        duration = tracks[-1]["duration"]
        tracks[-1]["chapter_revision"] = file_revision(chapter_file)
        tracks[-1]["chapters"] = [{"start": start, "title": title} for start, title in chapters
                                 if not duration or start < duration]
    dirty = bool(order) and (built is None or built.get("order") != order) or any(
        built_tracks.get(t["name"], {}).get("title") != t["title"] for t in tracks)
    opts = load_index_opts(folder)
    manual_index = (folder / STATE / "manual-index").exists() and (folder / "youtube-index.txt").is_file()
    built_list = (built or {}).get("tracks", [])
    if manual_index:
        index_text = (folder / "youtube-index.txt").read_text(encoding="utf-8")
    else:
        index_text = "\n".join(index_with_links(
            folder, chapter_index_lines(folder, built, opts), built_list, (built or {}).get("total", 0))) if built_list else ""
    dirty = dirty or (folder / STATE / "chapters-dirty").exists()
    built_names = [t["name"] for t in (built or {}).get("tracks", [])]
    srt_file = srt_name(final_name)
    return {
        "folder": folder.name,
        "final": final_name if (folder / final_name).exists() else None,
        "built_at": (built or {}).get("built_at"),
        "tracks": tracks,
        "built_order": (built or {}).get("order", []),
        "dirty": dirty,
        "cleaned": (folder / STATE / "cleaned").exists(),
        "index_text": index_text, "index_manual": manual_index,
        "index_opts": opts,
        "cover_opts": load_cover_opts(folder),
        "translated_srt": translated_srt_files(folder, final_name),
        "pdf": dict(load_pdf_opts(folder), files=pdf_files(folder),
                    enriched=enriched_pdf_files(folder, load_pdf_opts(folder)["file"]),
                    yt_id=yt_id_from(load_yt_url(folder) or "") or ""),
        "karaoke": karaoke_files(folder, final_name),
        "translations": translation_langs(folder),
        "total": (built or {}).get("total", 0),
        "srt": {"file": srt_file if (folder / srt_file).exists() else None,
                "done": sum(1 for n in built_names if track_subs_path(folder, n).exists()),
                "total": len(built_names)},
    }


def write_index_file(folder, final_name):
    """Reescribe youtube-index.txt con los títulos actuales."""
    if (folder / STATE / "manual-index").exists():
        return
    text = build_state(folder, final_name)["index_text"]
    if text:
        write_atomic(folder / "youtube-index.txt", text + "\n")


# ------------------------------------------------------------ youtube / subtitles
YT_ID = re.compile(r"(?:youtu\.be/|youtube\.com/(?:watch\?(?:.*&)?v=|embed/|shorts/|live/))([\w-]{11})")
SUB_FILE = re.compile(r"yt-([\w-]{11})\.([\w-]+)\.vtt")
_TAG = re.compile(r"<[^>]+>")
_STAMP = re.compile(r"(?:(\d+):)?(\d{1,2}):(\d{2})[.,](\d{3})")


def yt_id_from(url):
    m = YT_ID.search(url or "")
    return m.group(1) if m else None


def subs_index(folder):
    """{video id: [lang, ...]} de los yt-<id>.<lang>.vtt descargados."""
    found = {}
    for p in sorted(folder.glob("yt-*.vtt")):
        m = SUB_FILE.fullmatch(p.name)
        if m:
            found.setdefault(m.group(1), []).append(m.group(2))
    return found


def _seconds(stamp):
    m = _STAMP.search(stamp)
    h, mi, s, ms = m.groups()
    return int(h or 0) * 3600 + int(mi) * 60 + int(s) + int(ms) / 1000


def parse_vtt(text):
    """VTT -> [[inicio, fin, texto]]. Los subtítulos automáticos de YouTube
    repiten la línea anterior en cada cue ("rolling"): se queda la última."""
    text = text.replace("\r\n", "\n")
    auto = bool(re.search(r"<\d\d:\d\d:\d\d\.\d{3}>|<c[ >]", text))
    cues = []
    for block in re.split(r"\n\n+", text):
        lines = block.split("\n")
        idx = next((i for i, l in enumerate(lines) if "-->" in l), None)
        if idx is None:
            continue
        m = re.match(r"\s*([\d:.,]+)\s*-->\s*([\d:.,]+)", lines[idx])
        if not m:
            continue
        start, end = _seconds(m.group(1)), _seconds(m.group(2))
        body = [html.unescape(_TAG.sub("", l)).strip() for l in lines[idx + 1:]]
        body = [l for l in body if l]
        if not body:
            continue
        line = body[-1] if auto else " ".join(body)
        if cues and cues[-1][2] == line:
            cues[-1][1] = max(cues[-1][1], end)
            continue
        cues.append([start, end, line])
    for a, b in zip(cues, cues[1:]):
        if a[1] > b[0]:
            a[1] = b[0]
    return [[round(a, 2), round(b, 2), t] for a, b, t in cues]


def _ts_seconds(ts):
    parts = [int(x) for x in ts.split(":")]
    while len(parts) < 3:
        parts.insert(0, 0)
    return parts[0] * 3600 + parts[1] * 60 + parts[2]


_TS_LEAD = re.compile(r"^[\W_]*?((?:\d{1,2}:)?\d{1,2}:\d{2})(?!\d)[\s\-–—:.)\]|]*(.+)$")
_TS_TRAIL = re.compile(r"^(.+?)[\s\-–—:(\[|]+((?:\d{1,2}:)?\d{1,2}:\d{2})[)\]]?$")


def parse_description_chapters(text, duration=None):
    """Busca un índice con tiempos en la descripción: líneas «0:00 Título» (o «Título 0:00»).
    Devuelve [{"start": s, "title": t}] si hay al menos 2 tiempos crecientes."""
    found = []
    for raw in (text or "").splitlines():
        line = raw.strip()
        m = _TS_LEAD.match(line)
        if m:
            ts, title = m.group(1), m.group(2)
        else:
            m = _TS_TRAIL.match(line)
            if not m:
                continue
            title, ts = m.group(1), m.group(2)
        title = " ".join(title.split()).strip(" -–—:|")
        secs = _ts_seconds(ts)
        if title and (not duration or secs <= duration + 1):
            found.append({"start": secs, "title": title})
    out = []
    for item in found:  # solo la serie creciente (descarta tiempos sueltos del texto)
        if not out or item["start"] > out[-1]["start"]:
            out.append(item)
    return out if len(out) >= 2 else []


def yt_check(vid):
    """Idiomas de subtítulos disponibles (manuales + automáticos originales) y el índice
    con tiempos de la descripción (capítulos de YouTube o líneas «0:00 Título»)."""
    import yt_dlp
    opts = dict(quiet=True, no_warnings=True, skip_download=True, noplaylist=True)
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"https://www.youtube.com/watch?v={vid}", download=False)
    langs = [{"lang": l, "kind": "manual"} for l in (info.get("subtitles") or {}) if l != "live_chat"]
    auto = info.get("automatic_captions") or {}
    originals = [l for l in auto if l.endswith("-orig")]
    if not originals and info.get("language") in auto:
        originals = [info["language"]]
    langs += [{"lang": l, "kind": "auto"} for l in originals]
    duration = info.get("duration")
    chapters = [{"start": int(c.get("start_time") or 0), "title": " ".join(str(c.get("title", "")).split())}
                for c in (info.get("chapters") or [])]
    source = "chapters"
    if len(chapters) < 2:
        chapters = parse_description_chapters(info.get("description"), duration)
        source = "description"
    return {"id": vid, "title": info.get("title", ""), "duration": duration, "languages": langs,
            "chapters": chapters if len(chapters) >= 2 else [], "chapters_source": source if len(chapters) >= 2 else ""}


def load_yt_info(folder):
    return load_json(folder / STATE / "youtube-info.json")


def safe_stem(title, vid):
    """Nombre de archivo legible a partir del título (sin caracteres problemáticos)."""
    s = re.sub(r'[\\/:*?"<>|#%\x00-\x1f]', " ", title or "")
    s = " ".join(s.split()).strip(" .")[:100].rstrip(" .")
    return s or f"youtube-{vid}"


def yt_download(folder, vid, lang):
    import yt_dlp
    opts = dict(quiet=True, no_warnings=True, skip_download=True, noplaylist=True,
                writesubtitles=True, writeautomaticsub=True, subtitleslangs=[lang],
                subtitlesformat="vtt", outtmpl={"default": str(folder / "yt-%(id)s.%(ext)s")})
    with yt_dlp.YoutubeDL(opts) as ydl:
        ydl.download([f"https://www.youtube.com/watch?v={vid}"])
    if not (folder / f"yt-{vid}.{lang}.vtt").exists():
        raise RuntimeError("YouTube did not return that subtitle")


# ------------------------------------------------------------------ transcriber
def detect_backend():
    try:
        import mlx_whisper  # noqa: F401
        return "mlx"
    except Exception:
        pass
    try:
        import faster_whisper  # noqa: F401
        return "faster-whisper"
    except Exception:
        return None


def mlx_transcribe_progress(transcribe, audio, progress, **options):
    """Observe MLX's frame counter in per-call globals, never a global patch.

    mlx-whisper 0.4.3 has no public callback. Keep its full-file decode and
    shared model holder intact; only its local tqdm factory is adapted.
    """
    if not isinstance(transcribe, types.FunctionType) or "tqdm" not in transcribe.__globals__:
        return transcribe(audio, **options)

    class FrameProgress:
        def __init__(self, *args, total=None, **kwargs):
            self.total, self.n = float(total or 0), 0.0
            progress(0.0)

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def update(self, amount):
            self.n = max(self.n, self.n + float(amount))
            if self.total:
                progress(min(1.0, self.n / self.total))

    local_globals = dict(transcribe.__globals__)
    local_globals["tqdm"] = types.SimpleNamespace(tqdm=FrameProgress)
    isolated = types.FunctionType(transcribe.__code__, local_globals, transcribe.__name__,
                                  transcribe.__defaults__, transcribe.__closure__)
    isolated.__kwdefaults__ = transcribe.__kwdefaults__
    return isolated(audio, **options)


class Transcriber:
    """Keeps the model loaded in this process (MLX uses unified GPU memory)."""

    def __init__(self, model="small", language=""):
        self.model = model
        self.language = None if language in ("", "auto") else language
        self._backend = detect_backend()
        self.warm_started = False
        self.lock = threading.Lock()
        self.loaded_model = None
        self.error = ""
        self.busy = 0
        self._fw = None
        self.want_words = False  # ask the backend for per-word times (karaoke overlay)
        self.last_words = None

    @property
    def backend(self):
        if self._backend is None:  # puede instalarse mientras el servidor ya está en marcha
            self._backend = detect_backend()
        return self._backend

    def _name(self):
        entry = MODELS.get(self.model)
        if self.backend == "mlx":
            return entry[0] if entry else self.model
        return entry[1] if entry else self.model

    def set_model(self, model):
        with self.lock:
            self.model = model
            self.loaded_model = None
            self.error = ""
            self._fw = None

    def _run(self, audio, segments=False, progress=None):
        """Devuelve el texto, o (segmentos, idioma) si segments=True."""
        self.busy += 1
        try:
            with self.lock:
                name = self._name()
                try:
                    if self.backend == "mlx":
                        import mlx_whisper
                        options = dict(path_or_hf_repo=name, language=self.language, condition_on_previous_text=False)
                        if segments and self.want_words:
                            options["word_timestamps"] = True  # per-word times for the karaoke overlay
                        r = (mlx_transcribe_progress(mlx_whisper.transcribe, audio, progress, **options)
                             if progress else mlx_whisper.transcribe(audio, **options))
                        segs = [(s["start"], s["end"], s["text"]) for s in r.get("segments", [])]
                        self._words = [[[w["start"], w["end"], w["word"]] for w in s.get("words") or []]
                                       for s in r.get("segments", [])]
                        text, lang = r["text"], r.get("language", self.language or "")
                    else:
                        if self._fw is None:
                            from faster_whisper import WhisperModel
                            self._fw = WhisperModel(name, compute_type="auto")
                        it, info = self._fw.transcribe(audio, language=self.language, beam_size=1,
                                                       condition_on_previous_text=False,
                                                       word_timestamps=bool(segments and self.want_words))
                        parts = []
                        if progress:
                            progress(0.0)
                        for part in it:
                            parts.append(part)
                            if progress and info.duration:
                                progress(min(1.0, max(0.0, part.end / info.duration)))
                        if progress:
                            progress(1.0)
                        segs = [(s.start, s.end, s.text) for s in parts]
                        self._words = [[[w.start, w.end, w.word] for w in (getattr(s, "words", None) or [])] for s in parts]
                        text, lang = " ".join(s.text for s in parts), info.language
                    self.loaded_model, self.error = self.model, ""
                except Exception as exc:
                    self.error = str(exc)[:200] or exc.__class__.__name__
                    raise
            return (segs, lang) if segments else text
        finally:
            self.busy -= 1

    def warm(self):
        if not self.backend:
            return
        try:
            import numpy as np
            self._run(np.zeros(16000, dtype=np.float32))
        except Exception:
            pass  # self.error already set; the UI shows the red light

    def transcribe_intro(self, media, seconds, start=0):
        if not self.backend:
            return ""
        fd, wav = tempfile.mkstemp(suffix=".wav")
        os.close(fd)
        try:
            command = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-t", str(seconds)]
            if start:
                command += ["-ss", str(start)]
            command += ["-i", str(media), "-vn", "-ac", "1", "-ar", "16000", wav]
            ok = subprocess.run(command).returncode == 0
            if not ok or os.path.getsize(wav) < 1000:  # sin pista de audio
                return ""
            return clean_title(self._run(wav))
        finally:
            os.unlink(wav)

    def transcribe_segments(self, media, progress=None, start=0, duration=None):
        fd, wav = tempfile.mkstemp(suffix=".wav")
        os.close(fd)
        try:
            command = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y"]
            if start:
                command += ["-ss", str(start)]
            command += ["-i", str(media)]
            if duration is not None:
                command += ["-t", str(duration)]
            command += ["-vn", "-ac", "1", "-ar", "16000", wav]
            ok = subprocess.run(command).returncode == 0
            if not ok or os.path.getsize(wav) < 1000:  # sin pista de audio
                return [], ""
            segs, lang = self._run(wav, segments=True, progress=progress)
        finally:
            os.unlink(wav)
        cleaned = [[round(s, 2), round(e, 2), clean_subtitle(t)] for s, e, t in segs]
        words = getattr(self, "_words", None)
        words = words if words is not None and len(words) == len(cleaned) else [[] for _ in cleaned]
        kept = [(c, w) for c, w in zip(cleaned, words) if c[2]]
        # Per-word times (parallel to the returned segments); [] when the backend gave none.
        self.last_words = [[[round(a, 2), round(b, 2), x] for a, b, x in w] for _, w in kept]
        self._words = None
        return [c for c, _ in kept], lang


# ------------------------------------------------------------------ subcommands
def cmd_order(args):
    for stem in effective_order(Path(args.dir)):
        print(stem + "\t" + ("video" if is_video(Path(args.dir), stem) else "mp3"))


def cmd_links(args):
    """Descarga como MP4 los enlaces de YouTube de los .txt (se guardan con el nombre del .txt;
    el paso de vídeo los normaliza después). El resto de enlaces solo van al índice."""
    folder = Path(args.dir)
    todo = [(stem, url) for stem, url in link_files(folder) if yt_id_from(url)]
    if not todo:
        return
    try:
        import yt_dlp
    except ImportError:
        print("Warning: yt-dlp is not installed; YouTube links stay as plain links.", file=sys.stderr)
        return
    fmt = ("bv*[vcodec^=avc1][height<=720]+ba[acodec^=mp4a]/b[ext=mp4][height<=720]/"
           "bv*[height<=720]+ba/b[height<=720]/b")
    for i, (stem, url) in enumerate(todo, 1):
        print(f"[{i}/{len(todo)}] Downloading YouTube link: {stem}", flush=True)
        opts = dict(quiet=True, no_warnings=True, noplaylist=True, format=fmt, merge_output_format="mp4",
                    outtmpl={"default": str(folder / f"{stem}.%(ext)s")})
        try:
            with yt_dlp.YoutubeDL(opts) as ydl:
                ydl.download([f"https://www.youtube.com/watch?v={yt_id_from(url)}"])
        except Exception as exc:  # yt-dlp lanza muchos tipos; el enlace queda como enlace
            print(f"Warning: could not download {url}: {str(exc)[:200]}", file=sys.stderr)
            continue
        if not (folder / f"{stem}.mp4").exists():
            print(f"Warning: {stem}.mp4 was not created", file=sys.stderr)


def cmd_stamp(args):
    h = hashlib.sha256()
    for extra in args.extra:
        h.update(extra.encode())
    for p in map(Path, args.paths):
        h.update(str(p.name).encode())
        try:
            if p.suffix == ".txt":
                h.update(p.read_bytes())
            else:
                st = p.stat()
                h.update(f"{st.st_size}:{st.st_mtime_ns}".encode())
        except OSError:
            h.update(b"-")
    print(h.hexdigest())


def cmd_titles(args):
    folder = Path(args.dir)
    stems = args.stems or effective_order(folder)
    # Limpia caracteres raros de títulos ya generados (p. ej. "Wash트를 Scheduled").
    fixed = 0
    for stem in stems:
        current = title_of(folder, stem)
        cleaned = clean_title(current, 150)
        if current and cleaned != current:
            target = folder / f"{stem}.title.txt"
            if cleaned:
                write_atomic(target, cleaned + "\n")
            else:
                target.unlink()
            fixed += 1
    if fixed:
        print(f"Cleaned special characters from {fixed} title(s)")
    todo = [s for s in stems if not title_of(folder, s)]
    if not todo:
        return
    tr = Transcriber(args.model, args.lang)
    if not tr.backend:
        print("Warning: Whisper is not available; skipping automatic titles.", file=sys.stderr)
        return
    print(f"Whisper ({tr.backend}, model {tr.model}): transcribing {len(todo)} track(s)...", flush=True)
    for i, stem in enumerate(todo, 1):
        text = tr.transcribe_intro(source_media(folder, stem), args.seconds)
        if text:
            write_atomic(folder / f"{stem}.title.txt", text + "\n")
        print(f"[{i}/{len(todo)}] {stem}: {text or '(no text)'}", flush=True)


def cmd_finalize(args):
    folder = Path(args.dir)
    order = effective_order(folder)
    write_order(folder, order)
    if (folder / STATE / "cleaned").exists():
        # Solo queda el vídeo final: se conserva built.json y se refrescan índice y visor.
        done, total = compose_srt(folder, args.final)
        state = build_state(folder, args.final)
        state["subs"] = subs_index(folder)
        write_index_file(folder, args.final)
        state["static"] = True
        write_atomic(folder / STATE / "playlist.js",
                     "window.PLAYLIST = " + json.dumps(state, ensure_ascii=False) + ";\n")
        print(f"Modo limpio: solo se conserva {args.final} ({len(state['tracks'])} pistas)")
        return
    tracks, start = [], 0.0
    for stem in order:
        mp4 = folder / track_mp4_rel(folder, stem)
        if not mp4.exists():
            continue
        dur = duration_of(mp4)
        tracks.append({"name": stem, "title": title_of(folder, stem), "video": is_video(folder, stem),
                       "start": round(start, 3), "duration": round(dur, 3)})
        start += dur
    built = {"order": [t["name"] for t in tracks], "tracks": tracks,
             "total": round(start, 3), "built_at": int(time.time())}
    write_atomic(folder / STATE / "built.json", json.dumps(built, ensure_ascii=False))
    (folder / STATE / "chapters-dirty").unlink(missing_ok=True)
    done, total = compose_srt(folder, args.final)
    state = build_state(folder, args.final)
    state["subs"] = subs_index(folder)
    write_index_file(folder, args.final)
    if len(state["index_text"]) > 5000:
        print(f"Aviso: el índice tiene {len(state['index_text'])} caracteres y YouTube admite 5000 como máximo en la descripción.")
    state["static"] = True
    write_atomic(folder / STATE / "playlist.js",
                 "window.PLAYLIST = " + json.dumps(state, ensure_ascii=False) + ";\n")
    print(f"Índice para YouTube: {folder / 'youtube-index.txt'} "
          f"({len(tracks)} pistas, duración total {fmt_time(start)})")
    if done:
        print(f"Subtítulos Whisper para YouTube: {folder / srt_name(args.final)} ({done}/{total} pistas)")


# ----------------------------------------------------------------------- server
class JobCancelled(Exception):
    """El usuario pulsó «Detener»: la tarea termina limpiamente y sin error."""


class Job:
    def __init__(self):
        self.cancel_event = threading.Event()
        self.cancelled = False
        self.procs = set()
        self.lock = threading.Lock()
        self.running = False
        self.kind = ""
        self.returncode = None
        self.line = ""
        self.log = []
        self.percent = None            # None = indeterminado
        self.total, self.done = 0, 0   # unidades (p. ej. pistas)
        self.unit_start, self.unit_expected = 0.0, None
        self.progress_path = None      # progress.json del script (reconstrucción)
        self.progress_base, self.progress_span = 0.0, 100.0   # tramo de la barra que ocupa esa reconstrucción

    def check(self):
        """Punto de cancelación cooperativo: las tareas lo llaman entre unidades de trabajo."""
        if self.cancel_event.is_set():
            raise JobCancelled()

    def spawn(self, command, **kwargs):
        """Popen registrado: «Detener» termina el proceso y sus hijos (grupo propio)."""
        proc = subprocess.Popen(command, start_new_session=True, **kwargs)
        with self.lock:
            self.procs.add(proc)
        if self.cancel_event.is_set():
            self._kill(proc)
        return proc

    def run(self, command, **kwargs):
        """subprocess.run cancelable: devuelve (returncode, stdout, stderr)."""
        kwargs.setdefault("stdout", subprocess.PIPE)
        kwargs.setdefault("stderr", subprocess.PIPE)
        kwargs.setdefault("text", True)
        proc = self.spawn(command, **kwargs)
        try:
            out, err = proc.communicate()
        finally:
            with self.lock:
                self.procs.discard(proc)
        self.check()
        return proc.returncode, out, err

    @staticmethod
    def _kill(proc):
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except (OSError, ProcessLookupError):
            try:
                proc.terminate()
            except OSError:
                pass

    def cancel(self):
        with self.lock:
            if not self.running or self.cancel_event.is_set():
                return False
            self.cancel_event.set()
            procs = list(self.procs)
        for proc in procs:
            self._kill(proc)
        return True

    def snapshot(self):
        pct, line = self.percent, self.line
        if self.running and self.progress_path:
            d = load_json(self.progress_path)
            if d and d.get("running"):
                raw = d.get("percent")
                pct = None if raw is None else self.progress_base + self.progress_span * float(raw) / 100
                line = " · ".join(x for x in (d.get("phase"), d.get("detail")) if x) or line
        elif self.running and self.total and pct is None:
            frac = 0.0
            if self.unit_expected:
                frac = min(0.95, (time.time() - self.unit_start) / self.unit_expected)
            pct = (self.done + frac) / self.total * 100
        if not self.running and self.returncode == 0:
            pct = 100
        return {"running": self.running, "kind": self.kind, "returncode": self.returncode,
                "line": line, "log": self.log[-15:], "total": self.total, "done": self.done,
                "cancelling": self.running and self.cancel_event.is_set(), "cancelled": self.cancelled,
                "percent": None if pct is None else round(float(pct), 1)}


class App:
    def __init__(self, folder, final, script, transcriber, seconds):
        self.root = self.folder = folder
        self.script = script
        self.tr, self.job = transcriber, Job()
        self.seconds = int(seconds) if float(seconds) == int(seconds) else float(seconds)
        self.lang = transcriber.language or "auto"
        self.translate_fn = argos_translate
        self.llm_translate_fn = llm_translate
        self.speed = None  # segundos de audio transcritos por segundo (para estimar el progreso)

    @property
    def final(self):
        return final_name_for(self.folder)

    @property
    def project_id(self):
        return "" if self.folder == self.root else self.folder.name

    def switch_project(self, project_id):
        with self.job.lock:
            if self.job.running:
                raise ValueError("A task is running")
            target = self.root if not project_id else self.root / project_id
            if project_id and (Path(project_id).name != project_id or project_id.startswith(".")
                               or not target.is_dir()):
                raise ValueError("unknown project")
            self.folder = target

    def whisper_status(self):
        tr = self.tr
        if tr.backend and not tr.warm_started:  # Whisper recién instalado: cargar el modelo
            tr.warm_started = True
            threading.Thread(target=tr.warm, daemon=True).start()
        busy = self.tr.busy > 0 or self.job.running or (
            bool(self.tr.backend) and self.tr.loaded_model != self.tr.model and not self.tr.error)
        return {"backend": self.tr.backend, "model": self.tr.model,
                "loaded": self.tr.loaded_model == self.tr.model,
                "busy": busy, "error": self.tr.error}

    def state(self):
        s = build_state(self.folder, self.final)
        s["static"] = False
        w = self.whisper_status()
        s.update({"backend": w["backend"], "model": w["model"], "model_loaded": w["loaded"],
                  "whisper_busy": w["busy"], "whisper_error": w["error"],
                  "models": list(MODELS), "languages": LANGUAGES, "lang": self.lang,
                  "busy": self.job.running, "seconds": self.seconds,
                  "project": {"root": self.root.name, "current": self.project_id},
                  "yt_url": load_yt_url(self.folder),
                  "yt_info": load_yt_info(self.folder),
                  "subs": subs_index(self.folder)})
        return s

    def start(self, kind, fn):
        job = self.job
        with job.lock:
            if job.running:
                return False
            job.cancel_event.clear()
            job.cancelled, job.procs = False, set()
            job.running, job.kind, job.returncode, job.line, job.log = True, kind, None, "…", []
            job.percent, job.total, job.done, job.unit_expected, job.progress_path = None, 0, 0, None, None
            job.progress_base, job.progress_span = 0.0, 100.0

        def work():
            try:
                job.returncode = fn(job) or 0
                if job.cancel_event.is_set():  # killed child process: not a failure
                    raise JobCancelled()
            except Exception as exc:
                if isinstance(exc, JobCancelled) or job.cancel_event.is_set():
                    job.cancelled, job.returncode, job.line = True, 0, "Cancelled"
                    job.log.append("Cancelled by the user")
                else:
                    job.line = str(exc)[:300] or exc.__class__.__name__
                    job.log.append(job.line)
                    job.returncode = 1
            finally:
                job.running = False

        threading.Thread(target=work, daemon=True).start()
        return True

    # -- tasks (run in a background thread, one at a time)
    def task_rebuild(self, job):
        job.progress_path = self.folder / STATE / "progress.json"
        env = dict(os.environ, WHISPER_MODEL=self.tr.model, INTRO_SECONDS=str(self.seconds),
                   FINAL_NAME=self.final, MP3COVER_ROOT=str(self.root),
                   WHISPER_LANGUAGE="" if self.lang == "auto" else self.lang,
                   COVER_TITLES="1" if load_cover_opts(self.folder)["titles"] else "0")
        proc = job.spawn(["bash", self.script, "--no-serve", "--no-open"],
                         cwd=self.folder, env=env, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT)
        buf = b""
        while True:
            chunk = os.read(proc.stdout.fileno(), 4096)
            if not chunk:
                break
            buf += chunk
            parts = re.split(rb"([\r\n])", buf)
            buf = parts.pop()
            for text, sep in zip(parts[0::2], parts[1::2]):
                line = text.decode("utf-8", "replace").strip()
                if line:
                    job.line = line
                    if sep == b"\n":
                        job.log.append(line)
        return proc.wait()

    def fetch_media(self, job, vid, kind, outdir, lo=0.0, hi=100.0):
        """Descarga el audio (kind="mp3") o el vídeo (kind="mp4", máx. 720p) de YouTube en outdir.
        El MP4 se guarda como «<título> (video).mp4» para no chocar con el MP4 que el script genera
        desde un MP3 homónimo. Devuelve (ruta, ya_existía)."""
        import yt_dlp
        url = f"https://www.youtube.com/watch?v={vid}"
        base = dict(quiet=True, no_warnings=True, noplaylist=True)
        fmt = ("bv*[vcodec^=avc1][height<=720]+ba[acodec^=mp4a]/b[ext=mp4][height<=720]/"
               "bv*[height<=720]+ba/b[height<=720]/b")
        job.line = "Reading video information…"
        with yt_dlp.YoutubeDL(dict(base, skip_download=True, **({"format": fmt} if kind == "mp4" else {}))) as ydl:
            info = ydl.extract_info(url, download=False)
        stem = safe_stem(info.get("title"), vid) + (" (video)" if kind == "mp4" else "")
        target = outdir / f"{stem}.{kind}"
        if target.exists():
            return target, True
        outdir.mkdir(parents=True, exist_ok=True)
        streams = max(1, len(info.get("requested_formats") or [1])) if kind == "mp4" else 1
        budget = 0.85 if kind == "mp4" else 0.9
        state = {"done": 0}

        def setp(frac):
            job.percent = lo + (hi - lo) * frac

        def on_download(d):
            job.check()
            if d.get("status") == "downloading":
                total = d.get("total_bytes") or d.get("total_bytes_estimate")
                if total:
                    setp((state["done"] + d.get("downloaded_bytes", 0) / total) / streams * budget)
                job.line = f"Downloading {'audio' if kind == 'mp3' else 'video'}: {stem}"
            elif d.get("status") == "finished":
                state["done"] += 1
                setp(min(budget, state["done"] / streams * budget))
                job.line = "Converting to MP3…" if kind == "mp3" else "Finishing…"

        def on_post(d):
            if d.get("status") == "started":
                setp(0.92)
                job.line = "Converting to MP3…" if kind == "mp3" else "Merging audio and video…"
            elif d.get("status") == "finished":
                setp(0.99)

        opts = dict(base, outtmpl={"default": str(outdir / f"{stem}.%(ext)s")},
                    progress_hooks=[on_download], postprocessor_hooks=[on_post])
        if kind == "mp3":
            opts.update(format="bestaudio/best", postprocessors=[
                {"key": "FFmpegExtractAudio", "preferredcodec": "mp3", "preferredquality": "192"}])
        else:
            opts.update(format=fmt, merge_output_format="mp4")
        try:
            with yt_dlp.YoutubeDL(opts) as ydl:
                ydl.download([url])
        except Exception:
            job.check()  # a stop request surfaces as JobCancelled, not as a download error
            raise
        job.check()
        if not target.exists():
            raise RuntimeError(f"The {kind.upper()} file was not created")
        return target, False

    def task_download(self, job, vid, kind="mp3"):
        target, existed = self.fetch_media(job, vid, kind, self.folder)
        job.percent = 100
        job.line = f"OK: {target.name}" + (" (already in the folder)" if existed else "")
        return 0

    def task_fetch(self, job, vid, kinds, process):
        """Proyecto nuevo desde una URL: descarga el contenido en la carpeta del proyecto
        (MP3 y/o MP4) y, si se pide, lo procesa (títulos, MP4, vídeo final, índice)."""
        span = 40.0 if process else 100.0
        for i, kind in enumerate(kinds):
            self.fetch_media(job, vid, kind, self.folder, span * i / len(kinds), span * (i + 1) / len(kinds))
        if process:
            job.line, job.percent = "Starting the build…", span
            job.progress_base, job.progress_span = span, 100.0 - span
            return self.task_rebuild(job)
        job.percent = 100
        job.line = f"OK: {len(kinds)} download(s)"
        return 0

    def task_split(self, job, vid, kind):
        """Un archivo por capítulo del índice del vídeo, con el nombre del capítulo («NN - nombre»).
        MP3: copia sin recodificar. MP4: se recodifica para que los cortes sean exactos.
        El archivo completo se mueve a _full/ para que no se duplique en el vídeo final."""
        info = load_yt_info(self.folder)
        if not (info and info.get("id") == vid and len(info.get("chapters") or []) >= 2):
            job.line = "Reading the chapter index…"
            result = yt_check(vid)
            info = {"id": vid, "title": result["title"], "duration": result["duration"],
                    "chapters": result["chapters"], "chapters_source": result["chapters_source"]}
            write_atomic(self.folder / STATE / "youtube-info.json", json.dumps(info, ensure_ascii=False))
        chapters = info.get("chapters") or []
        if len(chapters) < 2:
            raise RuntimeError("This video has no chapter index")
        stem = safe_stem(info.get("title"), vid)
        full_name = f"{stem}.mp3" if kind == "mp3" else f"{stem} (video).mp4"
        full_dir = self.folder / "_full"
        src = full_dir / full_name
        phase = 0.0
        if not src.exists():
            if (self.folder / full_name).exists():  # ya descargado con el botón de descarga
                full_dir.mkdir(exist_ok=True)
                shutil.move(str(self.folder / full_name), str(src))
            else:
                self.fetch_media(job, vid, kind, full_dir, 0, 40)
                phase = 40.0
        total = duration_of(src)
        ranges = []
        for i, c in enumerate(chapters):
            end = chapters[i + 1]["start"] if i + 1 < len(chapters) else total
            if end > c["start"]:
                ranges.append((c["start"], end, c["title"]))
        width = max(2, len(str(len(ranges))))
        made = 0
        for i, (start, end, title) in enumerate(ranges, 1):
            name = f"{i:0{width}d} - {safe_stem(title, f'chapter {i}')[:80].rstrip(' .')}"
            out = self.folder / (f"{name}.mp3" if kind == "mp3" else f"{name} (video).mp4")
            job.line = f"Splitting {i}/{len(ranges)}: {out.stem}"
            job.percent = phase + (100 - phase) * (i - 1) / len(ranges)
            if out.exists():
                made += 1
                continue
            tmp = out.with_name("." + out.name + ".tmp")
            cmd = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                   "-ss", str(start), "-i", str(src), "-t", str(end - start)]
            if kind == "mp3":
                cmd += ["-vn", "-c", "copy", "-id3v2_version", "3", "-metadata", f"title={title}",
                        "-metadata", f"track={i}/{len(ranges)}", "-f", "mp3"]
            else:
                cmd += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p",
                        "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart", "-f", "mp4"]
            job.check()
            try:
                code, _, err = job.run(cmd + [str(tmp)])
            except JobCancelled:
                tmp.unlink(missing_ok=True)
                raise
            if code != 0 or not tmp.exists():
                tmp.unlink(missing_ok=True)
                raise RuntimeError((err.strip().splitlines() or ["ffmpeg failed"])[-1])
            os.replace(tmp, out)
            made += 1
        job.percent = 100
        job.line = f"OK: {made} files"
        return 0

    def task_index(self, job, stems):
        """Vuelve a leer el título de cada pista (con los segundos actuales) y reescribe el índice."""
        job.total = len(stems)
        for i, stem in enumerate(stems, 1):
            job.check()
            job.line = f"Titles {i}/{job.total}: {stem}"
            try:
                text = self.tr.transcribe_intro(source_media(self.folder, stem), self.seconds)
            except Exception as exc:
                job.log.append(f"{stem}: {exc}")
                text = ""
            if text:
                write_atomic(self.folder / f"{stem}.title.txt", text + "\n")
            job.done = i
        (self.folder / STATE / "manual-index").unlink(missing_ok=True)
        write_index_file(self.folder, self.final)
        job.line = "OK"

    def task_chapters(self, job, stems):
        job.total = len(stems)
        changed, missing = 0, []
        for i, stem in enumerate(stems, 1):
            job.check()
            job.line = f"Detecting/correcting chapters {i}/{job.total}: {stem}"
            path = self.folder / f"{stem}.txt"
            _, chapters = parse_chapter_text(path.read_text(encoding="utf-8-sig")) if path.exists() else ("absolute", [])
            cached = load_track_subs(self.folder, stem)
            if cached is None:
                if not self.tr.backend:
                    raise ValueError(f"Whisper is required to transcribe {stem}")
                def report(fraction):
                    job.check()
                    job.percent = min(99.9, (i - 1 + min(1.0, max(0.0, float(fraction)))) / job.total * 100)
                segments, lang = self.tr.transcribe_segments(source_media(self.folder, stem), progress=report)
                cached = {"lang": lang, "model": self.tr.model, "segments": segments}
                write_atomic(track_subs_path(self.folder, stem), json.dumps(cached, ensure_ascii=False))
            duration = duration_of(source_media(self.folder, stem))
            aligned, missed = align_chapters(chapters, cached["segments"], duration=duration,
                                            nominal_duration=chapter_nominal_duration(path))
            missing.extend(f"{stem}: {title}" for title in missed)
            if aligned and aligned != chapters:
                if duration and aligned[-1][0] >= duration:
                    raise ValueError(f"Chapter match outside the audio duration: {stem}; index unchanged")
                save_chapters(path, aligned)
                write_atomic(self.folder / STATE / "chapters-dirty", "Rebuild to update chapter covers.\n")
                changed += 1
            elif not aligned:
                missing.append(f"{stem}: no chapter headings found")
            job.done = i
            job.percent = i * 100 / job.total
        job.log.extend(f"Not matched (estimated time; not a confirmed match): {name}" for name in missing)
        write_index_file(self.folder, self.final)
        compose_srt(self.folder, self.final)
        job.line = f"Updated {changed} chapter index(es); {len(missing)} unmatched. Rebuild to update chapter covers."

    def task_chapter(self, job, data):
        path, chapters, index, start, end = chapter_record(self, data)
        action, media = data["action"], source_media(self.folder, data["name"])
        job.total, job.done = 1, 0
        job.line = f"Chapter: {chapters[index][1]}"
        if action == "retitle":
            title = self.tr.transcribe_intro(media, min(self.seconds, end - start), start=start)
            if not title:
                raise ValueError("No chapter title was recognized; index unchanged")
            chapter_record(self, data)
            chapters[index] = (start, clean_title(title, 150))
            save_chapter_titles(self, path, chapters)
        else:
            cache_path = safe_editor_path(self.folder, f"{STATE}/subs/{data['name']}.json")
            safe_editor_path(self.folder, srt_name(self.final))
            cache_revision = file_revision(cache_path)
            cached = load_track_subs(self.folder, data["name"])
            def report(fraction):
                job.check()
                job.percent = min(99.9, max(0, fraction) * 100)
                job.line = f"Whisper chapter: {chapters[index][1]} · {round(fraction * 100)}%"
            segments, language = self.tr.transcribe_segments(media, progress=report, start=start, duration=end - start)
            chapter_record(self, data)
            if file_revision(cache_path) != cache_revision:
                raise EditorError(409, "Subtitles changed during transcription; reopen the chapter")
            updated = dict(cached or {"lang": language, "model": self.tr.model})
            updated["segments"] = merge_chapter_subtitles((cached or {}).get("segments", []), segments, start, end)
            backup_editor_file(self.folder, cache_path)
            write_atomic(cache_path, json.dumps(updated, ensure_ascii=False))
            compose_srt(self.folder, self.final)
        job.done, job.percent, job.line = 1, 99.9, "OK"

    def task_subs(self, job, stems, force):
        todo = [s for s in stems if force or not track_subs_path(self.folder, s).exists()]
        job.total = len(todo)
        if not todo:
            compose_srt(self.folder, self.final)
            job.line = "No missing subtitles; use Regenerate to replace existing subtitles."
            return
        for i, stem in enumerate(todo, 1):
            job.check()
            media = source_media(self.folder, stem)
            seconds = duration_of(media)
            job.line = f"Whisper {i}/{job.total}: {stem}"
            job.unit_start = time.time()
            job.unit_expected = seconds / self.speed if self.speed and seconds else None
            def report(fraction):
                job.check()
                fraction = min(1.0, max(0.0, float(fraction)))
                job.percent = min(99.9, (i - 1 + fraction) / job.total * 100)
                job.line = (f"Whisper {i}/{job.total}: {stem}"
                            + (f" · {fmt_time(seconds * fraction)} / {fmt_time(seconds)}" if seconds else ""))

            report(0)
            self.tr.want_words = True
            try:
                segments, lang = self.tr.transcribe_segments(media, progress=report)
            finally:
                self.tr.want_words = False
            saved = {"lang": lang, "model": self.tr.model, "segments": segments}
            words = getattr(self.tr, "last_words", None)
            if words and len(words) == len(segments) and any(words):
                saved["words"] = words
            write_atomic(track_subs_path(self.folder, stem), json.dumps(saved, ensure_ascii=False))
            elapsed = time.time() - job.unit_start
            if elapsed > 0.2 and seconds:
                rate = seconds / elapsed
                self.speed = rate if not self.speed else 0.5 * self.speed + 0.5 * rate
            job.done = i
            job.percent = min(99.9, i / job.total * 100)
        compose_srt(self.folder, self.final)
        job.line = "OK"


def _translate_task(self, job, stems, lang, engine="argos"):
    """Traduce los subtítulos Whisper de cada pista conservando los mismos tiempos (1:1)."""
    todo = [(stem, load_track_subs(self.folder, stem)) for stem in stems]
    todo = [(stem, data) for stem, data in todo if data and data.get("segments")]
    if not todo:
        raise ValueError("Generate Whisper subtitles before translating them")
    job.total = len(todo)
    for i, (stem, data) in enumerate(todo, 1):
        job.check()
        src = data.get("lang") or ""
        if not src:
            raise ValueError(f"Unknown source language for {stem}")
        segments, texts = data["segments"], [seg[2] for seg in data["segments"]]
        job.line = f"Translating {i}/{job.total}: {stem} ({src} -> {lang})"
        out = []
        for k in range(0, len(texts), 25):
            job.check()
            chunk = texts[k:k + 25]
            if src == lang:
                out.extend(chunk)
            elif engine == "argos":
                out.extend(self.translate_fn(chunk, src, lang))
            else:
                out.extend(self.llm_translate_fn(chunk, src, lang, TRANSLATE_ENGINES[engine], job))
            job.percent = ((i - 1) + min(1, (k + 25) / len(texts))) * 100 / job.total
        job.check()
        if len(out) != len(texts):
            raise ValueError("Translator returned a different number of subtitles")
        translated = [[seg[0], seg[1], (text or "").strip() or seg[2]] for seg, text in zip(segments, out)]
        target = tr_subs_path(self.folder, stem, lang)
        target.parent.mkdir(parents=True, exist_ok=True)
        write_atomic(target, json.dumps({"lang": lang, "source_lang": src, "engine": engine, "segments": translated}, ensure_ascii=False))
        job.done = i
    compose_srt(self.folder, self.final, lang)
    job.line = "OK"


App.task_translate = _translate_task


def _enrich_pdf_task(self, job):
    opts = load_pdf_opts(self.folder)
    if not opts["file"]:
        raise ValueError("Choose a PDF first")
    yt_id = yt_id_from(load_yt_url(self.folder) or "") or ""
    plan = enrich_plan(self.folder, self.final, yt_id)
    if not plan:
        raise ValueError("No tracks or link files start with a page number")
    out = enriched_pdf_path(self.folder, opts["file"])

    def report(fraction, line):
        job.percent = min(99.9, fraction * 100)
        job.line = line
    stats = write_enriched_pdf(self.folder / opts["file"], plan, out, job.check, report)
    job.percent = 100
    note = f"; no such page: {stats['skipped']}" if stats["skipped"] else ""
    job.line = f"OK: {out.name} ({stats['links']} links on {stats['pages']} pages, " \
               f"{'YouTube' if yt_id else 'local'} links{note})"


App.task_enrich_pdf = _enrich_pdf_task


def _burn_task(self, job, lang):
    def report(fraction, line):
        job.percent = min(99.9, fraction * 100)
        job.line = line
    def report_checked(fraction, line):
        job.check()
        report(fraction, line)
    name = burn_karaoke(self.folder, self.final, lang or None, report_checked, job.spawn)
    job.percent = 100
    job.line = f"OK: {name}"


App.task_burn = _burn_task


def karaoke_files(folder, final_name):
    """Archivos karaoke existentes: ASS para reproductores y vídeos con el karaoke incrustado."""
    stem = Path(final_name).stem
    ass = sorted(p.name for p in folder.iterdir() if p.name.startswith(stem) and p.name.endswith(".karaoke.ass"))
    burned = sorted(p.name for p in folder.iterdir() if p.name.startswith(stem) and p.name.endswith(KARAOKE_SUFFIX))
    return {"ass": ass, "burned": burned}


def progress_state(folder):
    """Estado del script (progress.json) + últimas líneas del log, validando que siga vivo."""
    data = load_json(folder / STATE / "progress.json") or {}
    running = bool(data.get("running"))
    pid = data.get("pid")
    if running and pid:
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            running, data["error"] = False, data.get("error") or "The build process stopped unexpectedly."
        except (PermissionError, ValueError):
            pass
    data["running"] = running
    try:
        lines = (folder / STATE / "progress.log").read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        lines = []
    data["log"] = lines[-14:]
    return data


PROGRESS_PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Preparing…</title>
<style>
:root { --bg:#f6f7f9; --panel:#fff; --text:#1d2330; --muted:#697386; --line:#dfe3ea; --accent:#2563eb; --bad:#dc2626; }
@media (prefers-color-scheme: dark) { :root { --bg:#12151b; --panel:#1b2029; --text:#e6e9ef; --muted:#9099aa; --line:#2c3340; --accent:#5b8def; --bad:#f87171; } }
* { box-sizing:border-box; }
body { margin:0; min-height:100vh; display:grid; place-items:center; background:var(--bg); color:var(--text); font:15px/1.5 system-ui,-apple-system,Segoe UI,sans-serif; }
main { width:min(720px, 92vw); background:var(--panel); border:1px solid var(--line); border-radius:12px; padding:24px; }
h1 { font-size:20px; margin:0 0 4px; } .muted { color:var(--muted); font-size:13px; }
.bar { height:14px; border-radius:7px; background:var(--line); overflow:hidden; margin:18px 0 8px; }
.fill { height:100%; width:0; background:var(--accent); transition:width .5s ease; }
.row { display:flex; justify-content:space-between; gap:12px; align-items:baseline; }
#phase { font-weight:600; } #pct { font-variant-numeric:tabular-nums; font-weight:600; }
pre { margin:16px 0 0; padding:10px 12px; background:var(--bg); border:1px solid var(--line); border-radius:8px; font:12px/1.5 ui-monospace,Menlo,monospace; max-height:230px; overflow:auto; white-space:pre-wrap; overflow-wrap:anywhere; }
.err { color:var(--bad); font-weight:600; margin-top:12px; } a { color:var(--accent); }
</style></head><body><main>
<h1 id="title">Preparing your videos…</h1>
<div class="muted">This page opens the editor automatically when everything is ready.</div>
<div class="bar"><div class="fill" id="fill"></div></div>
<div class="row"><span id="phase">Starting…</span><span id="pct">0%</span></div>
<div class="muted" id="detail"></div>
<div class="err" id="err" hidden></div>
<pre id="log"></pre>
</main>
<script>
const $ = s => document.querySelector(s);
async function tick() {
  let d;
  try { d = await (await fetch('/api/progress', { cache: 'no-store' })).json(); } catch (e) { setTimeout(tick, 1500); return; }
  const pct = Math.max(0, Math.min(100, Number(d.percent) || 0));
  $('#fill').style.width = pct + '%';
  $('#pct').textContent = Math.round(pct) + '%';
  $('#phase').textContent = d.phase || 'Starting…';
  $('#detail').textContent = d.detail || '';
  const log = $('#log'); const atEnd = log.scrollTop + log.clientHeight >= log.scrollHeight - 8;
  log.textContent = (d.log || []).join('\\n'); if (atEnd) log.scrollTop = log.scrollHeight;
  if (d.error) { $('#err').hidden = false; $('#err').innerHTML = ''; $('#err').append(document.createTextNode('Something went wrong: ' + d.error + ' '), Object.assign(document.createElement('a'), { href: '/?viewer=1', textContent: 'Open the editor anyway' })); }
  if (!d.running) { if (!d.error) { $('#phase').textContent = 'Done — opening the editor…'; setTimeout(() => location.replace('/'), 400); } return; }
  setTimeout(tick, 700);
}
tick();
</script></body></html>"""


def msg(handler, es, en):
    return en if handler.headers.get("X-Lang") == "en" else es


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    app = None

    def log_message(self, *args):
        pass

    # -- responses
    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _error(self, code, es, en=None):
        self._json({"error": msg(self, es, en or es)}, code)

    def _host_ok(self):
        return self.headers.get("Host", "").rsplit(":", 1)[0] in ("127.0.0.1", "localhost", "[::1]")

    def _send_file(self, target, head=False):
        size = target.stat().st_size
        start, end, code = 0, size - 1, 200
        rng = self.headers.get("Range")
        if rng:
            m = re.match(r"bytes=(\d*)-(\d*)$", rng.strip())
            if m and (m.group(1) or m.group(2)):
                a, b = m.groups()
                if not a:
                    start = max(0, size - int(b))
                else:
                    start = int(a)
                    end = min(int(b), size - 1) if b else size - 1
                if start > end or start >= size:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                code = 206
        ctype = mimetypes.guess_type(str(target))[0] or "application/octet-stream"
        if target.suffix == ".srt":
            ctype = "application/x-subrip"
        elif target.suffix == ".ass":
            ctype = "text/plain"
        self.send_response(code)
        self.send_header("Content-Type", ctype + ("; charset=utf-8" if ctype.startswith("text/") or ctype.endswith(("javascript", "x-subrip")) else ""))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Cache-Control", "no-cache")
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if head:
            return
        try:
            with open(target, "rb") as fh:
                fh.seek(start)
                left = end - start + 1
                while left > 0:
                    chunk = fh.read(min(65536, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    # -- routing
    def do_HEAD(self):
        self._serve(head=True)

    def do_GET(self):
        self._serve()

    def _serve(self, head=False):
        if not self._host_ok():
            return self._error(403, "host no permitido", "host not allowed")
        app = self.app
        path = unquote(urlparse(self.path).path)
        if path == "/api/state":
            return self._json(app.state())
        if path == "/api/status":
            return self._json({"whisper": app.whisper_status(), "job": app.job.snapshot()})
        if path == "/api/job":
            return self._json(app.job.snapshot())
        if path == "/api/progress":
            return self._json(progress_state(app.folder))
        if path in ("/", "/index.html") and "viewer=1" not in urlparse(self.path).query \
                and progress_state(app.folder)["running"]:
            body = PROGRESS_PAGE.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            if not head:
                self.wfile.write(body)
            return
        if path == "/api/whisper-subs":
            tracks = {}
            lang = (parse_qs(urlparse(self.path).query).get("lang") or [""])[0]
            if lang and lang not in TRANSLATE_LANGS:
                return self._error(400, "idioma no válido", "invalid language")
            for stem in effective_order(app.folder):
                data = load_json(tr_subs_path(app.folder, stem, lang)) if lang else load_track_subs(app.folder, stem)
                if data:
                    tracks[stem] = data
            return self._json({"tracks": tracks})
        if path == "/api/subtitles":
            q = parse_qs(urlparse(self.path).query)
            vid, lang = (q.get("id") or [""])[0], (q.get("lang") or [""])[0]
            target = app.folder / f"yt-{vid}.{lang}.vtt"
            if not SUB_FILE.fullmatch(target.name) or not target.is_file():
                return self._error(404, "subtítulo no encontrado", "subtitle not found")
            return self._json({"id": vid, "lang": lang,
                               "cues": parse_vtt(target.read_text(encoding="utf-8", errors="replace"))})
        if path == "/api/projects":
            return self._json({"root": app.root.name, "current": app.project_id,
                               "projects": list_projects(app.root)})
        rel = path.lstrip("/") or "index.html"
        root = (app.root if rel == "index.html" else app.folder).resolve()  # el visor es el mismo para todos los proyectos
        target = (root / rel).resolve()
        allowed_state = rel == f"{STATE}/playlist.js" or rel.startswith(f"{STATE}/video/")
        hidden = any(part.startswith(".") for part in Path(rel).parts if part != STATE) \
            or (rel.startswith(STATE) and not allowed_state)
        if root not in target.parents or hidden or not target.is_file():
            return self._error(404, "no encontrado", "not found")
        self._send_file(target, head)

    def do_POST(self):
        try:
            self._post()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # nunca cortar la conexión: el visor muestra el motivo
            try:
                self._error(500, f"error interno: {exc}", f"internal error: {exc}")
            except OSError:
                pass

    def _upload(self):
        """Recibe un MP3/MP4/MOV en bruto (cuerpo de la petición) y lo guarda en la carpeta del proyecto."""
        app = self.app
        raw = (parse_qs(urlparse(self.path).query).get("name") or [""])[0]
        name = Path(raw).name
        ext = Path(name).suffix.lower()
        if ext not in (".mp3",) + VIDEO_EXTS:
            return self._error(400, "solo se admiten archivos .mp3, .mp4 y .mov", "only .mp3, .mp4 and .mov files are accepted")
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return self._error(400, "archivo vacío", "empty file")
        stem = safe_stem(Path(name).stem, "file")
        # El MP4 que el script genera desde «x.mp3» se llama «x.mp4»: evitar que un archivo
        # subido choque con él (y viceversa).
        if ext in VIDEO_EXTS and (app.folder / f"{stem}.mp3").exists():
            stem += " (video)"
        if ext == ".mp3" and any((app.folder / f"{stem}{e}").exists() for e in VIDEO_EXTS):
            stem += " (audio)"
        def taken(st):
            names = VIDEO_EXTS if ext in VIDEO_EXTS else (ext,)  # x.mov y x.mp4 son la misma pista
            return any((app.folder / f"{st}{e}").exists() for e in names)
        target, n = app.folder / f"{stem}{ext}", 2
        while taken(target.stem):
            target = app.folder / f"{stem} ({n}){ext}"
            n += 1
        tmp = app.folder / f".{target.name}.part"
        left = length
        with open(tmp, "wb") as fh:
            while left > 0:
                chunk = self.rfile.read(min(1 << 20, left))
                if not chunk:
                    break
                fh.write(chunk)
                left -= len(chunk)
        if left > 0:
            tmp.unlink(missing_ok=True)
            return self._error(400, "subida incompleta", "incomplete upload")
        os.replace(tmp, target)
        return self._json({"ok": True, "file": target.name, "state": app.state()})

    def _post(self):
        if not self._host_ok() or self.headers.get("X-Requested-By") != "mp3cover":
            return self._error(403, "petición no permitida", "request not allowed")
        if urlparse(self.path).path == "/api/upload":
            return self._upload()
        try:
            length = int(self.headers.get("Content-Length") or 0)
            limit = EDITOR_LIMIT if urlparse(self.path).path.startswith("/api/editor/") else 1 << 20
            if length < 0 or length > limit:
                self.close_connection = True
                return self._error(413, "documento demasiado grande", "document too large")
            data = json.loads(self.rfile.read(length) or b"{}")
            if not isinstance(data, dict):
                raise ValueError("JSON object required")
        except ValueError:
            return self._error(400, "JSON no válido", "invalid JSON")
        app, folder = self.app, self.app.folder
        stems = set(effective_order(folder))
        path = urlparse(self.path).path
        if path == "/api/chapter/action":
            try:
                with app.job.lock:
                    ensure_editor_idle(app)
                    chapter_path, chapters, chapter_index, chapter_start, chapter_end = chapter_record(app, data)
                    action = data.get("action")
                    if action == "rename":
                        title = clean_title(str(data.get("title", "")), 150)
                        if not title:
                            raise ValueError("The chapter title cannot be empty")
                        chapters[chapter_index] = (chapter_start, title)
                        save_chapter_titles(app, chapter_path, chapters)
                    elif action not in ("subs", "retitle"):
                        raise ValueError("Unknown chapter action")
                    elif not app.tr.backend:
                        return self._error(503, "Whisper no está instalado", "Whisper is not installed")
                if action == "rename":
                    return self._json({"state": app.state(), "job": None})
                kind = "subs-chapter" if action == "subs" else "chapter-title"
                if not app.start(kind, lambda job: app.task_chapter(job, dict(data))):
                    return self._error(409, "ya hay una tarea en curso", "a task is already running")
                return self._json({"state": app.state(), "job": app.job.snapshot()})
            except EditorError as exc:
                return self._error(exc.status, str(exc))
            except (ValueError, KeyError, TypeError) as exc:
                return self._error(400, str(exc))
        if path in ("/api/editor/read", "/api/editor/save"):
            try:
                operation = read_editor_document if path.endswith("/read") else save_editor_document
                return self._json(operation(app, data))
            except EditorError as exc:
                return self._error(exc.status, str(exc))
            except (ValueError, KeyError, TypeError) as exc:
                return self._error(400, str(exc))
        if path == "/api/order":
            order = data.get("order")
            if not isinstance(order, list) or sorted(order) != sorted(stems):
                return self._error(400, "el orden debe contener exactamente las pistas existentes",
                                   "the order must contain exactly the existing tracks")
            write_order(folder, order)
            return self._json(app.state())
        if path == "/api/rename":
            name = data.get("name")
            if name not in stems:
                return self._error(404, "pista desconocida", "unknown track")
            title = clean_title(str(data.get("title", "")), 150)
            if not title:
                return self._error(400, "el título no puede estar vacío", "the title cannot be empty")
            write_atomic(folder / f"{name}.title.txt", title + "\n")
            write_index_file(folder, app.final)
            return self._json(app.state())
        if path == "/api/retitle":
            name = data.get("name")
            if name not in stems:
                return self._error(404, "pista desconocida", "unknown track")
            if not app.tr.backend:
                return self._error(503, "Whisper no está instalado", "Whisper is not installed")
            try:
                text = app.tr.transcribe_intro(source_media(folder, name), app.seconds)
            except Exception as exc:
                return self._error(500, f"Whisper falló: {exc}", f"Whisper failed: {exc}")
            if text:
                write_atomic(folder / f"{name}.title.txt", text + "\n")
                write_index_file(folder, app.final)
            return self._json(app.state())
        if path == "/api/model":
            model = str(data.get("model", "")).strip()
            if not model or len(model) > 100:
                return self._error(400, "modelo no válido", "invalid model")
            app.tr.set_model(model)
            app.speed = None
            threading.Thread(target=app.tr.warm, daemon=True).start()
            return self._json(app.state())
        if path == "/api/settings":
            if "seconds" in data:
                try:
                    seconds = float(data["seconds"])
                except (TypeError, ValueError):
                    return self._error(400, "segundos no válidos", "invalid seconds")
                if not 1 <= seconds <= 60:
                    return self._error(400, "los segundos deben estar entre 1 y 60",
                                       "seconds must be between 1 and 60")
                app.seconds = int(seconds) if seconds == int(seconds) else seconds
            if "youtube_url" in data:
                raw = str(data["youtube_url"]).strip()
                target = folder / STATE / "youtube-url.txt"
                if not raw:
                    if target.exists():
                        target.unlink()
                else:
                    vid = yt_id_from(raw)
                    if not vid:
                        return self._error(400, "URL de YouTube no válida", "invalid YouTube URL")
                    write_atomic(target, f"https://www.youtube.com/watch?v={vid}\n")
            if "index_filename" in data or "index_duration" in data or "index_title" in data:
                opts = load_index_opts(folder)
                if "index_title" in data:
                    opts["title"] = bool(data["index_title"])
                if "index_filename" in data:
                    opts["filename"] = bool(data["index_filename"])
                if "index_duration" in data:
                    opts["duration"] = bool(data["index_duration"])
                write_atomic(folder / STATE / "index-options.json", json.dumps(opts))
                write_index_file(folder, app.final)
            if any(k in data for k in ("pdf_file", "pdf_show", "pdf_offset")):
                _, error = update_pdf_opts(folder, data)
                if error:
                    return self._error(400, "opciones de PDF no válidas", error)
            if "cover_titles" in data:
                wanted = bool(data["cover_titles"])
                if load_cover_opts(folder)["titles"] != wanted:
                    write_atomic(folder / STATE / "cover-options.json", json.dumps({"titles": wanted}))
                    write_atomic(folder / STATE / "chapters-dirty", "Rebuild to update covers.\n")
            if "lang" in data:
                if data["lang"] not in LANGUAGES:
                    return self._error(400, "idioma no válido", "invalid language")
                app.lang = data["lang"]
                app.tr.language = None if app.lang == "auto" else app.lang
            return self._json(app.state())
        if path == "/api/index/chapters":
            targets = effective_order(folder)
            if not targets:
                return self._error(400, "no hay pistas", "no tracks available")
            if not app.tr.backend and any(load_track_subs(folder, s) is None for s in targets):
                return self._error(503, "se necesita Whisper para las pistas sin transcripción", "Whisper is required for tracks without a transcript")
            if not app.start("chapters", lambda job: app.task_chapters(job, targets)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json({"state": app.state(), "job": app.job.snapshot()})
        if path == "/api/index/regenerate":
            if "seconds" in data:
                try:
                    seconds = float(data["seconds"])
                except (TypeError, ValueError):
                    return self._error(400, "segundos no válidos", "invalid seconds")
                if not 1 <= seconds <= 60:
                    return self._error(400, "los segundos deben estar entre 1 y 60",
                                       "seconds must be between 1 and 60")
                app.seconds = int(seconds) if seconds == int(seconds) else seconds
            if not app.tr.backend:  # sin Whisper: solo se reescribe el índice con los títulos actuales
                with app.job.lock:
                    if app.job.running or progress_state(folder).get("running"):
                        return self._error(409, "hay una tarea en curso", "a task is already running")
                    (folder / STATE / "manual-index").unlink(missing_ok=True)
                    write_index_file(folder, app.final)
                return self._json({"state": app.state(), "job": None})
            targets = effective_order(folder)
            if not app.start("index", lambda job: app.task_index(job, targets)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json({"state": app.state(), "job": app.job.snapshot()})
        if path in ("/api/subs/track", "/api/subs/all"):
            if not app.tr.backend:
                return self._error(503, "Whisper no está instalado", "Whisper is not installed")
            if path == "/api/subs/track":
                name = data.get("name")
                if name not in stems:
                    return self._error(404, "pista desconocida", "unknown track")
                targets, force, kind = [name], True, "subs-track"
            else:
                targets, force, kind = effective_order(folder), bool(data.get("force")), "subs-all"
            if not app.start(kind, lambda job: app.task_subs(job, targets, force)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/subs/translate":
            lang = data.get("lang")
            if lang not in TRANSLATE_LANGS:
                return self._error(400, "idioma no válido", "invalid language")
            engine = data.get("engine") or "argos"
            if engine not in TRANSLATE_ENGINES:
                return self._error(400, "motor no válido", "invalid engine")
            targets = effective_order(folder)
            if not app.start("translate", lambda job: app.task_translate(job, targets, lang, engine)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/pdf/enrich":
            if not load_pdf_opts(folder)["file"]:
                return self._error(409, "elige antes un PDF", "choose a PDF first")
            if not app.start("pdf-enrich", app.task_enrich_pdf):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/karaoke/burn":
            lang = data.get("lang") or ""
            if lang and lang not in TRANSLATE_LANGS:
                return self._error(400, "idioma no válido", "invalid language")
            if not app.final or not (folder / app.final).is_file():
                return self._error(409, "no hay vídeo final", "there is no final video yet")
            if not app.start("burn", lambda job: app.task_burn(job, lang)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/yt/fetch":
            vid = yt_id_from(str(data.get("url", "")))
            kinds = [k for k in ("mp3", "mp4") if k in (data.get("kinds") or [])]
            if not vid or not kinds:
                return self._error(400, "petición no válida", "invalid request")
            try:
                import yt_dlp  # noqa: F401
            except ImportError:
                return self._error(503, "yt-dlp no está instalado (pip install yt-dlp en el entorno del script)",
                                   "yt-dlp is not installed (pip install yt-dlp in the script's environment)")
            if not shutil.which("ffmpeg"):
                return self._error(503, "ffmpeg no está instalado", "ffmpeg is not installed")
            process = bool(data.get("process"))
            if not app.start("fetch", lambda job: app.task_fetch(job, vid, kinds, process)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/yt/split":
            vid = yt_id_from(str(data.get("url", "")))
            kind = str(data.get("kind", ""))
            if not vid or kind not in ("mp3", "mp4"):
                return self._error(400, "petición no válida", "invalid request")
            try:
                import yt_dlp  # noqa: F401
            except ImportError:
                return self._error(503, "yt-dlp no está instalado (pip install yt-dlp en el entorno del script)",
                                   "yt-dlp is not installed (pip install yt-dlp in the script's environment)")
            if not shutil.which("ffmpeg"):
                return self._error(503, "ffmpeg no está instalado", "ffmpeg is not installed")
            if not app.start("split", lambda job: app.task_split(job, vid, kind)):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/yt/mp4":
            vid = yt_id_from(str(data.get("url", "")))
            if not vid:
                return self._error(400, "URL de YouTube no válida", "invalid YouTube URL")
            try:
                import yt_dlp  # noqa: F401
            except ImportError:
                return self._error(503, "yt-dlp no está instalado (pip install yt-dlp en el entorno del script)",
                                   "yt-dlp is not installed (pip install yt-dlp in the script's environment)")
            if not shutil.which("ffmpeg"):
                return self._error(503, "ffmpeg no está instalado", "ffmpeg is not installed")
            if not app.start("download-mp4", lambda job: app.task_download(job, vid, "mp4")):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path == "/api/yt/mp3":
            vid = yt_id_from(str(data.get("url", "")))
            if not vid:
                return self._error(400, "URL de YouTube no válida", "invalid YouTube URL")
            try:
                import yt_dlp  # noqa: F401
            except ImportError:
                return self._error(503, "yt-dlp no está instalado (pip install yt-dlp en el entorno del script)",
                                   "yt-dlp is not installed (pip install yt-dlp in the script's environment)")
            if not shutil.which("ffmpeg"):
                return self._error(503, "ffmpeg no está instalado", "ffmpeg is not installed")
            if not app.start("download", lambda job: app.task_download(job, vid, "mp3")):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        if path in ("/api/yt/check", "/api/yt/download"):
            vid = yt_id_from(str(data.get("url", "")))
            if not vid:
                return self._error(400, "URL de YouTube no válida", "invalid YouTube URL")
            try:
                import yt_dlp  # noqa: F401
            except ImportError:
                return self._error(503, "yt-dlp no está instalado (pip install yt-dlp en el entorno del script)",
                                   "yt-dlp is not installed (pip install yt-dlp in the script's environment)")
            try:
                if path == "/api/yt/check":
                    result = yt_check(vid)
                    write_atomic(folder / STATE / "youtube-info.json", json.dumps(
                        {"id": vid, "title": result["title"], "duration": result["duration"],
                         "chapters": result["chapters"], "chapters_source": result["chapters_source"]},
                        ensure_ascii=False))
                    return self._json(result)
                lang = str(data.get("lang", ""))
                if not re.fullmatch(r"[\w-]{1,20}", lang):
                    return self._error(400, "idioma no válido", "invalid language")
                yt_download(folder, vid, lang)
                return self._json({"state": app.state()})
            except Exception as exc:  # yt-dlp raises many types; show the reason
                text = re.sub(r"\x1b\[[0-9;]*m", "", str(exc)).replace("ERROR: ", "")
                return self._error(502, text[:300] or "yt-dlp falló", text[:300] or "yt-dlp failed")
        if path in ("/api/project/new", "/api/project/switch"):
            if app.job.running:
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            if path == "/api/project/switch":
                try:
                    app.switch_project(str(data.get("project", "")))
                except ValueError:
                    return self._error(404, "proyecto desconocido", "unknown project")
                return self._json(app.state())
            wanted = str(data.get("name", "")).strip()
            vid = yt_id_from(str(data.get("url", "")))
            if not wanted and vid:  # sin nombre: el título del vídeo
                try:
                    import yt_dlp
                    with yt_dlp.YoutubeDL(dict(quiet=True, no_warnings=True, skip_download=True,
                                               noplaylist=True)) as ydl:
                        wanted = ydl.extract_info(f"https://www.youtube.com/watch?v={vid}", download=False).get("title", "")
                except Exception:
                    wanted = f"YouTube {vid}"
            base = safe_stem(wanted, "New project")
            name, n = base, 2
            while (app.root / name).exists():
                name = f"{base} {n}"
                n += 1
            (app.root / name).mkdir()
            app.switch_project(name)
            return self._json(app.state())
        if path == "/api/job/cancel":
            return self._json({"ok": app.job.cancel(), "job": app.job.snapshot()})
        if path == "/api/clean":
            return self._clean()
        if path == "/api/reveal":
            return self._reveal(str(data.get("what", "final")))
        if path == "/api/rebuild":
            if not app.start("rebuild", app.task_rebuild):
                return self._error(409, "ya hay un proceso en curso", "a task is already running")
            return self._json(app.job.snapshot())
        self._error(404, "no encontrado", "not found")


def _clean(self):
    """Borra los MP4 temporales (los generados desde cada MP3 y las copias
    recodificadas de vídeos externos) y deja solo el vídeo final. Nunca toca los
    MP3 ni los MP4 originales."""
    app, folder = self.app, self.app.folder
    if app.job.running:
        return self._error(409, "ya hay un proceso en curso", "a task is already running")
    state = app.state()
    final = folder / app.final
    built = load_json(folder / STATE / "built.json") or {}
    if not final.exists() or state["dirty"] or abs(duration_of(final) - built.get("total", -99)) > 2:
        return self._error(409, "reconstruye el vídeo final antes de limpiar (el final no está al día)",
                           "rebuild the final video before cleaning (the final video is not up to date)")
    removed = 0
    order = effective_order(folder)
    for stem in order:
        if not is_video(folder, stem) and (folder / f"{stem}.mp4").exists():
            (folder / f"{stem}.mp4").unlink()
            removed += 1
    shutil.rmtree(folder / STATE / "video", ignore_errors=True)
    write_atomic(folder / STATE / "cleaned", "\n".join(order) + "\n")
    result = app.state()
    result["removed"] = removed
    return self._json(result)


def _reveal(self, what):
    """Muestra el archivo en el gestor de archivos para arrastrarlo a YouTube
    (un navegador no puede rellenar el selector de archivos de otra web)."""
    app = self.app
    target = app.folder / (app.final if what == "final" else srt_name(app.final))
    if not target.exists():
        return self._error(404, "el archivo aún no existe", "the file does not exist yet")
    if sys.platform == "darwin":
        subprocess.Popen(["open", "-R", str(target)])
    else:
        subprocess.Popen(["xdg-open", str(app.folder)], stderr=subprocess.DEVNULL)
    return self._json({"ok": True, "file": target.name})


Handler._clean = _clean
Handler._reveal = _reveal


def listener_pids(port):
    """PIDs que escuchan en el puerto (lsof; si no existe, ss)."""
    try:
        out = subprocess.run(["lsof", "-ti", f"tcp:{port}", "-sTCP:LISTEN"],
                             capture_output=True, text=True).stdout
        return [int(x) for x in out.split()]
    except FileNotFoundError:
        pass
    try:
        out = subprocess.run(["ss", "-ltnpH", f"sport = :{port}"], capture_output=True, text=True).stdout
        return [int(x) for x in re.findall(r"pid=(\d+)", out)]
    except FileNotFoundError:
        return []


def free_port(port):
    """Cierra una instancia anterior de ESTA app que ocupe el puerto.
    Un proceso ajeno nunca se mata: devuelve False y se usa otro puerto."""
    pids = [p for p in listener_pids(port) if p != os.getpid()]
    if not pids:
        return False
    for pid in pids:
        cmd = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout
        if "mp3cover.py" not in cmd or " serve" not in cmd:
            print(f"El puerto {port} lo usa otro programa (PID {pid}); no se cierra.")
            return False
    for pid in pids:
        print(f"Cerrando la instancia anterior del visor (PID {pid}) en el puerto {port}...")
        os.kill(pid, signal.SIGTERM)
    for _ in range(30):
        if not listener_pids(port):
            return True
        time.sleep(0.1)
    for pid in listener_pids(port):
        os.kill(pid, signal.SIGKILL)
    time.sleep(0.3)
    return True


class QuietServer(ThreadingHTTPServer):
    """Los navegadores cierran conexiones keep-alive a mitad; no es un error."""
    daemon_threads = True
    request_queue_size = 128  # el valor por defecto (5) rechaza ráfagas de peticiones simultáneas

    def handle_error(self, request, client_address):
        if isinstance(sys.exc_info()[1], (ConnectionError, TimeoutError)):
            return
        super().handle_error(request, client_address)


def cmd_serve(args):
    global ROOT
    folder = Path(args.dir).resolve()
    ROOT = folder
    tr = Transcriber(args.model, args.lang)
    app = App(folder, args.final, args.script, tr, args.seconds)
    Handler.app = app
    server = None
    for port in range(args.port, args.port + 20):
        try:
            server = QuietServer(("127.0.0.1", port), Handler)
            break
        except OSError:
            if port == args.port and free_port(port):
                try:
                    server = QuietServer(("127.0.0.1", port), Handler)
                    break
                except OSError:
                    pass
            continue
    if server is None:
        sys.exit("No hay ningún puerto libre para el servidor.")
    url = f"http://localhost:{server.server_address[1]}/"
    if tr.backend:
        print(f"Whisper: {tr.backend}, modelo {tr.model} (se carga en segundo plano y queda en memoria)")
        tr.warm_started = True
        threading.Thread(target=tr.warm, daemon=True).start()
    else:
        print("Whisper aún no está instalado; se cargará en cuanto termine la instalación.")
    print(f"Visor: {url}  (Ctrl+C para salir)", flush=True)
    if args.open:
        import webbrowser
        threading.Timer(0.7, webbrowser.open, args=(url,)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print()


def main():
    global FINAL
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("chapters", help="Read timestamp indexes or convert confirmed Audible durations")
    p.add_argument("path"); p.add_argument("--inspect", action="store_true")
    p.add_argument("--convert-audible", action="store_true")
    p.set_defaults(fn=cmd_chapters)
    p = sub.add_parser("order"); p.add_argument("dir"); p.set_defaults(fn=cmd_order)
    p = sub.add_parser("links"); p.add_argument("--dir", default="."); p.set_defaults(fn=cmd_links)
    p = sub.add_parser("pdf-cover"); p.add_argument("stem"); p.add_argument("out"); p.set_defaults(fn=cmd_pdf_cover)
    p = sub.add_parser("pdf-stamp"); p.add_argument("stem"); p.set_defaults(fn=cmd_pdf_stamp)
    p = sub.add_parser("stamp"); p.add_argument("--extra", action="append", default=[])
    p.add_argument("paths", nargs="*"); p.set_defaults(fn=cmd_stamp)
    p = sub.add_parser("titles"); p.add_argument("--dir", default=".")
    p.add_argument("--model", default="small"); p.add_argument("--lang", default="")
    p.add_argument("--seconds", type=float, default=10); p.add_argument("stems", nargs="*")
    p.set_defaults(fn=cmd_titles)
    p = sub.add_parser("finalize"); p.add_argument("--dir", default=".")
    p.add_argument("--final", default=FINAL); p.set_defaults(fn=cmd_finalize)
    p = sub.add_parser("serve"); p.add_argument("--dir", default=".")
    p.add_argument("--final", default=FINAL); p.add_argument("--script", required=True)
    p.add_argument("--port", type=int, default=8765); p.add_argument("--model", default="small")
    p.add_argument("--lang", default=""); p.add_argument("--seconds", type=float, default=10)
    p.add_argument("--open", action="store_true"); p.set_defaults(fn=cmd_serve)

    args = ap.parse_args()
    if getattr(args, "final", None):
        FINAL = args.final
    args.fn(args)


if __name__ == "__main__":
    main()
PYEOF
}

emit_html() {
cat <<'HTMLEOF'
<!doctype html>
<html lang="es">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="generator" content="mp3cover-viewer:38">
<title>Visor de pistas</title>
<style>
:root { --bg:#f6f7f9; --panel:#fff; --text:#1d2330; --muted:#697386; --line:#dfe3ea; --accent:#2563eb; --accent-text:#fff; --now:#d3e2ff; --warn:#fff4d6; --warn-line:#e8c766; --code:#f1f3f7; --row-a:#ffffff; --row-b:#f1f2f5; --row-hover:#e7e9ee; --row-now:#fff1cc; --row-line:#d9dce3; }
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) { --bg:#12151b; --panel:#1b2029; --text:#e6e9ef; --muted:#9099aa; --line:#2c3340; --accent:#5b8def; --accent-text:#0b1020; --now:#2b4070; --warn:#3a3217; --warn-line:#7a6a2a; --code:#12151b; --row-a:#262a33; --row-b:#2e333e; --row-hover:#383e4b; --row-now:#4a4020; --row-line:#444b59; } }
:root[data-theme="dark"] { --bg:#12151b; --panel:#1b2029; --text:#e6e9ef; --muted:#9099aa; --line:#2c3340; --accent:#5b8def; --accent-text:#0b1020; --now:#2b4070; --warn:#3a3217; --warn-line:#7a6a2a; --code:#12151b; --row-a:#262a33; --row-b:#2e333e; --row-hover:#383e4b; --row-now:#4a4020; --row-line:#444b59; }
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--text); font:15px/1.45 system-ui,-apple-system,Segoe UI,sans-serif; }
header { display:flex; flex-wrap:wrap; gap:10px 20px; align-items:center; justify-content:space-between; padding:12px 16px; border-bottom:1px solid var(--line); background:var(--panel); }
h1 { font-size:18px; margin:0; }
.group { display:flex; flex-wrap:wrap; gap:8px 14px; align-items:center; }
main { display:grid; grid-template-columns:minmax(0,3fr) minmax(320px,2fr); gap:16px; padding:16px; max-width:1500px; margin:0 auto; }
@media (max-width:900px) { main { grid-template-columns:1fr; } }
.card { background:var(--panel); border:1px solid var(--line); border-radius:10px; padding:12px; }
.stage { position:relative; background:#000; border-radius:8px; overflow:hidden; aspect-ratio:16/9; }
.stage video, .stage iframe, .stage #ytp { position:absolute; inset:0; width:100%; height:100%; border:0; }
.tabs { display:flex; gap:6px; margin-bottom:10px; flex-wrap:wrap; align-items:center; }
button, select, input[type=text], input[type=url], input[type=number], input[type=search] { font:inherit; color:var(--text); background:var(--panel); border:1px solid var(--line); border-radius:7px; padding:5px 10px; }
button { cursor:pointer; }
button:hover:not(:disabled) { border-color:var(--accent); }
button:disabled { opacity:.45; cursor:default; }
button.primary, button.on { background:var(--accent); color:var(--accent-text); border-color:var(--accent); }
.seg { display:inline-flex; }
.seg[hidden] { display:none; }
.seg button { border-radius:0; }
.seg button:first-child { border-radius:7px 0 0 7px; }
.seg button:last-child { border-radius:0 7px 7px 0; border-left-width:0; }
.row { display:flex; gap:8px; align-items:center; flex-wrap:wrap; margin-top:10px; }
.row input[type=url], .row input[type=text], .row input[type=search] { flex:1; min-width:200px; }
#list li[hidden] { display:none; }
.cue[hidden] { display:none; }
.cue.hit { outline:2px solid var(--accent); outline-offset:-2px; }
mark { background:#fde68a; color:#1d2330; border-radius:3px; padding:0 1px; }
.cue.now mark { background:#fde68a; }
.nomatch { padding:10px 6px; }
.muted { color:var(--muted); font-size:13px; }
.badge { display:inline-block; padding:2px 10px; border-radius:999px; background:var(--now); color:var(--text); font-size:13px; border:1px solid var(--line); }
.banner { background:var(--warn); border:1px solid var(--warn-line); border-radius:8px; padding:8px 10px; margin-bottom:10px; display:flex; gap:10px; align-items:center; flex-wrap:wrap; }
.banner[hidden] { display:none; }
.bar { height:8px; border-radius:4px; background:var(--line); overflow:hidden; margin-top:6px; }
.bar .fill { height:100%; width:0; background:var(--accent); transition:width .4s ease; }
.bar.ind .fill { width:35%; animation:slide 1.2s ease-in-out infinite; }
@keyframes slide { 0% { margin-left:-35%; } 100% { margin-left:100%; } }
ol#list { position:relative; list-style:none; margin:0; padding:0; max-height:70vh; overflow:auto; border:1px solid var(--row-line); border-radius:12px; box-shadow:0 1px 3px rgba(0,0,0,.08); }
#list li { display:grid; grid-template-columns:18px 24px minmax(0,1fr) auto; gap:6px; align-items:center; padding:6px 4px; border-bottom:1px solid var(--line); border-radius:6px; }
#list > li { background:var(--row-a); border-bottom:1px solid var(--row-line); border-radius:0; transition:background .12s; }
#list > li:nth-child(even) { background:var(--row-b); }
#list > li:hover { background:var(--row-hover); }
#list > li:last-child { border-bottom:0; }
#list li.now, #list > li.now:hover { background:var(--row-now); box-shadow:inset 5px 0 0 var(--accent); }
#list li.now .num { color:var(--accent-text); background:var(--accent); font-weight:700; }
#list li.now .num::before { content:"▶"; font-size:8px; margin-right:2px; }
#list li.dragging { opacity:.4; }
.handle { cursor:grab; color:var(--muted); user-select:none; text-align:center; }
.num { color:var(--muted); text-align:center; font-variant-numeric:tabular-nums; font-weight:600; font-size:12px; background:var(--row-line); border-radius:999px; padding:1px 0; min-width:24px; }
.tt { min-width:0; cursor:pointer; }
.tt b { display:block; font-weight:600; overflow-wrap:anywhere; }
.tt small { display:block; color:var(--muted); overflow-wrap:anywhere; }
.chapter-list { grid-column:3 / -1; display:grid; gap:0; margin:4px 0 2px; padding:2px 10px; border:1px solid var(--row-line); border-radius:8px; background:rgba(127,127,127,.08); min-width:0; }
.chapter-link { display:grid; grid-template-columns:5.5em minmax(0,1fr); gap:8px; align-items:baseline; text-decoration:none; font-size:.85rem; }
.chapter-link:hover .chapter-title { text-decoration:underline; }
.chapter-title { overflow-wrap:anywhere; }
.chapter-time { white-space:nowrap; font-variant-numeric:tabular-nums; color:var(--muted); }
.export-link[aria-disabled="true"] { opacity:.5; pointer-events:none; }
.tag { display:inline-block; font-size:10px; font-weight:700; letter-spacing:.04em; padding:0 6px; border-radius:4px; background:var(--accent); color:var(--accent-text); margin-right:4px; vertical-align:middle; }
.time { font-variant-numeric:tabular-nums; color:var(--accent); cursor:pointer; }
.acts { display:flex; gap:4px; flex-wrap:wrap; }
#list > li > .acts { grid-column:4; grid-row:1; align-self:start; flex-wrap:nowrap; }
#list > li { padding:12px 10px; row-gap:6px; }
#list button { font-size:14px; line-height:1; min-width:30px; min-height:28px; }
.chapter-row { display:grid; grid-template-columns:minmax(0,1fr) auto; gap:8px; align-items:center; padding:5px 0; border-bottom:1px dashed var(--row-line); min-width:0; }
.chapter-row:last-child { border-bottom:0; }
.chapter-acts { flex-wrap:nowrap; }
.acts button { padding:2px 7px; }
.acts button.icon { padding:2px 6px; }
.acts button.has { border-color:#22c55e; }
button.task-running::before { content:""; display:inline-block; width:.8em; height:.8em; margin-right:6px; border:2px solid currentColor; border-right-color:transparent; border-radius:50%; vertical-align:-.08em; animation:task-spin .75s linear infinite; }
@keyframes task-spin { to { transform:rotate(360deg); } }
@media (prefers-reduced-motion:reduce) { button.task-running::before { animation-duration:2s; } }
.edit { width:100%; }
textarea { width:100%; min-height:130px; font:13px/1.4 ui-monospace,Menlo,monospace; color:var(--text); background:var(--code); border:1px solid var(--line); border-radius:8px; padding:8px; resize:vertical; }
h2 { font-size:14px; margin:0 0 8px; text-transform:uppercase; letter-spacing:.04em; color:var(--muted); }
.stack > * + * { margin-top:16px; }
.dot { width:10px; height:10px; border-radius:50%; display:inline-block; background:#9aa3b2; vertical-align:middle; margin-right:4px; }
.dot.ok { background:#22c55e; }
.dot.bad { background:#ef4444; }
.dot.busy { background:#f59e0b; animation:blink 1s ease-in-out infinite; }
@keyframes blink { 50% { opacity:.15; } }
.transcript { position:relative; max-height:260px; overflow:auto; border:1px solid var(--line); border-radius:8px; background:var(--code); padding:4px; margin-top:10px; }
.transcript[hidden] { display:none; }
.cue { display:flex; gap:8px; padding:2px 6px; border-radius:5px; }
.cue.now { background:var(--accent); color:var(--accent-text); }
.cue.now .ts { color:inherit; font-weight:700; }
.nowcue { min-height:3.2em; margin-top:10px; padding:8px 12px; border-radius:8px; border-left:5px solid var(--accent); background:var(--now); color:var(--text); font-size:18px; line-height:1.4; user-select:text; -webkit-user-select:text; overflow-wrap:anywhere; }
.nowcue[hidden] { display:none; }
#pdfFile { min-width:260px; max-width:100%; }
.stepper { display:inline-flex; gap:4px; align-items:center; }
.stepper input { width:5.5em; text-align:center; }
.pdf-bar { display:flex; gap:10px; align-items:center; justify-content:center; margin:10px 0 6px; }
.pdf-wrap { max-height:78vh; overflow:auto; border:1px solid var(--line); border-radius:8px; background:#fff; }
#pdfCanvas { display:block; width:100%; height:auto; }
.karaoke { position:absolute; left:50%; top:50%; transform:translate(-50%,-50%); width:max-content; max-width:88%; z-index:2; pointer-events:none; text-align:center; font-size:clamp(16px,3.2vw,34px); font-weight:700; line-height:1.35; color:#fff; background:rgba(0,0,0,.78); padding:.45em .9em; border-radius:.5em; text-shadow:0 1px 3px #000; }
.karaoke[hidden] { display:none; }
.karaoke span { opacity:.65; transition:opacity .12s, color .12s; }
.karaoke span.done { opacity:1; }
.karaoke span.cur { opacity:1; color:#ffd400; }
dialog#fileEditor { width:min(1000px,94vw); max-height:94vh; border:1px solid var(--line); border-radius:12px; background:var(--panel); color:var(--text); padding:18px; }
#fileEditor::backdrop { background:rgba(0,0,0,.5); }
#editorText { display:block; width:100%; height:55vh; resize:vertical; background:var(--code); color:var(--text); border:1px solid var(--line); border-radius:6px; padding:10px; font:14px/1.5 ui-monospace,monospace; white-space:pre; }
#editorError { min-height:1.5em; color:#dc2626; margin-top:8px; }
dialog#newDlg { border:1px solid var(--line); border-radius:12px; background:var(--panel); color:var(--text); padding:20px; width:min(560px,92vw); }
dialog#newDlg::backdrop { background:rgba(0,0,0,.5); }
dialog#newDlg label.field { display:block; margin:10px 0 4px; }
dialog#newDlg input[type=text], dialog#newDlg input[type=url] { width:100%; }
.drop { border:2px dashed var(--line); border-radius:10px; padding:22px 12px; text-align:center; color:var(--muted); cursor:pointer; margin-top:8px; }
.drop:hover, .drop.over { border-color:var(--accent); background:var(--now); color:var(--text); }
ul.files { list-style:none; margin:8px 0 0; padding:0; max-height:140px; overflow:auto; }
ul.files li { display:flex; justify-content:space-between; gap:8px; padding:2px 6px; border-radius:6px; font-size:13px; }
ul.files li button { border:0; background:none; padding:0 6px; color:var(--muted); }
.jobwrap { max-width:1500px; margin:12px auto 0; padding:0 16px; }
.jobwrap .banner { margin-bottom:0; }
main.empty { grid-template-columns:1fr; max-width:900px; }
main.empty #indexCard, main.empty #uploadCard { display:none; }
main.empty #tracksCard > *:not(#chapters) { display:none; }
main.empty.nochapters #tracksCard { display:none; }
#chapters { margin-top:14px; border-top:1px solid var(--line); padding-top:10px; }
main.empty #chapters { margin-top:0; border-top:0; padding-top:0; }
#chList { list-style:none; margin:0; padding:0; max-height:50vh; overflow:auto; position:relative; }
#chList li { display:flex; gap:10px; padding:4px 6px; border-radius:6px; cursor:pointer; }
#chList li:hover { background:var(--code); }
#chList li.now { background:var(--now); box-shadow:inset 4px 0 0 var(--accent); font-weight:600; }
#chList .time { flex:none; min-width:3.2em; }
.welcome { border-color:var(--accent); }
.welcome p { margin:0 0 8px; }
.count { font-variant-numeric:tabular-nums; font-weight:600; }
.count.ok { color:#16a34a; }
.count.warn { color:#d97706; }
.count.over { color:#dc2626; }
.nowcue .cur { min-height:1.4em; }
.nowcue .ctx { font-size:13px; font-style:italic; color:var(--muted); min-height:1.2em; line-height:1.3; }
.cue.near { font-size:12px; font-style:italic; opacity:.8; }
button.icon { display:inline-flex; align-items:center; justify-content:center; width:38px; height:34px; padding:0; }
button.icon svg { width:20px; height:20px; fill:currentColor; }
button.icon.fwd svg { transform:scaleX(-1); }
.sep { width:1px; height:22px; background:var(--line); margin:0 4px; }
.clock { margin-left:auto; font-variant-numeric:tabular-nums; font-weight:600; }
.clock small { font-weight:400; color:var(--muted); }
a.btnlike { display:inline-block; font:inherit; color:var(--accent-text); background:var(--accent); border:1px solid var(--accent); border-radius:7px; padding:5px 10px; text-decoration:none; }
.cue .ts { flex:none; border:0; background:none; padding:0; color:var(--accent); font-variant-numeric:tabular-nums; cursor:pointer; }
.cue .tx { user-select:text; -webkit-user-select:text; cursor:text; overflow-wrap:anywhere; }
</style>
</head>
<body>
<header>
  <h1 id="title">Visor de pistas</h1>
  <div class="group">
    <label class="muted"><span data-i18n="project">Proyecto</span> <select id="project" disabled style="max-width:240px"></select></label>
    <span class="muted"><span class="dot" id="dot"></span><span id="dotText"></span></span>
    <label class="muted"><span data-i18n="model">Modelo Whisper</span> <select id="model" disabled></select></label>
    <label class="muted"><span data-i18n="audioLang">Idioma del audio</span> <select id="wlang" disabled></select></label>
    <label class="muted" data-i18n-title="secsTip" title=""><span data-i18n="secs">Segundos de lectura</span> <input type="number" id="secs" min="1" max="60" step="1" style="width:64px" disabled></label>
    <select id="uiLang" aria-label="Language"><option value="es">Español</option><option value="en">English</option></select>
    <button id="theme" data-i18n-title="themeTip" title=""></button>
  </div>
</header>
<div class="jobwrap">
    <div class="banner" id="job" hidden>
      <div style="flex:1;min-width:200px"><div id="jobLine"></div><div class="bar ind" id="bar" role="progressbar" aria-valuemin="0" aria-valuemax="100"><div class="fill" id="barFill"></div></div></div>
      <span class="muted" id="jobPct"></span>
      <button id="jobStop" data-i18n="jobStop" data-i18n-title="jobStopTip" hidden>Detener</button>
    </div>
</div>
<main>
  <section class="stack">
    <div class="card welcome" id="welcome" hidden>
      <h2 data-i18n="welcomeTitle">No hay MP3 ni MP4 en esta carpeta</h2>
      <p data-i18n="welcomeText">Pega la URL de un vídeo de YouTube para trabajar con él: reproductor, subtítulos y transcripción.</p>
      <div class="row" style="margin-top:0">
        <input type="url" id="welcomeUrl" data-i18n-ph="ytPh" placeholder="" aria-label="YouTube URL">
        <button id="welcomeGo" class="primary" data-i18n="welcomeOpen">Abrir</button>
      </div>
      <div class="drop" id="welcomeDrop" tabindex="0" data-i18n="dropHint">Arrastra aquí archivos MP3 o MP4, o haz clic para seleccionarlos</div>
      <input type="file" id="welcomeFiles" accept=".mp3,.mp4,.mov,audio/mpeg,video/mp4,video/quicktime" multiple hidden>
      <p class="muted" id="welcomeMsg" style="margin-top:8px"></p>
      <div id="welcomeFolders" hidden>
        <h3 data-i18n="foldersTitle" style="margin:12px 0 6px">Carpetas con MP3/MP4</h3>
        <ul id="folderList" style="list-style:none;margin:0;padding:0"></ul>
      </div>
    </div>
    <div class="card">
      <div class="tabs">
        <span class="seg" role="group">
          <button id="viewFull" class="on" data-i18n="viewFull" data-i18n-title="viewFullTip">Vídeo completo</button>
          <button id="viewTracks" data-i18n="viewTracks" data-i18n-title="viewTracksTip">Por pistas</button>
        </span>
        <span class="seg" role="group">
          <button id="tabLocal" class="on" data-i18n="tabLocal">Local</button>
          <button id="tabYt" hidden>YouTube</button>
        </span>
        <span class="badge" id="badge"></span>
      </div>
      <div class="stage">
        <video id="v" controls preload="metadata"></video>
        <div id="karaoke" class="karaoke" aria-live="off" hidden></div>
        <div id="ytWrap" hidden><div id="ytp"></div></div>
      </div>
      <div class="row transport">
        <button id="prevTrack" class="icon" disabled></button>
        <button id="playPause" class="icon" disabled></button>
        <button id="stop" class="icon"></button>
        <button id="nextTrack" class="icon" disabled></button>
        <span class="sep"></span>
        <button id="skipBack" class="icon"></button>
        <select id="skip" aria-label="Skip"><option value="3">3 s</option><option value="5">5 s</option><option value="10">10 s</option><option value="15">15 s</option></select>
        <button id="skipFwd" class="icon fwd"></button>
        <span class="sep"></span>
        <select id="speed" aria-label="Playback speed" data-i18n-title="speedTip" title="">
          <option value="0.25">0.25×</option><option value="0.5">0.5×</option><option value="0.75">0.75×</option>
          <option value="1" selected>1×</option><option value="1.25">1.25×</option><option value="1.5">1.5×</option>
          <option value="1.75">1.75×</option><option value="2">2×</option>
        </select>
        <span class="clock" id="clock">0:00 / 0:00</span>
      </div>
      <div class="row">
        <input type="url" id="ytUrl" data-i18n-ph="ytPh" placeholder="" aria-label="YouTube URL">
        <button id="ytSave" class="primary" data-i18n="save">Guardar</button>
        <button id="ytClear" data-i18n="remove">Quitar</button>
        <button id="ytMp3" data-i18n="ytMp3" data-i18n-title="ytMp3Tip" disabled>Descargar como MP3</button>
        <button id="ytMp4" data-i18n="ytMp4" data-i18n-title="ytMp4Tip" disabled>Descargar como MP4</button>
      </div>
      <div class="row" id="subRow" hidden>
        <span class="muted" data-i18n="ytSubs">Subtítulos de YouTube:</span>
        <select id="subLang" aria-label="Subtitle language"></select>
        <button id="subDetect" data-i18n="detect">Detectar</button>
        <button id="subDl" disabled data-i18n="download">Descargar</button>
        <span class="muted" id="subStatus"></span>
      </div>
      <p class="muted" id="ytHint" style="margin:6px 0 0" data-i18n="ytHint"></p>
    </div>
    <div class="card" id="pdfCard" hidden>
      <h2 data-i18n="pdfTitle">PDF</h2>
      <div class="row" style="margin-top:0">
        <label class="inline"><span data-i18n="pdfFile">PDF files in this folder</span>
          <select id="pdfFile" size="3" aria-label="PDF file"></select></label>
        <label><input type="checkbox" id="pdfShow"> <span data-i18n="pdfShow">Show PDF pages while playing</span></label>
      </div>
      <div class="row" id="pdfControls" hidden>
        <label class="inline" data-i18n-title="pdfOffsetTip" title=""><span data-i18n="pdfOffset">Page offset (PDF page = media number + offset)</span>
          <span class="stepper"><button id="pdfOffsetMinus" aria-label="-1">-</button><input type="number" id="pdfOffset" value="0" step="1" min="-9999" max="9999" aria-label="Page offset"><button id="pdfOffsetPlus" aria-label="+1">+</button></span></label>
        <button id="pdfSyncHere" data-i18n="pdfSyncHere" data-i18n-title="pdfSyncTip" title="">Use viewed page for this track</button>
      </div>
      <div class="row" id="pdfEnrichRow" hidden>
        <button id="pdfEnrich" data-i18n="pdfEnrich" data-i18n-title="pdfEnrichTip" title="">Generate PDF with links</button>
        <span class="muted" id="pdfEnrichInfo"></span>
      </div>
      <p class="muted" id="pdfEnrichedLinks"></p>
      <div id="pdfStage" hidden>
        <div class="pdf-bar"><button id="pdfPrev" class="icon" aria-label="Previous page">&#8249;</button><span id="pdfInfo" class="muted"></span><button id="pdfNext" class="icon" aria-label="Next page">&#8250;</button></div>
        <div class="pdf-wrap"><canvas id="pdfCanvas"></canvas></div>
      </div>
    </div>
    <div class="card">
      <h2 data-i18n="subsTitle">Subtítulos</h2>
      <div class="row" style="margin-top:0">
        <label><input type="checkbox" id="subShow" checked> <span data-i18n="subShow">Mostrar</span></label>
        <label data-i18n-title="subCtxTip" title=""><input type="checkbox" id="subCtx" checked> <span data-i18n="subCtx">Anterior/siguiente en cursiva</span></label>
        <select id="subSource" aria-label="Source"><option value="whisper">Whisper</option><option value="yt">YouTube</option></select>
        <button id="genAll" data-i18n="genAll" data-i18n-title="genAllTip">Generar pendientes</button>
        <button id="regenSubs" data-i18n="regenSubs">Regenerar subtítulos</button>
        <button id="editSubs" data-i18n="editSubs">Editar subtítulos</button>
        <a id="srtLink" href="#" download hidden class="muted"></a>
        <span id="trSrtLinks" class="muted"></span>
        <a id="exportTxt" href="#" data-i18n="exportTxt" class="muted export-link" aria-disabled="true" tabindex="-1">Descargar texto</a>
        <a id="exportMd" href="#" data-i18n="exportMd" class="muted export-link" aria-disabled="true" tabindex="-1">Descargar Markdown</a>
      </div>
      <div class="row" id="subExtraRow">
        <label data-i18n-title="subOverlayTip" title=""><input type="checkbox" id="subOverlay"> <span data-i18n="subOverlay">Subtítulo sobre el vídeo (palabra resaltada)</span></label>
        <select id="trLang" aria-label="Translate to"></select>
        <select id="trEngine" aria-label="Translation engine" data-i18n-title="trEngineTip" title="">
          <option value="argos" data-i18n="engArgos">Argos (rápido)</option>
          <option value="llm-3b" data-i18n="engLlm3">LLM local 3B</option>
          <option value="llm-7b" data-i18n="engLlm7">LLM local 7B (mejor calidad)</option>
        </select>
        <button id="trGen" data-i18n="trGen" data-i18n-title="trGenTip">Traducir subtítulos</button>
      </div>
      <div class="row" id="karaokeRow">
        <button id="burnGen" data-i18n="burnGen" data-i18n-title="burnGenTip">Incrustar karaoke en el vídeo</button>
        <span class="muted" id="karaokeLinks"></span>
      </div>
      <p class="muted" data-i18n="exportHint"></p>
      <div class="row" id="subSearchRow">
        <input type="search" id="subSearch" data-i18n-ph="searchPh" placeholder="" aria-label="Search subtitles">
        <button id="subPrev" class="icon"></button>
        <button id="subNext" class="icon"></button>
        <span class="muted count" id="subHits" style="min-width:4.5em"></span>
        <label><input type="checkbox" id="subOnly" checked> <span data-i18n="onlyMatches">Solo coincidencias</span></label>
      </div>
      <div class="nowcue" id="nowCue"><div class="ctx" id="cuePrev"></div><div class="cur" id="cueCur"></div><div class="ctx" id="cueNext"></div></div>
      <div class="transcript" id="transcript" tabindex="0"></div>
    </div>
    <div class="card" id="indexCard">
      <h2 data-i18n="indexTitle">Índice para YouTube</h2>
      <div class="row" style="margin-top:0;margin-bottom:8px">
        <label class="muted" data-i18n-title="secsTip" title=""><span data-i18n="secs">Segundos de lectura</span> <input type="number" id="secs2" min="1" max="60" step="1" style="width:64px" disabled></label>
        <button id="regenIndex" data-i18n="regenIndex" data-i18n-title="regenIndexTip">Regenerar índice</button>
        <button id="editIndex" data-i18n="editIndex">Editar índice de YouTube</button>
        <button id="editChapters" data-i18n="editChapters">Editar capítulos (.txt)</button>
      </div>
      <div class="row" style="margin-top:0;margin-bottom:8px">
        <label><input type="checkbox" id="idxTitle" checked disabled> <span data-i18n="idxTitle">Incluir título (generado por Whisper)</span></label>
        <label><input type="checkbox" id="idxName" checked disabled> <span data-i18n="idxName">Incluir nombre de archivo [nombre]</span></label>
        <label><input type="checkbox" id="idxDur" checked disabled> <span data-i18n="idxDur">Incluir duración de cada pista</span></label>
      </div>
      <div class="row"><button id="fixChapters" data-i18n="fixChapters">Detectar / corregir capítulos</button></div>
      <p class="muted" data-i18n="fixChaptersHint"></p>
      <p id="manualIndexNote" class="muted" data-i18n="manualIndexNote" hidden></p>
      <textarea id="indexText" readonly></textarea>
      <div class="row" style="margin-top:6px"><span class="count ok" id="idxCount"></span><span class="muted" id="idxCountHint"></span></div>
      <div class="row">
        <button id="copy" data-i18n="copy">Copiar</button>
        <a href="youtube-index.txt" download class="muted" data-i18n="dlIndex">Descargar youtube-index.txt</a>
        <span class="muted" id="copied"></span>
      </div>
    </div>
    <div class="card" id="uploadCard">
      <h2 data-i18n="uploadTitle">Subir a YouTube</h2>
      <div class="row" style="margin-top:0">
        <a id="openYt" class="btnlike" href="https://www.youtube.com/upload" target="_blank" rel="noopener" data-i18n="openYt">Abrir YouTube (subir vídeo)</a>
        <button id="revealFinal" data-i18n="revealFinal">Mostrar el vídeo final</button>
        <button id="revealSrt" data-i18n="revealSrt">Mostrar el SRT</button>
      </div>
      <div class="row">
        <button id="copyTitle" data-i18n="copyTitle">Copiar título</button>
        <button id="copyDesc" data-i18n="copyDesc">Copiar índice (descripción)</button>
        <span class="muted" id="copied2"></span>
      </div>
      <p class="muted" data-i18n="uploadHint" style="margin:8px 0 0"></p>
    </div>
  </section>
  <section class="card" id="tracksCard">
    <h2 data-i18n="tracks">Pistas</h2>
    <div class="banner" id="dirty" hidden>
      <span id="dirtyMsg" data-i18n="dirtyMsg"></span>
      <button id="rebuild" class="primary" data-i18n="rebuild">Reconstruir vídeo</button>
    </div>
    <div class="banner" id="cleanedBanner" hidden><span data-i18n="cleanedMsg"></span></div>
    <div class="tabs">
      <button id="sortTitle" data-i18n="sortTitle">Ordenar por título</button>
      <button id="sortFile" data-i18n="sortFile">Ordenar por archivo</button>
      <button id="retitleAll" data-i18n="retitleAll" data-i18n-title="retitleAllTip">Re-transcribir todos</button>
      <button id="clean" data-i18n="clean" data-i18n-title="cleanTip">Limpiar MP4 temporales</button>
      <span class="muted" id="apiHint"></span>
    </div>
    <div class="row" style="margin:0 0 8px">
      <label data-i18n-title="coverTitlesTip" title=""><input type="checkbox" id="coverTitles" checked disabled> <span data-i18n="coverTitles">Escribir títulos sobre la portada</span></label>
    </div>
    <div class="row" id="filterRow" style="margin:0 0 8px">
      <input type="search" id="trackFilter" data-i18n-ph="filterPh" placeholder="" aria-label="Filter tracks">
      <select id="trackType" aria-label="Type"><option value="all" data-i18n="typeAll">Todas</option><option value="audio" data-i18n="typeAudio">Audio (MP3)</option><option value="video" data-i18n="typeVideo">Vídeo (MP4)</option></select>
      <span class="muted" id="filterCount"></span>
    </div>
    <ol id="list"></ol>
    <div id="chapters" hidden>
      <h2 id="chTitle"></h2>
      <div class="muted" id="chSource" style="margin-bottom:6px"></div>
      <div class="row" style="margin:0 0 8px">
        <button id="splitMp3" data-i18n="splitMp3" data-i18n-title="splitTip">Dividir en MP3 por capítulo</button>
        <button id="splitMp4" data-i18n="splitMp4" data-i18n-title="splitTip">Dividir en MP4 por capítulo</button>
      </div>
      <ol id="chList"></ol>
    </div>
  </section>
</main>
<dialog id="fileEditor" aria-labelledby="editorTitle">
  <h2 id="editorTitle" data-i18n="editFile">Editar archivo</h2>
  <div class="row" id="editorTrackRow"><label for="editorTrack" data-i18n="tracks">Pistas</label><select id="editorTrack"></select></div>
  <div id="editorFile" class="muted"></div>
  <p id="editorHint" class="muted"></p>
  <textarea id="editorText" spellcheck="false" aria-labelledby="editorTitle editorFile"></textarea>
  <div id="editorError" role="alert"></div>
  <div class="row" style="justify-content:flex-end"><button id="editorClose" data-i18n="closeEditor">Cerrar</button><button id="editorSave" class="primary" data-i18n="save">Guardar</button></div>
</dialog>
<dialog id="newDlg">
  <h2 data-i18n="newTitle" style="margin-top:0">Nuevo proyecto</h2>
  <label class="field muted" for="npName" data-i18n="npName">Nombre del proyecto (opcional)</label>
  <input type="text" id="npName" maxlength="80">
  <div class="drop" id="npDrop" tabindex="0" data-i18n="dropHint">Arrastra aquí archivos MP3 o MP4, o haz clic para seleccionarlos</div>
  <input type="file" id="npFiles" accept=".mp3,.mp4,.mov,audio/mpeg,video/mp4,video/quicktime" multiple hidden>
  <ul class="files" id="npList"></ul>
  <label class="field muted" for="npUrl" data-i18n="npOr">…o indica un vídeo de YouTube</label>
  <input type="url" id="npUrl" data-i18n-ph="ytPh" placeholder="">
  <div class="row" style="margin:6px 0 0">
    <label><input type="checkbox" id="npMp3" checked> <span data-i18n="npMp3">Descargar el audio como MP3 (para usar Whisper)</span></label>
    <label><input type="checkbox" id="npMp4"> <span data-i18n="npMp4">Descargar también el vídeo como MP4</span></label>
  </div>
  <div class="muted" id="npFolder" style="margin-top:6px"></div>
  <label class="field"><input type="checkbox" id="npAuto" checked> <span data-i18n="npAuto">Procesar al crear (títulos con Whisper, MP4 y vídeo final)</span></label>
  <div class="bar" id="npBar" hidden><div class="fill" id="npFill"></div></div>
  <div class="muted" id="npMsg" style="min-height:1.4em;margin-top:6px"></div>
  <div class="row" style="justify-content:flex-end">
    <button id="npCancel" data-i18n="npCancel">Cancelar</button>
    <button id="npCreate" class="primary" data-i18n="npCreate">Crear proyecto</button>
  </div>
</dialog>
<script src=".mp3cover/playlist.js" onerror="window.PLAYLIST=window.PLAYLIST||null"></script>
<script>
const I18N = {
  es: {
    model: 'Modelo Whisper', audioLang: 'Idioma del audio', secs: 'Segundos de lectura', secsTip: 'Segundos iniciales del audio que Whisper lee para el título',
    themeTip: 'Tema: automático / claro / oscuro', viewFull: 'Vídeo completo', viewTracks: 'Por pistas',
    viewFullTip: 'Reproduce el vídeo final; el índice salta dentro de él', viewTracksTip: 'Reproduce cada pista por separado y pasa a la siguiente',
    tabLocal: 'Local', skipBack: 'Retroceder', skipFwd: 'Avanzar', ytPh: 'URL del vídeo en YouTube (https://youtu.be/...)', save: 'Guardar', remove: 'Quitar',
    ytSubs: 'Subtítulos de YouTube:', detect: 'Detectar', download: 'Descargar',
    ytHint: 'La URL se guarda en este navegador (localStorage); el índice también mueve el vídeo de YouTube.',
    subsTitle: 'Subtítulos', subShow: 'Mostrar', genAll: 'Generar pendientes', genAllTip: 'Transcribe las pistas sin subtítulos y crea un SRT para YouTube. Mayús+clic: regenerar todas',
    actPlay: 'Reproducir', actRegen: 'Regenerar CC (subtítulos)', actRename: 'Renombrar', actRetitle: 'Volver a transcribir el título', regenChapterConfirm: '¿Regenerar los subtítulos de este capítulo? Se conservarán los subtítulos del resto de la pista.',
    editFile: 'Editar archivo', editSubs: 'Editar subtítulos', editIndex: 'Editar índice de YouTube', editChapters: 'Editar capítulos (.txt)', closeEditor: 'Cerrar', discardEditor: '¿Descartar los cambios sin guardar?',
    editSrtHint: 'Edita los tiempos y textos en formato SRT de esta pista. Se conserva una copia original y se actualiza el SRT final.',
    editVttHint: 'Edita el archivo VTT descargado conservando su cabecera WEBVTT y los rangos de tiempo.',
    editChaptersHint: 'Una línea por capítulo: HH:MM:SS Título. Los tiempos deben ir en orden. Reconstruye el vídeo para actualizar las portadas.',
    editIndexHint: 'Los cambios manuales se conservarán hasta que pulses Regenerar índice. No modifican el TXT de capítulos de las pistas.',
    manualIndexNote: 'Índice manual: se conservará hasta que elijas regenerarlo.',
    regenSubs: 'Regenerar subtítulos', regenSubsConfirm: '¿Volver a transcribir todas las pistas? Se reemplazarán sus subtítulos actuales, incluidas las correcciones manuales.', noPendingSubs: 'Todas las pistas ya tienen subtítulos. Usa «Regenerar subtítulos» para volver a transcribirlas.',
    exportTxt: 'Descargar texto', exportMd: 'Descargar Markdown',
    exportHint: 'Exporta la fuente y vista seleccionadas, sin tiempos ni filtros de búsqueda. Capítulos: H1; subtítulos en mayúsculas/iniciales mayúsculas: H3. También reconoce encabezados de hasta 50 palabras sin punto antes de un párrafo que empieza con un artículo en mayúscula. Siglas en cursiva en Markdown; números romanos sin cursiva. Detección por reglas, sin reescribir el contenido.',
    indexTitle: 'Índice para YouTube', copy: 'Copiar', copied: 'Copiado', dlIndex: 'Descargar youtube-index.txt',
    tracks: 'Pistas', dirtyMsg: 'Hay cambios (orden o títulos) que aún no están en el vídeo final.', rebuild: 'Reconstruir vídeo',
    sortTitle: 'Ordenar por título', sortFile: 'Ordenar por archivo', retitleAll: 'Re-transcribir todos', retitleAllTip: 'Vuelve a transcribir todos los títulos con el modelo y los segundos actuales',
    dragHint: 'Arrastra para reordenar', readOnly: 'Modo lectura: ejecuta el script con el servidor para editar.',
    whisperNone: 'Whisper no instalado', untitled: '(sin título)', playFull: 'Ir a esta pista en el vídeo completo', playTrack: 'Reproducir solo esta pista',
    rename: 'Renombrar título', retitle: 'Volver a transcribir el título con Whisper', cc: 'Generar subtítulos Whisper de esta pista', ccHas: 'Regenerar los subtítulos Whisper de esta pista',
    video: 'VIDEO', notBuilt: 'Esta pista aún no está en el vídeo final: pulsa «Reconstruir vídeo».',
    badgeFull: 'Vídeo completo', badgeFullAt: 'Vídeo completo · {title}', badgeTracks: 'Por pistas · {i}/{n} · {title}', badgeYt: 'YouTube (vídeo completo)',
    noFinal: 'Aún no hay vídeo final.', dotBad: 'no disponible', dotLoading: 'cargando modelo…', dotBusy: 'procesando…', dotOk: 'en memoria', dotOkGpu: 'en memoria (GPU)', dotNoServer: 'sin servidor',
    srtLink: 'Descargar {file} ({done}/{total} pistas)', noCuesWhisper: 'Sin subtítulos Whisper para esta vista. Usa «CC» en una pista o genera los del vídeo completo.',
    noCuesYt: 'Sin subtítulos de YouTube. Pon la URL y descárgalos.', noCuesView: 'Sin subtítulos para esta pista.',
    subsLocal: 'Subtítulos descargados ({n})', searching: 'Buscando subtítulos…', available: 'Disponibles: {n}', noSubs: 'Este vídeo no tiene subtítulos.',
    detectFail: 'No se pudo detectar: {e}', downloading: 'Descargando…', downloaded: 'Descargado.', errorX: 'Error: {e}', auto: 'automático', manual: 'manual', langAuto: 'Automático',
    invalidUrl: 'URL de YouTube no válida.', urlSaved: 'URL guardada en este navegador.', urlRemoved: 'URL eliminada.',
    confirmRetitle: '¿Volver a transcribir las {n} pistas ({s} s, modelo {m}) y sobrescribir sus títulos?', transcribing: 'Transcribiendo {i}/{n}…',
    jobRebuild: 'Reconstruyendo', jobFailed: 'Error: {e}', started: 'Iniciando…', jobStop: 'Detener', jobStopTip: 'Detiene la tarea en curso. Lo ya terminado se conserva; el archivo a medias se descarta.', jobStopping: 'Deteniendo…', jobCancelled: 'Tarea detenida.', subsDone: 'Subtítulos listos.',
    subCtx: 'Anterior/siguiente en cursiva', subCtxTip: 'Muestra el subtítulo anterior y el siguiente al activo, más pequeños y en cursiva',
    searchPh: 'Buscar en los subtítulos…', onlyMatches: 'Solo coincidencias', prevHit: 'Coincidencia anterior (Mayús+Intro)', nextHit: 'Siguiente coincidencia (Intro)', noHits: 'Sin resultados',
    speedTip: 'Velocidad de reproducción', prevTrack: 'Pista anterior (si llevas más de 3 s, vuelve al inicio de la actual)', nextTrack: 'Pista siguiente',
    filterPh: 'Filtrar pistas por título o archivo…', typeAll: 'Todas', typeAudio: 'Audio (MP3)', typeVideo: 'Vídeo (MP4)', noMatches: 'Ninguna pista coincide con el filtro.', filterNoDrag: 'Con un filtro activo no se puede reordenar arrastrando.',
    npMp3: 'Descargar el audio como MP3 (para usar Whisper)', npMp4: 'Descargar también el vídeo como MP4', npFolder: 'Todo se guarda en una carpeta nueva de este proyecto, dentro de «{root}».', npFetching: 'Descargando el contenido…',
    project: 'Proyecto', newProject: '＋ Nuevo proyecto…', newTitle: 'Nuevo proyecto', npName: 'Nombre del proyecto (opcional)',
    dropHint: 'Arrastra aquí archivos MP3 o MP4, o haz clic para seleccionarlos', npOr: '…o indica un vídeo de YouTube',
    npAuto: 'Procesar al crear (títulos con Whisper, MP4 y vídeo final)', npCreate: 'Crear proyecto', npCancel: 'Cancelar',
    npNeed: 'Añade al menos un archivo MP3/MP4 o una URL de YouTube.', npUploading: 'Subiendo {i}/{n}: {file}', npCreating: 'Creando el proyecto…',
    npWrongType: 'Solo se admiten archivos .mp3, .mp4 y .mov.',
    splitMp3: 'Dividir en MP3 por capítulo', splitMp4: 'Dividir en MP4 por capítulo', splitTip: 'Crea un archivo por capítulo en esta carpeta, con el nombre del capítulo (descarga el vídeo si hace falta)',
    splitConfirm: 'Se crearán {n} archivos {kind} en esta carpeta, uno por capítulo, con el nombre «NN - capítulo». Si hace falta se descarga el vídeo, y el archivo completo se mueve a la carpeta _full para que no se duplique en el vídeo final.{reenc}\n\n¿Continuar?',
    splitReenc: ' Los MP4 se recodifican para que los cortes sean exactos, así que puede tardar.', splitDone: 'Listo: {n}. Pulsa «Reconstruir vídeo» para generar los MP4, los títulos y el índice.',
    ytMp4: 'Descargar como MP4', ytMp4Tip: 'Descarga el vídeo (máx. 720p) a esta carpeta como MP4; al reconstruir se recodifica y se añade al vídeo final como «Video [nombre]»', mp4Done: 'MP4 guardado: {file}. Pulsa «Reconstruir vídeo» para recodificarlo y añadirlo al vídeo final.',
    chTitle: 'Índice de la descripción de YouTube ({n})', chFromChapters: 'Capítulos de YouTube', chFromDescription: 'Detectado en la descripción del vídeo', chHint: 'Pulsa un tiempo para ir a ese punto del vídeo de YouTube.',
    ytMp3: 'Descargar como MP3', ytMp3Tip: 'Descarga el audio del vídeo a esta carpeta como MP3 para poder usar Whisper (títulos, subtítulos e índice)', mp3Done: 'MP3 guardado: {file}. Pulsa «Reconstruir vídeo» para generar el MP4, los títulos y el índice.',
    welcomeTitle: 'No hay MP3 ni MP4 en esta carpeta', welcomeText: 'Pega la URL de un vídeo de YouTube para trabajar con él: reproductor, subtítulos y transcripción.', welcomeOpen: 'Abrir', foldersTitle: 'Carpetas con MP3/MP4', folderOpen: 'Procesar', folderReopen: 'Reabrir', folderTracks: '{n} pistas', folderDone: 'procesada', welcomeNoApi: 'Hace falta el servidor para trabajar con una URL: ejecuta el script.',
    idxCount: '{n} / {max} caracteres', idxOver: 'Supera el máximo de YouTube en {n} caracteres: desactiva el nombre de archivo o la duración.', idxNear: 'Cerca del máximo de YouTube ({max}).',
    pdfEnrich: 'Generar PDF con enlaces', pdfEnrichTip: 'Crea «<pdf>_enriquecido.pdf» con una etiqueta clicable por audio en el margen derecho de su página (sin el número de página inicial) y los enlaces de los .txt (Spotify, YouTube, ejercicios). El PDF original no se modifica.',
    pdfEnrichYt: 'Los enlaces apuntan al vídeo de YouTube {id} en el segundo de cada pista.', pdfEnrichLocal: 'Sin id de YouTube: los enlaces apuntan a los archivos locales (el .mp3 de cada pista, o su vídeo).', pdfEnrichedLink: 'Abrir {file}',
    pdfTitle: 'PDF', pdfFile: 'PDFs de esta carpeta', pdfShow: 'Mostrar las páginas del PDF mientras suena (también en el vídeo final)', pdfNone: '(ninguno)',
    pdfOffset: 'Desfase global del PDF (página del PDF = número del medio + desfase)', pdfOffsetTip: 'Un único valor para todo el PDF: las páginas de prefacio que lo desplazan. Con 4 páginas de prefacio el audio 010 está en la página 14, desfase 4.',
    pdfSyncHere: 'Usar la página mostrada para esta pista', pdfSyncTip: 'Navega con ‹ › hasta la página correcta y pulsa aquí: se calcula el desfase.',
    pdfInfo: 'Medio p. {media} → PDF p. {real} de {pages}', pdfNoPage: 'Esta pista no empieza por dígitos: sin página asignada.', pdfOut: 'La página {real} no existe en este PDF ({pages} páginas).',
    pdfLoading: 'Cargando PDF…', pdfFailed: 'No se pudo abrir el PDF: {e}', pdfPickTrack: 'Reproduce una pista para ver su página.',
    coverTitles: 'Escribir títulos sobre la portada', coverTitlesTip: 'Desmárcalo para dejar la portada limpia, sin cabecera ni títulos de capítulo. Hay que reconstruir el vídeo.',
    subOverlay: 'Subtítulo sobre el vídeo (palabra resaltada)', subOverlayTip: 'Muestra el subtítulo en el centro del vídeo resaltando lo que se va diciendo. Con tiempos reales por palabra en los subtítulos generados ahora; en los antiguos se estiman (regenera CC para mejorarlos).',
    trGen: 'Traducir subtítulos', trGenTip: 'Traduce los subtítulos Whisper al idioma elegido manteniendo los mismos tiempos. La primera vez instala Argos Translate y descarga el idioma (necesita internet).',
    trSource: 'Whisper → {lang}', noTracksForTr: 'Genera antes los subtítulos con Whisper.', trSrtLink: 'Descargar {file}',
    engArgos: 'Argos (rápido)', engLlm3: 'LLM local 3B', engLlm7: 'LLM local 7B (mejor calidad)',
    trEngineTip: 'Argos: modelos pequeños (~100 MB por idioma), rápido, calidad correcta. LLM local (mlx-lm, solo Mac con Apple Silicon): entiende el contexto y traduce mejor, pero es más lento; la primera vez descarga ~2 GB (3B) o ~4,5 GB (7B).',
    burnGen: 'Incrustar karaoke en el vídeo', burnGenTip: 'Crea un MP4 nuevo «(karaoke).mp4» con el subtítulo resaltado dentro de la imagen, sobre una caja oscura. Recodifica el vídeo (tarda) y usa la fuente elegida en el selector de subtítulos; el vídeo final no se toca.',
    burnConfirm: 'Se creará un MP4 nuevo con el karaoke incrustado. Recodifica todo el vídeo y puede tardar mucho. ¿Continuar?', assLink: 'Karaoke .ass', burnedLink: 'Vídeo con karaoke',
    idxTitle: 'Incluir título (generado por Whisper)', idxName: 'Incluir nombre de archivo [nombre]', idxDur: 'Incluir duración de cada pista',
    fixChapters: 'Detectar / corregir capítulos',
    fixChaptersHint: 'Usa la transcripción completa para detectar capítulo/chapter/Kapitel y ajustar los nombres del TXT. Los capítulos no encontrados mantienen su estimación si es válida; los tiempos en conflicto se estiman entre coincidencias y la duración del audio. Después, reconstruye el vídeo para actualizar las portadas.',
    fixChaptersConfirm: 'Se transcribirán las pistas sin transcripción y se corregirán los TXT de capítulos (con copia .chapters.bak). Puede tardar bastante. Los tiempos se ajustan al inicio del segmento de transcripción, no a la palabra exacta. ¿Continuar?',
    regenIndex: 'Regenerar índice', regenIndexTip: 'Vuelve a leer el título de cada pista con los segundos indicados y reescribe el índice',
    regenConfirm: 'Se reemplazará cualquier índice manual. ¿Volver a leer el título de las {n} pistas con {s} s y regenerar el índice? Se sobrescriben los títulos actuales, también los que hayas editado a mano.',
    play: 'Reproducir', pause: 'Pausa', stop: 'Detener', trackClock: 'pista',
    clean: 'Limpiar MP4 temporales', cleanTip: 'Borra los MP4 temporales (los generados desde cada MP3 y las copias recodificadas) y deja solo el vídeo final. No toca tus MP3 ni tus MP4 originales',
    cleanConfirm: 'Se borrarán {n} MP4 temporales generados por el script y se trabajará solo con «{final}».\n\nNO se tocan tus .mp3 ni tus .mp4 originales. Si luego cambias el orden o algo que afecte a los vídeos, se volverán a generar.\n\n¿Has revisado que todo está bien y quieres limpiar?',
    cleanedMsg: 'Modo limpio: solo se conserva el vídeo final (la vista «Por pistas» no está disponible).',
    uploadTitle: 'Subir a YouTube', openYt: 'Abrir YouTube (subir vídeo)', revealFinal: 'Mostrar el vídeo final', revealSrt: 'Mostrar el SRT',
    copyTitle: 'Copiar título', copyDesc: 'Copiar índice (descripción)',
    uploadHint: 'Un navegador no permite que una página rellene el selector de archivos de YouTube. Lo más rápido: abre YouTube, pulsa «Mostrar el vídeo final» y arrastra el archivo a la ventana de subida; pega después el título y el índice como descripción, y sube el SRT en «Subtítulos».',
  },
  en: {
    model: 'Whisper model', audioLang: 'Audio language', secs: 'Seconds to read', secsTip: 'Initial seconds of audio that Whisper reads for the title',
    themeTip: 'Theme: auto / light / dark', viewFull: 'Full video', viewTracks: 'By tracks',
    viewFullTip: 'Plays the final video; the index jumps inside it', viewTracksTip: 'Plays each track on its own and moves on to the next',
    tabLocal: 'Local', skipBack: 'Rewind', skipFwd: 'Forward', ytPh: 'YouTube video URL (https://youtu.be/...)', save: 'Save', remove: 'Remove',
    ytSubs: 'YouTube subtitles:', detect: 'Detect', download: 'Download',
    ytHint: 'The URL is stored in this browser (localStorage); the index also moves the YouTube video.',
    subsTitle: 'Subtitles', subShow: 'Show', genAll: 'Generate missing', genAllTip: 'Transcribes the tracks without subtitles and builds an SRT for YouTube. Shift+click: regenerate all',
    actPlay: 'Play', actRegen: 'Regenerate CC (subtitles)', actRename: 'Rename', actRetitle: 'Transcribe the title again', regenChapterConfirm: 'Regenerate this chapter’s subtitles? Subtitles outside this chapter will be preserved.',
    editFile: 'Edit file', editSubs: 'Edit subtitles', editIndex: 'Edit YouTube index', editChapters: 'Edit chapters (.txt)', closeEditor: 'Close', discardEditor: 'Discard unsaved changes?',
    editSrtHint: 'Edit this track’s timestamps and text in SRT format. The original is backed up and the final SRT is updated.',
    editVttHint: 'Edit the downloaded VTT file while preserving its WEBVTT header and timestamp ranges.',
    editChaptersHint: 'One chapter per line: HH:MM:SS Title. Start times must be ordered. Rebuild the video to update chapter covers.',
    editIndexHint: 'Manual edits remain until you choose Regenerate index. They do not change the tracks’ chapter TXT files.',
    manualIndexNote: 'Manual index: preserved until you explicitly regenerate it.',
    regenSubs: 'Regenerate subtitles', regenSubsConfirm: 'Transcribe every track again? Existing subtitles, including manual corrections, will be replaced.', noPendingSubs: 'Every track already has subtitles. Use “Regenerate subtitles” to transcribe them again.',
    exportTxt: 'Download text', exportMd: 'Download Markdown',
    exportHint: 'Exports the selected source and view without timestamps or search filtering. Chapters: H1; uppercase/title-case headings: H3. Also detects headings up to 50 words without a final period before a paragraph starting with an uppercase Spanish article. Acronyms are italic in Markdown; Roman numerals are not. Rule-based formatting, without rewriting the content.',
    indexTitle: 'YouTube index', copy: 'Copy', copied: 'Copied', dlIndex: 'Download youtube-index.txt',
    tracks: 'Tracks', dirtyMsg: 'There are changes (order or titles) not yet in the final video.', rebuild: 'Rebuild video',
    sortTitle: 'Sort by title', sortFile: 'Sort by file', retitleAll: 'Re-transcribe all', retitleAllTip: 'Transcribes every title again with the current model and seconds',
    dragHint: 'Drag to reorder', readOnly: 'Read-only mode: run the script with the server to edit.',
    whisperNone: 'Whisper not installed', untitled: '(untitled)', playFull: 'Go to this track in the full video', playTrack: 'Play only this track',
    rename: 'Rename title', retitle: 'Transcribe the title again with Whisper', cc: 'Generate Whisper subtitles for this track', ccHas: 'Regenerate Whisper subtitles for this track',
    video: 'VIDEO', notBuilt: 'This track is not in the final video yet: press “Rebuild video”.',
    badgeFull: 'Full video', badgeFullAt: 'Full video · {title}', badgeTracks: 'By tracks · {i}/{n} · {title}', badgeYt: 'YouTube (full video)',
    noFinal: 'There is no final video yet.', dotBad: 'unavailable', dotLoading: 'loading model…', dotBusy: 'processing…', dotOk: 'in memory', dotOkGpu: 'in memory (GPU)', dotNoServer: 'no server',
    srtLink: 'Download {file} ({done}/{total} tracks)', noCuesWhisper: 'No Whisper subtitles for this view. Use “CC” on a track or generate them for the full video.',
    noCuesYt: 'No YouTube subtitles. Enter the URL and download them.', noCuesView: 'No subtitles for this track.',
    subsLocal: 'Downloaded subtitles ({n})', searching: 'Looking for subtitles…', available: 'Available: {n}', noSubs: 'This video has no subtitles.',
    detectFail: 'Could not detect: {e}', downloading: 'Downloading…', downloaded: 'Downloaded.', errorX: 'Error: {e}', auto: 'automatic', manual: 'manual', langAuto: 'Auto',
    invalidUrl: 'Invalid YouTube URL.', urlSaved: 'URL stored in this browser.', urlRemoved: 'URL removed.',
    confirmRetitle: 'Transcribe all {n} tracks again ({s} s, model {m}) and overwrite their titles?', transcribing: 'Transcribing {i}/{n}…',
    jobRebuild: 'Rebuilding', jobFailed: 'Error: {e}', started: 'Starting…', jobStop: 'Stop', jobStopTip: 'Stops the running task. Finished work is kept; the unfinished file is discarded.', jobStopping: 'Stopping…', jobCancelled: 'Task stopped.', subsDone: 'Subtitles ready.',
    subCtx: 'Previous/next in italics', subCtxTip: 'Shows the subtitle before and after the active one, smaller and in italics',
    searchPh: 'Search the subtitles…', onlyMatches: 'Matches only', prevHit: 'Previous match (Shift+Enter)', nextHit: 'Next match (Enter)', noHits: 'No results',
    speedTip: 'Playback speed', prevTrack: 'Previous track (after 3 s, goes back to the start of the current one)', nextTrack: 'Next track',
    filterPh: 'Filter tracks by title or file…', typeAll: 'All', typeAudio: 'Audio (MP3)', typeVideo: 'Video (MP4)', noMatches: 'No track matches the filter.', filterNoDrag: 'Dragging to reorder is disabled while a filter is active.',
    npMp3: 'Download the audio as MP3 (to use Whisper)', npMp4: 'Also download the video as MP4', npFolder: 'Everything is saved in a new folder for this project, inside “{root}”.', npFetching: 'Downloading the content…',
    project: 'Project', newProject: '＋ New project…', newTitle: 'New project', npName: 'Project name (optional)',
    dropHint: 'Drag MP3 or MP4 files here, or click to select them', npOr: '…or enter a YouTube video',
    npAuto: 'Process on create (titles with Whisper, MP4s and final video)', npCreate: 'Create project', npCancel: 'Cancel',
    npNeed: 'Add at least one MP3/MP4 file or a YouTube URL.', npUploading: 'Uploading {i}/{n}: {file}', npCreating: 'Creating the project…',
    npWrongType: 'Only .mp3, .mp4 and .mov files are accepted.',
    splitMp3: 'Split into MP3 by chapter', splitMp4: 'Split into MP4 by chapter', splitTip: 'Creates one file per chapter in this folder, named after the chapter (downloads the video if needed)',
    splitConfirm: '{n} {kind} files will be created in this folder, one per chapter, named “NN - chapter”. If needed the video is downloaded, and the full file is moved to the _full folder so it is not duplicated in the final video.{reenc}\n\nContinue?',
    splitReenc: ' MP4 files are re-encoded so the cuts are exact, so it may take a while.', splitDone: 'Done: {n}. Press “Rebuild video” to generate the MP4s, the titles and the index.',
    ytMp4: 'Download as MP4', ytMp4Tip: 'Downloads the video (max 720p) to this folder as an MP4; on rebuild it is re-encoded and added to the final video as “Video [name]”', mp4Done: 'MP4 saved: {file}. Press “Rebuild video” to re-encode it and add it to the final video.',
    chTitle: 'Index from the YouTube description ({n})', chFromChapters: 'YouTube chapters', chFromDescription: 'Detected in the video description', chHint: 'Click a time to jump to that point of the YouTube video.',
    ytMp3: 'Download as MP3', ytMp3Tip: 'Downloads the video’s audio to this folder as an MP3 so you can use Whisper (titles, subtitles and index)', mp3Done: 'MP3 saved: {file}. Press “Rebuild video” to generate the MP4, the titles and the index.',
    welcomeTitle: 'There are no MP3 or MP4 files in this folder', welcomeText: 'Paste a YouTube video URL to work with it: player, subtitles and transcript.', welcomeOpen: 'Open', foldersTitle: 'Folders with MP3/MP4', folderOpen: 'Process', folderReopen: 'Reopen', folderTracks: '{n} tracks', folderDone: 'processed', welcomeNoApi: 'The server is needed to work with a URL: run the script.',
    idxCount: '{n} / {max} characters', idxOver: 'Over the YouTube limit by {n} characters: turn off the file name or the duration.', idxNear: 'Close to the YouTube limit ({max}).',
    pdfEnrich: 'Generate PDF with links', pdfEnrichTip: 'Creates “<pdf>_enriquecido.pdf” with one clickable label per audio in the right margin of its page (without the leading page number) plus the links from the .txt files (Spotify, YouTube, exercises). The original PDF is not modified.',
    pdfEnrichYt: 'Links point to YouTube video {id} at each track’s second.', pdfEnrichLocal: 'No YouTube id: links point to the local files (each track’s .mp3, or its video).', pdfEnrichedLink: 'Open {file}',
    pdfTitle: 'PDF', pdfFile: 'PDFs in this folder', pdfShow: 'Show PDF pages while playing (also in the final video)', pdfNone: '(none)',
    pdfOffset: 'Global PDF offset (PDF page = media number + offset)', pdfOffsetTip: 'One value for the whole PDF: the preface pages that shift it. With 4 preface pages, audio 010 is on page 14, offset 4.',
    pdfSyncHere: 'Use viewed page for this track', pdfSyncTip: 'Browse with ‹ › to the right page and press here: the offset is calculated.',
    pdfInfo: 'Media p. {media} → PDF p. {real} of {pages}', pdfNoPage: 'This track name does not start with digits: no page assigned.', pdfOut: 'Page {real} does not exist in this PDF ({pages} pages).',
    pdfLoading: 'Loading PDF…', pdfFailed: 'Could not open the PDF: {e}', pdfPickTrack: 'Play a track to see its page.',
    coverTitles: 'Write titles on the cover', coverTitlesTip: 'Uncheck to keep the cover clean, with no header or chapter titles. The video must be rebuilt.',
    subOverlay: 'Subtitle over the video (highlighted word)', subOverlayTip: 'Shows the subtitle in the centre of the video, highlighting what is being said. Real per-word times for newly generated subtitles; older ones are estimated (regenerate CC to improve them).',
    trGen: 'Translate subtitles', trGenTip: 'Translates the Whisper subtitles into the chosen language keeping the same timings. The first time it installs Argos Translate and downloads the language (needs internet).',
    trSource: 'Whisper → {lang}', noTracksForTr: 'Generate Whisper subtitles first.', trSrtLink: 'Download {file}',
    engArgos: 'Argos (fast)', engLlm3: 'Local LLM 3B', engLlm7: 'Local LLM 7B (best quality)',
    trEngineTip: 'Argos: small models (~100 MB per language), fast, decent quality. Local LLM (mlx-lm, Apple Silicon Macs only): understands context and translates better but is slower; the first run downloads ~2 GB (3B) or ~4.5 GB (7B).',
    burnGen: 'Burn karaoke into the video', burnGenTip: 'Creates a new “(karaoke).mp4” with the highlighted subtitle drawn inside the picture on a dark box. Re-encodes the video (slow) and uses the source chosen in the subtitle selector; the final video is untouched.',
    burnConfirm: 'A new MP4 with burned-in karaoke will be created. The whole video is re-encoded and this can take a long time. Continue?', assLink: 'Karaoke .ass', burnedLink: 'Karaoke video',
    idxTitle: 'Include title (generated by Whisper)', idxName: 'Include file name [name]', idxDur: 'Include each track’s duration',
    fixChapters: 'Detect / correct chapters',
    fixChaptersHint: 'Uses full transcripts to detect capítulo/chapter/Kapitel headings and align TXT chapter names. Unmatched chapters keep valid estimates; conflicting times are estimated between matches and the audio end. Rebuild the video afterward to update chapter covers.',
    fixChaptersConfirm: 'Tracks without transcripts will be transcribed and chapter TXT files corrected (with .chapters.bak backups). This can take a long time. Times follow transcript segment starts, not exact word boundaries. Continue?',
    regenIndex: 'Regenerate index', regenIndexTip: 'Reads each track title again with the given seconds and rewrites the index',
    regenConfirm: 'Any manual index will be replaced. Read the title of all {n} tracks again with {s} s and regenerate the index? Current titles are overwritten, including the ones you edited by hand.',
    play: 'Play', pause: 'Pause', stop: 'Stop', trackClock: 'track',
    clean: 'Clean temporary MP4s', cleanTip: 'Deletes the temporary MP4s (those generated from each MP3 and the re-encoded copies) and keeps only the final video. Your MP3s and original MP4s are not touched',
    cleanConfirm: '{n} temporary MP4s generated by the script will be deleted and only “{final}” will be used.\n\nYour .mp3 and original .mp4 files are NOT touched. If you later change the order or anything that affects the videos, they will be generated again.\n\nHave you checked everything is fine and do you want to clean?',
    cleanedMsg: 'Clean mode: only the final video is kept (the “By tracks” view is unavailable).',
    uploadTitle: 'Upload to YouTube', openYt: 'Open YouTube (upload video)', revealFinal: 'Show the final video', revealSrt: 'Show the SRT',
    copyTitle: 'Copy title', copyDesc: 'Copy index (description)',
    uploadHint: 'A browser does not let a page fill in YouTube’s file picker. Fastest way: open YouTube, press “Show the final video” and drag the file onto the upload window; then paste the title and the index as the description, and upload the SRT under “Subtitles”.',
  },
};
const ICONS = {
  prev: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6h2v12H6zm3.5 6 8.5 6V6z"/></svg>',
  next: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 18l8.5-6L6 6v12zM16 6v12h2V6h-2z"/></svg>',
  up: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7.41 15.41 12 10.83l4.59 4.58L18 14l-6-6-6 6z"/></svg>',
  down: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7.41 8.59 12 13.17l4.59-4.58L18 10l-6 6-6-6z"/></svg>',
  play: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M8 5v14l11-7z"/></svg>',
  pause: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 19h4V5H6v14zm8-14v14h4V5h-4z"/></svg>',
  stop: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6h12v12H6z"/></svg>',
  back: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5V1L7 6l5 5V7a6 6 0 1 1-6 6H4a8 8 0 1 0 8-8z"/></svg>',
  fwd: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5V1L7 6l5 5V7a6 6 0 1 1-6 6H4a8 8 0 1 0 8-8z"/></svg>',
};
const setIcon = (sel, name) => { $(sel).innerHTML = ICONS[name]; };
const LANG_NAMES = { de: 'Deutsch', en: 'English', es: 'Español', fr: 'Français', it: 'Italiano', pt: 'Português' };

const $ = s => document.querySelector(s);
const v = $('#v');
const store = { get(k) { try { return localStorage.getItem(k); } catch (e) { return null; } },
  set(k, val) { try { localStorage.setItem(k, val); } catch (e) {} },
  del(k) { try { localStorage.removeItem(k); } catch (e) {} } };
let uiLang = store.get('mp3cover:ui') || ((navigator.language || 'es').toLowerCase().startsWith('en') ? 'en' : 'es');
const t = (k, vars) => { let s = (I18N[uiLang] && I18N[uiLang][k]) ?? I18N.es[k] ?? k; if (vars) for (const [a, b] of Object.entries(vars)) s = s.split('{' + a + '}').join(b); return s; };
const fmt = s => { s = Math.floor(s || 0); const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), x = s % 60;
  return h ? `${h}:${String(m).padStart(2, '0')}:${String(x).padStart(2, '0')}` : `${m}:${String(x).padStart(2, '0')}`; };

let S = null, api = false;
let tab = 'local', view = 'full', cur = null;          // surface, full/tracks mode, current track (tracks mode)
let yt = null, ytReady = false, ytId = null;
let ytCues = [], subOnline = false, whisperSubs = {}, ytTitleText = '';
let ytChapters = [], ytChaptersSource = '', pendingSeek = null, lastChapter = -1;
let curCues = [], cueEls = [], lastKey = '', marked = [], cuesKey = '', whisperTrs = {};
let jobWasRunning = false, pollTimer = null, lastPlaying = null, lastNow = null;
let sessionReady = false, lastSave = 0, pendingCue = null;
const ytKey = () => 'mp3cover:youtube:' + (S ? S.folder : '');

async function call(path, body) {
  const headers = { 'X-Lang': uiLang };
  const opt = body === undefined ? { headers } : { method: 'POST', headers: { ...headers, 'Content-Type': 'application/json', 'X-Requested-By': 'mp3cover' }, body: JSON.stringify(body) };
  const r = await fetch(path, opt);
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j.error || r.status);
  return j;
}

// ------------------------------------------------------------------ i18n / theme
function applyI18n() {
  document.documentElement.lang = uiLang;
  document.querySelectorAll('[data-i18n]').forEach(e => { e.textContent = t(e.dataset.i18n); });
  document.querySelectorAll('[data-i18n-title]').forEach(e => { e.title = t(e.dataset.i18nTitle); });
  document.querySelectorAll('[data-i18n-ph]').forEach(e => { e.placeholder = t(e.dataset.i18nPh); });
  $('#uiLang').value = uiLang;
  $('#skipBack').title = t('skipBack'); $('#skipFwd').title = t('skipFwd'); $('#stop').title = t('stop');
  setIcon('#skipBack', 'back'); setIcon('#skipFwd', 'fwd'); setIcon('#stop', 'stop');
  setIcon('#prevTrack', 'prev'); setIcon('#nextTrack', 'next'); $('#prevTrack').title = t('prevTrack'); $('#nextTrack').title = t('nextTrack');
  setIcon('#subPrev', 'up'); setIcon('#subNext', 'down'); $('#subPrev').title = t('prevHit'); $('#subNext').title = t('nextHit');
  lastPlaying = null;
}
function applyTheme() {
  const th = store.get('mp3cover:theme') || 'auto';
  if (th === 'auto') document.documentElement.removeAttribute('data-theme'); else document.documentElement.setAttribute('data-theme', th);
  $('#theme').textContent = { auto: '◐', light: '☀', dark: '☾' }[th];
}

// ------------------------------------------------------------------ whisper status light
function updateDot(w) {
  const dot = $('#dot'), txt = $('#dotText');
  let cls, text, tip = '';
  if (!w) { cls = 'bad'; text = t('dotNoServer'); }
  else if (!w.backend) { cls = 'bad'; text = t('dotBad'); tip = t('whisperNone'); }
  else if (w.error && !w.busy) { cls = 'bad'; text = t('dotBad'); tip = w.error; }
  else if (w.busy) { cls = 'busy'; text = w.loaded ? t('dotBusy') : t('dotLoading'); }
  else if (w.loaded) { cls = 'ok'; text = w.backend === 'mlx' ? t('dotOkGpu') : t('dotOk'); }
  else { cls = 'busy'; text = t('dotLoading'); }
  dot.className = 'dot ' + cls; txt.textContent = text; dot.title = txt.title = tip;
}

// ---- task button spinners
const pendingTaskButtons = new Map();
let activeJobButton = '', taskSpinnerEpoch = 0;

function taskKeyForRequest(path, body = {}) {
  if (path === '/api/chapter/action') return `chapter-${body.action}:${body.name}:${body.chapter_start}`;
  if (path === '/api/subs/track') return `subs-track:${body.name}`;
  if (path === '/api/yt/split') return body.kind === 'mp4' ? 'splitMp4' : 'splitMp3';
  return ({ '/api/rebuild': 'rebuild', '/api/subs/all': 'genAll', '/api/yt/mp3': 'ytMp3',
    '/api/yt/mp4': 'ytMp4', '/api/index/chapters': 'fixChapters',
    '/api/index/regenerate': 'regenIndex', '/api/subs/translate': 'trGen', '/api/karaoke/burn': 'burnGen', '/api/pdf/enrich': 'pdfEnrich' })[path] || '';
}

function syncTaskSpinners() {
  document.querySelectorAll('button').forEach(button => {
    const key = button.dataset.taskKey || button.id;
    const busy = !!key && (pendingTaskButtons.has(key) || activeJobButton === key);
    button.classList.toggle('task-running', busy);
    button.setAttribute('aria-busy', String(busy));
  });
}

async function withTaskSpinner(key, action, background = false) {
  if (background && key && (pendingTaskButtons.has(key) || activeJobButton === key)) return null;
  if (key) pendingTaskButtons.set(key, (pendingTaskButtons.get(key) || 0) + 1);
  syncTaskSpinners();
  try {
    const result = await action();
    const job = result && (Object.prototype.hasOwnProperty.call(result, 'job') ? result.job : result);
    if (background && job && job.running) {
      activeJobButton = key;
      // A status response requested before acceptance must not clear this task.
      taskSpinnerEpoch++;
    }
    return result;
  } finally {
    const remaining = (pendingTaskButtons.get(key) || 1) - 1;
    if (remaining) pendingTaskButtons.set(key, remaining); else pendingTaskButtons.delete(key);
    syncTaskSpinners();
  }
}

function updateJobTaskSpinner(job, epoch) {
  if (epoch !== taskSpinnerEpoch) return;
  if (!job.running) activeJobButton = '';
  syncTaskSpinners();
}
// ---- task button spinners end

async function pollStatus() {
  clearTimeout(pollTimer);
  if (!api) return;
  let delay = 3000;
  const spinnerEpoch = taskSpinnerEpoch;
  try {
    const r = await call('/api/status');
    updateDot(r.whisper);
    updateJobTaskSpinner(r.job, spinnerEpoch);
    handleJob(r.job);
    if (r.job.running || r.whisper.busy) delay = 1000;
  } catch (e) { updateDot(null); }
  pollTimer = setTimeout(pollStatus, delay);
}

async function handleJob(job) {
  const banner = $('#job');
  if (job.running) {
    jobWasRunning = true;
    banner.hidden = false;
    $('#jobLine').textContent = job.cancelling ? t('jobStopping') : (job.line || t('started'));
    const stop = $('#jobStop'); stop.hidden = false; stop.disabled = !!job.cancelling;
    const pct = job.percent;
    $('#bar').classList.toggle('ind', pct == null);
    $('#barFill').style.width = pct == null ? '' : pct + '%';
    $('#bar').setAttribute('aria-valuenow', pct == null ? '' : Math.round(pct));
    $('#jobPct').textContent = pct == null ? '' : Math.round(pct) + '%';
    return;
  }
  if (!jobWasRunning) return;
  jobWasRunning = false;
  $('#jobStop').hidden = true;
  if (job.cancelled) { banner.hidden = false; $('#jobLine').textContent = t('jobCancelled'); }
  else if (job.returncode) { banner.hidden = false; $('#jobLine').textContent = t('jobFailed', { e: job.line || (job.log || []).slice(-1)[0] || job.returncode }); }
  else {
    const noWork = job.kind.startsWith('subs') && job.total === 0;
    banner.hidden = !noWork;
    if (noWork) $('#jobLine').textContent = t('noPendingSubs');
  }
  const pos = v.currentTime;
  S = await call('/api/state');
  await loadWhisperSubs();
  if (job.kind === 'rebuild' && view === 'full' && tab === 'local') loadFinal(pos, false);
  if (job.kind === 'split' && !job.returncode) { const m = /^OK: (.+)$/.exec(job.line || ''); $('#ytHint').textContent = t('splitDone', { n: m ? m[1] : '' }); }
  if (job.kind === 'download-mp4' && !job.returncode) { const m = /^OK: (.+?)( \(|$)/.exec(job.line || ''); $('#ytHint').textContent = t('mp4Done', { file: m ? m[1] : '' }); }
  if (job.kind === 'download' && !job.returncode) { const m = /^OK: (.+?)( \(|$)/.exec(job.line || ''); $('#ytHint').textContent = t('mp3Done', { file: m ? m[1] : '' }); }
  if (job.kind === 'translate' && !job.returncode && !job.cancelled) {
    const lang = $('#trLang').value;
    await loadWhisperTr(lang); syncTrOptions();
    subSource.value = 'tr:' + lang; store.set('mp3cover:subsrc', subSource.value); $('#subShow').checked = true; rebuildCues();
    const made = (S.translated_srt || []).find(item => item.lang === lang);
    if (made) triggerDownload(made.file);          // «<proyecto>_<idioma>.srt» is saved as soon as it is ready
  }
  if (job.kind.startsWith('subs') && !job.returncode) { subSource.value = 'whisper'; store.set('mp3cover:subsrc', 'whisper'); $('#subShow').checked = true; }
  cuesKey = '';
  render();
  if (!job.returncode && (job.kind === 'chapters' || job.kind === 'chapter-title')) rebuildCoversIfDirty();
}

// Chapter times/titles feed the track covers: rebuild so the final MP4 matches.
async function rebuildCoversIfDirty() {
  if (!api || !S || !S.dirty || S.busy) return;
  await startJob('/api/rebuild', {});
}

// A started job reports in the progress banner at the top: show it and bring it into view.
function showProgressTop() {
  const banner = $('#job');
  banner.hidden = false;
  $('#jobStop').hidden = false;
  if (!$('#jobLine').textContent) $('#jobLine').textContent = t('started');
  const reduce = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  (document.querySelector('.jobwrap') || banner).scrollIntoView({ behavior: reduce ? 'auto' : 'smooth', block: 'start' });
}

// Saves a file served by this app through the browser's download mechanism.
function triggerDownload(file) {
  const link = Object.assign(document.createElement('a'), { href: encodeURI(file), download: file });
  document.body.append(link); link.click(); link.remove();
}

async function startJob(path, body, buttonKey = taskKeyForRequest(path, body)) {
  let result;
  try { result = await withTaskSpinner(buttonKey, () => call(path, body), true); }
  catch (e) { alert(e.message); return; }
  if (!result) return;
  if (result.state) { S = result.state; render(); }
  if (result.job === null) { if (path === '/api/chapter/action') rebuildCoversIfDirty(); return; }
  jobWasRunning = true;
  const started = Object.prototype.hasOwnProperty.call(result, 'job') ? result.job : result;
  if (started && started.running) showProgressTop();
  pollStatus();
}

// ------------------------------------------------------------------ data
async function load() {
  try { S = await call('/api/state'); api = true; }
  catch (e) { api = false; S = window.PLAYLIST || null; }
  if (!S) { $('#list').textContent = ''; $('#apiHint').textContent = t('noFinal'); return; }
  if (api) await loadWhisperSubs();
  render();
  restoreSession();
  if (api) pollStatus(); else updateDot(null);
}

async function loadWhisperSubs() {
  try { whisperSubs = (await call('/api/whisper-subs')).tracks || {}; } catch (e) { whisperSubs = {}; }
}

const trPending = new Set();
async function loadWhisperTr(lang) {
  try { whisperTrs[lang] = (await call('/api/whisper-subs?lang=' + encodeURIComponent(lang))).tracks || {}; } catch (e) { whisperTrs[lang] = {}; }
}

function syncTrOptions() {
  [...subSource.options].filter(o => o.value.startsWith('tr:')).forEach(o => o.remove());
  (S.translations || []).forEach(lang => {
    subSource.add(new Option(t('trSource', { lang }), 'tr:' + lang));
    if (!whisperTrs[lang] && !trPending.has(lang)) {
      trPending.add(lang);
      loadWhisperTr(lang).then(() => { trPending.delete(lang); cuesKey = ''; render(); });
    }
  });
  if (![...subSource.options].some(o => o.value === subSource.value)) subSource.value = 'whisper';
}

function fillTrLangs() {
  const select = $('#trLang');
  if (select.options.length) return;
  let names = null;
  try { names = new Intl.DisplayNames([uiLang === 'en' ? 'en' : 'es'], { type: 'language' }); } catch (e) { /* plain codes */ }
  ['de', 'en', 'es', 'fr', 'it', 'pt'].forEach(code => select.add(new Option(names ? `${names.of(code)} (${code})` : code, code)));
  select.value = store.get('mp3cover:trlang') || 'en';
}

const trackBy = name => S.tracks.find(x => x.name === name);
const trackAt = time => S.tracks.find(x => x.start != null && time >= x.start && time < x.start + x.duration);
const label = tr => (tr.video ? 'Video ' : '') + (tr.title || tr.name);

// ------------------------------------------------------------------ player: tabs, views, seeking
function finalSrc() { return S && S.final ? encodeURI(S.final) + '?v=' + (S.built_at || 0) : null; }

function loadFinal(startAt, autoplay, done) {
  const src = finalSrc();
  if (!src) { if (done) done(); return; }
  const go = () => { if (startAt != null) v.currentTime = startAt; if (autoplay) v.play().catch(() => {}); if (done) done(); };
  if (v.getAttribute('src') === src && v.readyState >= 1) go();
  else { v.src = src; v.addEventListener('loadedmetadata', go, { once: true }); }
}

function loadTrack(name, startAt, autoplay, done) {
  const tr = trackBy(name);
  if (!tr || !tr.mp4) { if (done) done(); return; }
  view = 'tracks'; cur = name;
  const go = () => { v.currentTime = startAt || 0; if (autoplay) v.play().catch(() => {}); if (done) done(); };
  v.src = encodeURI(tr.mp4) + '?v=' + (S.built_at || 0);
  v.addEventListener('loadedmetadata', go, { once: true });
  updateModeUI(); rebuildCues();
}

function setView(next) {
  if (next === view) return;
  const playing = !v.paused;
  if (next === 'tracks') {
    if (tab === 'yt') setTab('local');
    const at = trackAt(v.currentTime);
    const first = (at && at.mp4 ? at : S.tracks.find(x => x.mp4));
    if (!first) return;
    loadTrack(first.name, at && at.mp4 ? v.currentTime - at.start : 0, playing);
  } else {
    const tr = cur ? trackBy(cur) : null;
    const pos = tr && tr.start != null ? tr.start + v.currentTime : null;
    view = 'full'; cur = null;
    loadFinal(pos, playing);
    updateModeUI(); rebuildCues();
  }
}

function setTab(next) {
  tab = next;
  $('#tabLocal').classList.toggle('on', tab === 'local');
  $('#tabYt').classList.toggle('on', tab === 'yt');
  $('#ytWrap').hidden = tab !== 'yt';
  v.hidden = tab !== 'local';
  if (tab === 'yt') {
    v.pause();
    if (view === 'tracks') { view = 'full'; cur = null; loadFinal(null, false); }
    ensureYt();
  } else if (yt && ytReady) yt.pauseVideo();
  updateModeUI(); rebuildCues();
}

function seekFull(seconds) {
  if (tab === 'yt') { if (yt && ytReady) { yt.seekTo(seconds, true); yt.playVideo(); } return; }
  loadFinal(seconds, true);
}

function playTrack(tr) {
  if (view === 'tracks' && tab === 'local') { loadTrack(tr.name, 0, true); return; }
  if (tr.start == null) { alert(t('notBuilt')); return; }
  seekFull(tr.start);
}

function playChapter(tr, chapter) {
  if (view === 'tracks' && tab === 'local') { loadTrack(tr.name, chapter.start, true); return; }
  if (tr.start == null) { alert(t('notBuilt')); return; }
  seekFull(tr.start + chapter.start);
}

function skip(sign) {
  const d = Number($('#skip').value) * sign;
  if (tab === 'yt') { if (yt && ytReady) yt.seekTo(Math.max(0, yt.getCurrentTime() + d), true); return; }
  v.currentTime = Math.max(0, Math.min(v.duration || 1e9, v.currentTime + d));
}

function currentTime() {
  if (tab === 'yt') return yt && ytReady && yt.getCurrentTime ? yt.getCurrentTime() : null;
  return v.currentTime;
}

function isPlaying() {
  if (tab === 'yt') return !!(yt && ytReady && yt.getPlayerState && yt.getPlayerState() === 1);
  return !v.paused && !v.ended;
}

function playPause() {
  if (tab === 'yt') { if (yt && ytReady) { if (isPlaying()) yt.pauseVideo(); else yt.playVideo(); } return; }
  if (!v.getAttribute('src')) { if (view === 'full') loadFinal(null, true); return; }
  if (v.paused) v.play().catch(() => {}); else v.pause();
}

function stopPlayback() {
  if (tab === 'yt') { if (yt && ytReady) { yt.pauseVideo(); yt.seekTo(0, true); } return; }
  v.pause(); v.currentTime = 0;
}

// ---- previous / next track (full video: built order; "by tracks": list order; YouTube without tracks: chapters)
function segList() {
  if (!S) return [];
  if (view === 'tracks' && tab === 'local') return S.tracks.filter(x => x.mp4).map(x => ({ name: x.name }));
  const built = S.tracks.filter(x => x.start != null).sort((a, b) => a.start - b.start);
  if (built.length) return built.map(x => ({ name: x.name, start: x.start }));
  if (tab === 'yt' && ytChapters.length) return ytChapters.map((c, i) => ({ name: 'ch' + i, start: c.start }));
  return [];
}

function segIndex(list, time) {
  if (view === 'tracks' && tab === 'local') return list.findIndex(s => s.name === cur);
  let idx = -1;
  list.forEach((s, i) => { if (time >= s.start - 0.05) idx = i; });
  return idx;
}

function gotoSeg(delta) {
  const list = segList();
  if (!list.length) return;
  const playing = isPlaying(), time = currentTime() || 0, i = segIndex(list, time);
  if (view === 'tracks' && tab === 'local') {
    if (delta < 0 && (v.currentTime > 3 || i <= 0)) { v.currentTime = 0; return; }
    const target = list[i + delta];
    if (target) loadTrack(target.name, 0, playing);
    return;
  }
  const from = list[Math.max(i, 0)];
  const target = delta < 0 ? ((time - from.start > 3 || i <= 0) ? from : list[i - 1]) : list[i + 1];
  if (!target) return;
  if (tab === 'yt') { if (yt && ytReady) { yt.seekTo(target.start, true); if (playing) yt.playVideo(); } }
  else loadFinal(target.start, playing);
}

function updateSegButtons(time) {
  const list = segList(), i = list.length ? segIndex(list, time || 0) : -1;
  $('#prevTrack').disabled = !list.length;
  $('#nextTrack').disabled = !list.length || i >= list.length - 1;
}

// ---- remember where you left off (per project): surface, mode, track and position
const sessionKey = () => 'mp3cover:session:' + (S ? S.folder : '');

function saveSession(force) {
  if (!S || !sessionReady) return;
  const now = Date.now();
  if (!force && now - lastSave < 2000) return;
  lastSave = now;
  const time = currentTime();
  if (time == null || Number.isNaN(time)) return;
  const rec = { tab, view, cur, time: Math.round(time * 10) / 10 };
  if (view === 'full' || tab === 'yt') {   // posición relativa a la pista: sobrevive a reordenar o reconstruir
    const at = trackAt(time);
    if (at) { rec.track = at.name; rec.offset = Math.round((time - at.start) * 10) / 10; }
  }
  store.set(sessionKey(), JSON.stringify(rec));
}

function restoreSession() {
  let rec = null;
  try { rec = JSON.parse(store.get(sessionKey()) || 'null'); } catch (e) { rec = null; }
  if (!rec) { sessionReady = true; return; }
  const tr = rec.track && trackBy(rec.track);
  const fullPos = tr && tr.start != null ? tr.start + (rec.offset || 0) : rec.time;
  if (rec.tab === 'yt' && ytId) {
    if (tab !== 'yt') setTab('yt');
    if (yt && ytReady) { yt.cueVideoById({ videoId: ytId, startSeconds: fullPos }); sessionReady = true; }
    else pendingCue = fullPos;
    return;
  }
  if (tab === 'yt') setTab('local');
  const track = rec.view === 'tracks' && rec.cur && trackBy(rec.cur);
  if (track && track.mp4) loadTrack(rec.cur, rec.time || 0, false, () => { sessionReady = true; });
  else if (S.final) loadFinal(fullPos, false, () => { sessionReady = true; });
  else sessionReady = true;
}

function updateTransport(time) {
  const playing = isPlaying();
  if (playing !== lastPlaying) { lastPlaying = playing; setIcon('#playPause', playing ? 'pause' : 'play'); $('#playPause').title = t(playing ? 'pause' : 'play'); }
  const total = tab === 'yt' ? (yt && ytReady && yt.getDuration ? yt.getDuration() : 0) : (v.duration || 0);
  let text = `${fmt(time || 0)} / ${fmt(total)}`;
  const at = view === 'full' && time != null ? trackAt(time) : null;
  const html = at ? `${text} <small>· ${t('trackClock')} ${fmt(time - at.start)} / ${fmt(at.duration)}</small>` : text;
  if (html !== updateTransport.last) { updateTransport.last = html; $('#clock').innerHTML = html; }
}

function updateModeUI() {
  $('#viewFull').classList.toggle('on', view === 'full');
  $('#viewTracks').classList.toggle('on', view === 'tracks');
  $('#viewTracks').disabled = !S || !S.tracks.some(x => x.mp4);
  document.querySelectorAll('#list .acts .play').forEach(b => { b.title = view === 'tracks' && tab === 'local' ? t('playTrack') : t('playFull'); });
  updateBadge(currentTime());
}

let badgeText = '';
function updateBadge(time) {
  let text;
  if (tab === 'yt') text = t('badgeYt');
  else if (view === 'tracks' && cur) { const i = S.tracks.findIndex(x => x.name === cur); text = t('badgeTracks', { i: i + 1, n: S.tracks.length, title: label(S.tracks[i]) }); }
  else { const at = time != null ? trackAt(time) : null; text = at ? t('badgeFullAt', { title: label(at) }) : (S && S.final ? t('badgeFull') : t('noFinal')); }
  if (text !== badgeText) { badgeText = text; $('#badge').textContent = text; }
}

v.addEventListener('ended', () => {
  if (view !== 'tracks' || !cur) return;
  const i = S.tracks.findIndex(x => x.name === cur);
  const next = S.tracks.slice(i + 1).find(x => x.mp4);
  if (next) loadTrack(next.name, 0, true);
});

// ------------------------------------------------------------------ YouTube player + subtitles download
function parseYt(url) {
  const m = String(url).trim().match(/(?:youtu\.be\/|youtube\.com\/(?:watch\?(?:.*&)?v=|embed\/|shorts\/|live\/))([\w-]{11})/);
  return m ? m[1] : null;
}

function ensureYt() {
  if (!ytId) return;
  if (yt && ytReady) { if (yt.getVideoData().video_id !== ytId) yt.loadVideoById(ytId); return; }
  if (yt) return;
  const make = () => { yt = new YT.Player('ytp', { videoId: ytId, playerVars: { rel: 0, cc_load_policy: 0 }, events: { onReady: () => { ytReady = true; applySpeed(); if (pendingCue != null) { yt.cueVideoById({ videoId: ytId, startSeconds: pendingCue }); pendingCue = null; sessionReady = true; } if (pendingSeek != null) { yt.seekTo(pendingSeek, true); yt.playVideo(); pendingSeek = null; } }, onStateChange: () => applySpeed() } }); };
  if (window.YT && YT.Player) make();
  else { window.onYouTubeIframeAPIReady = make; const s = document.createElement('script'); s.src = 'https://www.youtube.com/iframe_api'; document.head.appendChild(s); }
}

function setYt(url) {
  ytId = parseYt(url);
  $('#tabYt').hidden = !ytId;
  $('#ytUrl').value = ytId ? url : '';
  if (!ytId && tab === 'yt') setTab('local');
  refreshYtSubs();
}

const ytUrl = () => `https://www.youtube.com/watch?v=${ytId}`;
const subStatus = txt => { $('#subStatus').textContent = txt; };

function fillLangs(items, selected) {
  const sel = $('#subLang');
  sel.textContent = '';
  items.forEach(i => sel.add(new Option(i.label, i.lang)));
  if (selected) sel.value = selected;
}

async function loadYtCues(lang) {
  try { ytCues = (await call(`/api/subtitles?id=${ytId}&lang=${encodeURIComponent(lang)}`)).cues; }
  catch (e) { ytCues = []; subStatus(e.message); }
  rebuildCues();
}

function setChapters(list, source) {
  ytChapters = list || []; ytChaptersSource = source || ''; lastChapter = -1;
  const box = $('#chapters'), ol = $('#chList');
  ol.textContent = '';
  box.hidden = !ytChapters.length;
  document.querySelector('main').classList.toggle('nochapters', !ytChapters.length);
  if (!ytChapters.length) return;
  $('#chTitle').textContent = t('chTitle', { n: ytChapters.length });
  $('#chSource').textContent = t(ytChaptersSource === 'chapters' ? 'chFromChapters' : 'chFromDescription') + ' · ' + t('chHint');
  ytChapters.forEach(c => {
    const li = document.createElement('li');
    li.append(Object.assign(document.createElement('span'), { className: 'time', textContent: fmt(c.start) }), Object.assign(document.createElement('span'), { textContent: c.title }));
    li.onclick = () => seekYouTube(c.start);
    ol.appendChild(li);
  });
}

function seekYouTube(seconds) {
  if (tab !== 'yt') setTab('yt');
  if (yt && ytReady) { yt.seekTo(seconds, true); yt.playVideo(); } else pendingSeek = seconds;
}

async function loadYtInfo(onlyCache) {
  // El índice de la descripción se guarda en la carpeta (.mp3cover/youtube-info.json).
  const id = ytId, info = S && S.yt_info;
  if (info && info.id === id) { ytTitleText = info.title || ytTitleText; setChapters(info.chapters, info.chapters_source); return; }
  setChapters([], '');
  if (!api || !id || onlyCache) return;
  try {
    const r = await call('/api/yt/check', { url: ytUrl() });
    if (id !== ytId) return;
    ytTitleText = r.title || ytTitleText;
    setChapters(r.chapters, r.chapters_source);
    if (S) S.yt_info = { id, title: r.title, chapters: r.chapters, chapters_source: r.chapters_source };
  } catch (e) { /* sin red o sin yt-dlp: el resto del visor sigue funcionando */ }
}

async function refreshYtSubs() {
  ytCues = []; subOnline = false;
  setChapters([], '');
  if (api && ytId) loadYtInfo(true);   // solo caché: si hace falta consultar, lo hace la detección de subtítulos
  $('#subRow').hidden = !(api && ytId);
  rebuildCues();
  if (!api || !ytId) return;
  const local = (S.subs && S.subs[ytId]) || [];
  $('#subDl').disabled = true;
  if (local.length) {
    fillLangs(local.map(l => ({ lang: l, label: l })), local[0]);
    subStatus(t('subsLocal', { n: local.length }));
    loadYtInfo(false);   // con subtítulos locales no hay consulta a YouTube: se pide aquí el índice
    await loadYtCues($('#subLang').value);
  } else { fillLangs([]); await detectSubs(); }
}

async function detectSubs() {
  if (!ytId) return;
  return withTaskSpinner('subDetect', async () => {
    const id = ytId;
    subStatus(t('searching'));
    try {
      const r = await call('/api/yt/check', { url: ytUrl() });
      if (id !== ytId) return;
      ytTitleText = r.title || '';
      if (S && !S.tracks.length && ytTitleText) $('#title').textContent = ytTitleText;
      setChapters(r.chapters, r.chapters_source);
      subOnline = true;
      const local = (S.subs && S.subs[id]) || [];
      const items = r.languages.map(l => ({ lang: l.lang, label: `${l.lang} (${t(l.kind === 'auto' ? 'auto' : 'manual')})${local.includes(l.lang) ? ' ✓' : ''}` }));
      fillLangs(items, local[0]);
      $('#subDl').disabled = !items.length;
      subStatus(items.length ? t('available', { n: items.length }) : t('noSubs'));
    } catch (e) { subStatus(t('detectFail', { e: e.message })); }
  });
}

async function downloadSubs() {
  const lang = $('#subLang').value;
  if (!ytId || !lang) return;
  return withTaskSpinner('subDl', async () => {
    subStatus(t('downloading')); $('#subDl').disabled = true;
    try {
      S = (await call('/api/yt/download', { url: ytUrl(), lang })).state;
      subStatus(t('downloaded'));
      const local = (S.subs && S.subs[ytId]) || [];
      fillLangs(local.map(l => ({ lang: l, label: l })), lang);
      subOnline = false;
      await loadYtCues(lang);
      subSource.value = 'yt'; store.set('mp3cover:subsrc', 'yt'); rebuildCues();
    } catch (e) { subStatus(t('errorX', { e: e.message })); }
    $('#subDl').disabled = false;
  });
}

// ------------------------------------------------------------------ transcript panel (selectable text)
const subSource = $('#subSource');

function activeCues() {
  if (!S) return [];
  const subsMap = subSource.value.startsWith('tr:') ? (whisperTrs[subSource.value.slice(3)] || {}) : whisperSubs;
  const tr = view === 'tracks' && cur ? trackBy(cur) : null;
  if (subSource.value === 'yt') {
    if (tr) return tr.start == null ? [] : ytCues.filter(c => c[1] > tr.start && c[0] < tr.start + tr.duration).map(c => [Math.max(0, c[0] - tr.start), c[1] - tr.start, c[2]]);
    return ytCues;
  }
  // Real word times (Whisper) ride along as cue[3]; they are used only while they still match the text.
  const withWords = (d, offset) => d.segments.map((seg, k) => {
    const words = d.words && d.words[k];
    const ok = words && words.length && words.map(w => w[2]).join('').replace(/\s+/g, '') === String(seg[2]).replace(/\s+/g, '');
    const cue = [offset + seg[0], offset + seg[1], seg[2]];
    if (ok) cue.push(words.map(w => [offset + w[0], offset + w[1], String(w[2]).trim()]));
    return cue;
  });
  if (tr) return subsMap[tr.name] && subsMap[tr.name].segments ? withWords(subsMap[tr.name], 0) : [];
  const out = [];
  S.tracks.filter(x => x.start != null).sort((a, b) => a.start - b.start).forEach(x => {
    const d = subsMap[x.name];
    if (d) out.push(...withWords(d, x.start));
  });
  return out;
}

// ---- readable transcript exports
function transcriptChapters() {
  if (!S) return [];
  const track = view === 'tracks' && cur ? trackBy(cur) : null;
  if (subSource.value === 'yt') {
    if (!track) return ytChapters;
    if (track.start == null) return [];
    return ytChapters.filter(chapter => chapter.start >= track.start && chapter.start < track.start + track.duration)
      .map(chapter => ({ start: chapter.start - track.start, title: chapter.title }));
  }
  if (track) return track.chapters || [];
  return S.tracks.filter(track => track.start != null).flatMap(track =>
    (track.chapters || []).map(chapter => ({ start: track.start + chapter.start, title: chapter.title })));
}

function documentHeadingKey(text) {
  return String(text).normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
}

function documentChapterHeading(text) {
  return /^(?:cap[ií]tulo|chapter|kapitel)(?![\p{L}\p{N}])/iu.test(text);
}

function documentCapitalHeading(text) {
  const words = text.match(/\p{L}+/gu) || [];
  return words.length > 0 && text.split(/\s+/).length <= 50 && words.every(word => /^\p{Lu}/u.test(word));
}

function documentEndsParagraph(text) {
  return /\.[”’"'»)\]]*$/u.test(text);
}

function documentContextHeading(text, next) {
  return /^[“"'«¿¡(\[]*\p{Lu}/u.test(text) && !documentEndsParagraph(text)
    && text.split(/\s+/).length <= 50
    && /^(?:La|Los|Las|El|Lo|Un|Una|Unos|Unas)\b/u.test(next || '');
}

function documentEscape(text) {
  return text.replace(/[\\`*_[\]{}<>#|]/g, '\\$&');
}

function documentRoman(text) {
  return /^(?=[MDCLXVI]+$)M{0,3}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$/.test(text);
}

function documentAcronym(word) {
  const letters = word.match(/\p{L}/gu) || [];
  if (letters.length < 2 || documentRoman(word.replace(/\./g, ''))) return false;
  const parts = word.split(/[-‐‑]/u);
  if (parts.length > 1 && parts.every(documentRoman)) return false;
  const uppercase = text => text === text.toUpperCase() && text !== text.toLowerCase();
  return letters.every(uppercase) || (parts.length > 1 && parts.some(part => part.length > 1 && uppercase(part)));
}

function documentParagraph(text, markdown) {
  if (!markdown) return text;
  const words = /(?:\p{Lu}\.){2,}|\p{L}[\p{L}\p{N}]*(?:[-‐‑][\p{L}\p{N}]+)*/gu;
  let output = '', previous = 0;
  for (const match of text.matchAll(words)) {
    output += documentEscape(text.slice(previous, match.index));
    const word = documentEscape(match[0]);
    output += documentAcronym(match[0]) ? `*${word}*` : word;
    previous = match.index + match[0].length;
  }
  return output + documentEscape(text.slice(previous));
}

function transcriptDocument(cues, chapters, markdown) {
  const headings = [...chapters].sort((a, b) => a.start - b.start);
  const names = new Map(headings.map(chapter => [documentHeadingKey(chapter.title), chapter.title.replace(/\s+/g, ' ').trim()]));
  const units = [];
  for (const cue of [...cues].sort((a, b) => a[0] - b[0])) {
    let wrapped = [];
    const finish = () => {
      if (wrapped.length) units.push({ start: cue[0], text: wrapped.join(' ') });
      wrapped = [];
    };
    for (const raw of String(cue[2]).replace(/\r\n?/g, '\n').split('\n')) {
      const line = raw.replace(/\s+/g, ' ').trim();
      if (!line) { finish(); continue; }
      const chapter = names.get(documentHeadingKey(line));
      const level = chapter || documentChapterHeading(line) ? 1 : documentCapitalHeading(line) ? 3 : 0;
      if (level) { finish(); units.push({ start: cue[0], text: chapter || line, level }); }
      else { wrapped.push(line); if (documentEndsParagraph(line)) finish(); }
    }
    finish();
  }
  const blocks = [];
  let paragraph = '', chapterIndex = 0, currentHeading = null;
  const flush = () => {
    if (paragraph) blocks.push(documentParagraph(paragraph, markdown));
    paragraph = '';
  };
  const heading = (title, level, scheduled = false) => {
    const key = documentHeadingKey(title);
    if (level === 1 && !scheduled && key === currentHeading) return;
    flush();
    blocks.push((markdown ? '#'.repeat(level) + ' ' : '') + (markdown ? documentEscape(title) : title));
    if (level === 1) currentHeading = key;
  };
  units.forEach((unit, i) => {
    while (chapterIndex < headings.length && headings[chapterIndex].start <= unit.start) {
      heading(headings[chapterIndex++].title.replace(/\s+/g, ' ').trim(), 1, true);
    }
    const level = unit.level || (documentContextHeading(unit.text, units[i + 1]?.text) ? 3 : 0);
    if (level) {
      // A spoken heading can precede its estimated index time; consume it once.
      if (level === 1 && headings[chapterIndex]
          && documentHeadingKey(headings[chapterIndex].title) === documentHeadingKey(unit.text)) chapterIndex++;
      heading(unit.text, level); return;
    }
    // Soft hyphens are discretionary; literal hyphens remain part of the word.
    const join = /[-‐‑\u00ad]$/u.test(paragraph) ? '' : ' ';
    paragraph = paragraph.replace(/\u00ad$/u, '') + (paragraph ? join : '') + unit.text;
    if (documentEndsParagraph(unit.text)) flush();
  });
  flush();
  return blocks.length ? blocks.join('\n\n') + '\n' : '';
}

function downloadTranscript(format) {
  const text = transcriptDocument(activeCues(), transcriptChapters(), format === 'md');
  if (!text) return;
  const title = (view === 'tracks' && cur ? cur : subSource.value === 'yt' ? ytTitleText || ytId : S.folder) || 'transcript';
  const name = title.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_');
  const blob = new Blob([text], { type: `${format === 'md' ? 'text/markdown' : 'text/plain'};charset=utf-8` });
  const url = URL.createObjectURL(blob), link = document.createElement('a');
  link.href = url; link.download = `${name}_transcript.${format}`;
  document.body.appendChild(link); link.click(); link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function updateTranscriptExportLinks(cues) {
  const available = cues.some(cue => String(cue[2]).trim());
  ['#exportTxt', '#exportMd'].forEach(id => {
    const link = $(id);
    link.setAttribute('aria-disabled', String(!available));
    link.tabIndex = available ? 0 : -1;
  });
}

// ---- file editor modal
let editorDocument = null, editorMode = null, editorBusy = false;

function setEditorBusy(busy) {
  editorBusy = busy;
  $('#editorSave').disabled = busy || !editorDocument;
  $('#editorClose').disabled = busy;
  $('#editorTrack').disabled = busy;
  $('#editorText').readOnly = busy;
}

function editorHasChanges() {
  return editorDocument && $('#editorText').value !== editorDocument.text;
}

async function loadEditorSelection() {
  setEditorBusy(true);
  $('#editorError').textContent = '';
  try {
    const selected = $('#editorTrack').value;
    const request = { ...editorMode, name: selected || null };
    editorDocument = await call('/api/editor/read', request);
    $('#editorFile').textContent = editorDocument.kind === 'whisper' ? `${editorDocument.name}.srt` : editorDocument.file;
    $('#editorText').value = editorDocument.text;
    $('#editorHint').textContent = t(editorDocument.kind === 'whisper' ? 'editSrtHint'
      : editorDocument.kind === 'youtube' ? 'editVttHint' : editorDocument.kind === 'index' ? 'editIndexHint' : 'editChaptersHint');
  } catch (error) {
    editorDocument = null;
    $('#editorError').textContent = error.message;
  } finally { setEditorBusy(false); }
}

async function openFileEditor(kind, name = null) {
  if (!api || editorBusy) return;
  const options = kind === 'whisper' ? S.tracks.filter(track => track.subs) : kind === 'chapters' ? S.tracks : [];
  if ((kind === 'whisper' || kind === 'chapters') && !options.length) return;
  editorDocument = null;
  editorMode = { kind, project: S.project?.current || '', video: ytId, lang: $('#subLang').value };
  const select = $('#editorTrack'); select.textContent = '';
  options.forEach(track => select.add(new Option(track.title ? `${track.title} [${track.name}]` : track.name, track.name)));
  select.value = name || (view === 'tracks' && options.some(track => track.name === cur) ? cur : options[0]?.name) || '';
  $('#editorTrackRow').hidden = !options.length;
  $('#editorText').value = '';
  $('#fileEditor').showModal();
  await loadEditorSelection();
}

async function saveFileEditor() {
  if (!editorDocument || editorBusy) return;
  const documentToSave = { ...editorDocument, text: $('#editorText').value };
  setEditorBusy(true); $('#editorError').textContent = '';
  try {
    await withTaskSpinner('editorSave', () => call('/api/editor/save', documentToSave));
    $('#fileEditor').close('saved');
  } catch (error) { $('#editorError').textContent = error.message; }
  finally { setEditorBusy(false); }
}

function closeFileEditor() {
  if (editorBusy) return;
  if (editorHasChanges() && !confirm(t('discardEditor'))) return;
  $('#fileEditor').close('cancelled');
}

async function refreshEditedViews() {
  const rebuildCovers = editorMode?.kind === 'chapters' && $('#fileEditor').returnValue === 'saved';
  editorDocument = null; editorMode = null;
  try {
    S = await call('/api/state');
    await loadWhisperSubs();
    const lang = $('#subLang').value;
    if (ytId && lang && (S.subs?.[ytId] || []).includes(lang)) await loadYtCues(lang);
    cuesKey = '';
    render(); rebuildCues();
    if (rebuildCovers) rebuildCoversIfDirty();
  } catch (error) { $('#apiHint').textContent = error.message; }
}
// ---- file editor modal end

function rebuildCues() {
  const box = $('#transcript');
  box.hidden = !$('#subShow').checked; $('#nowCue').hidden = box.hidden; $('#subSearchRow').hidden = box.hidden; setNowCue('', '', '');
  subMatches = []; subPos = -1; updateHits();
  curCues = activeCues(); lastKey = ''; marked = []; cueEls = [];
  updateTranscriptExportLinks(curCues);
  $('#editSubs').disabled = !api || S.busy || (subSource.value === 'yt'
    ? !(ytId && (S.subs?.[ytId] || []).includes($('#subLang').value))
    : !(view === 'tracks' && cur ? trackBy(cur)?.subs : S.tracks.some(track => track.subs)));
  box.textContent = '';
  if (!curCues.length) {
    const p = document.createElement('div'); p.className = 'muted'; p.style.padding = '6px';
    p.textContent = view === 'tracks' ? t('noCuesView') : t(subSource.value === 'yt' ? 'noCuesYt' : 'noCuesWhisper');
    box.appendChild(p);
    updateHits();
    return;
  }
  const frag = document.createDocumentFragment();
  curCues.forEach((c, i) => {
    const row = document.createElement('div'); row.className = 'cue';
    const ts = document.createElement('button'); ts.className = 'ts'; ts.textContent = fmt(c[0]);
    ts.onclick = () => seekAxis(c[0]);
    const tx = document.createElement('span'); tx.className = 'tx'; tx.textContent = c[2];
    row.append(ts, tx); frag.appendChild(row); cueEls.push(row);
  });
  box.appendChild(frag);
  applySubSearch(true);
}

function seekAxis(seconds) {
  if (tab === 'yt') { if (yt && ytReady) { yt.seekTo(seconds, true); yt.playVideo(); } return; }
  v.currentTime = seconds; v.play().catch(() => {});
}

// ---- search in the subtitles: filter rows, highlight words, previous/next match
let subMatches = [], subPos = -1, searchTimer = null;
const subWords = () => norm($('#subSearch').value.trim()).split(/\s+/).filter(Boolean);

function highlightInto(el, text, words) {
  // Marca las palabras sin distinguir mayúsculas ni acentos, conservando el texto original.
  let nstr = '';
  const map = [];
  for (let i = 0; i < text.length; i++) for (const ch of norm(text[i])) { nstr += ch; map.push(i); }
  let ranges = [];
  words.forEach(w => { let from = 0, at; while ((at = nstr.indexOf(w, from)) !== -1) { ranges.push([map[at], map[at + w.length - 1] + 1]); from = at + w.length; } });
  ranges.sort((a, b) => a[0] - b[0]);
  const merged = [];
  ranges.forEach(r => { const last = merged[merged.length - 1]; if (last && r[0] <= last[1]) last[1] = Math.max(last[1], r[1]); else merged.push(r.slice()); });
  el.textContent = '';
  let pos = 0;
  merged.forEach(([s, e]) => {
    if (s > pos) el.append(document.createTextNode(text.slice(pos, s)));
    el.append(Object.assign(document.createElement('mark'), { textContent: text.slice(s, e) }));
    pos = e;
  });
  if (pos < text.length) el.append(document.createTextNode(text.slice(pos)));
}

function updateHits() {
  const n = subMatches.length, words = subWords();
  $('#subHits').textContent = !words.length ? '' : n ? `${subPos + 1} / ${n}` : t('noHits');
  $('#subPrev').disabled = $('#subNext').disabled = !n;
}

function applySubSearch(initial) {
  const words = subWords(), only = $('#subOnly').checked;
  subMatches = []; subPos = -1;
  curCues.forEach((c, i) => {
    const row = cueEls[i]; if (!row) return;
    row.classList.remove('hit');
    const text = row._n || (row._n = norm(c[2]));
    const ok = !words.length || words.every(w => text.includes(w));
    if (words.length && ok) subMatches.push(i);
    row.hidden = !!words.length && only && !ok;
    const tx = row.querySelector('.tx');
    if (words.length && ok) { highlightInto(tx, c[2], words); tx._hl = true; }
    else if (tx._hl) { tx.textContent = c[2]; tx._hl = false; }
  });
  if (subMatches.length) {   // primera coincidencia desde el punto actual de reproducción
    const now = currentTime() || 0;
    const at = subMatches.findIndex(i => curCues[i][1] > now);
    subPos = at === -1 ? 0 : at;
    markHit(false);
  }
  updateHits();
}

function markHit(seek) {
  cueEls.forEach(r => r.classList.remove('hit'));
  if (subPos < 0) return;
  const idx = subMatches[subPos], row = cueEls[idx];
  row.classList.add('hit');
  const box = $('#transcript');
  box.scrollTop = row.offsetTop - box.clientHeight / 2;
  if (seek) { const s = curCues[idx][0]; if (tab === 'yt') { if (yt && ytReady) yt.seekTo(s, true); } else v.currentTime = s; }
  updateHits();
}

function goHit(delta) {
  const n = subMatches.length;
  if (!n) return;
  subPos = subPos < 0 ? (delta > 0 ? 0 : n - 1) : (subPos + delta + n) % n;
  markHit(true);
}

function cueLocate(time) {
  // [activo, último que ya empezó] (el segundo sirve cuando se está entre dos subtítulos)
  let lo = 0, hi = curCues.length - 1, active = -1, last = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1, c = curCues[mid];
    if (time < c[0]) hi = mid - 1;
    else { last = mid; if (time < c[1]) { active = mid; break; } lo = mid + 1; }
  }
  return [active, last];
}

function setNowCue(prev, cur, next) {
  const ctx = $('#subCtx').checked;
  $('#cuePrev').textContent = ctx ? prev : '';
  $('#cueCur').textContent = cur;
  $('#cueNext').textContent = ctx ? next : '';
}

function tickCues(time) {
  if (time == null || !curCues.length || !cueEls.length) return;
  const [i, p] = cueLocate(time);
  const ctx = $('#subCtx').checked;
  const key = i + '|' + p + '|' + ctx;
  if (key === lastKey) return;
  lastKey = key;
  marked.forEach(el => el.classList.remove('now', 'near'));
  marked = [];
  const prev = i >= 0 ? i - 1 : p, next = i >= 0 ? i + 1 : p + 1;
  const mark = (k, cls) => { if (k >= 0 && k < cueEls.length) { cueEls[k].classList.add(cls); marked.push(cueEls[k]); } };
  mark(i, 'now');
  if (ctx) { mark(prev, 'near'); mark(next, 'near'); }
  setNowCue(prev >= 0 ? curCues[prev][2] : '', i >= 0 ? curCues[i][2] : '', next < curCues.length ? curCues[next][2] : '');
  const focus = i >= 0 ? i : p;
  if (focus < 0) return;
  const box = $('#transcript');
  const selecting = String(window.getSelection && window.getSelection()).length > 0;
  if (!box.matches(':hover') && !selecting && !cueEls[focus].hidden) box.scrollTop = cueEls[focus].offsetTop - box.clientHeight / 2;
}

// ------------------------------------------------------------------ render
function render() {
  $('#title').textContent = S.folder;
  document.title = S.folder + ' · ' + t('tracks').toLowerCase();
  const sel = $('#model');
  if (api && !sel.options.length) S.models.forEach(m => sel.add(new Option(m, m)));
  if (api) { if (![...sel.options].some(o => o.value === S.model)) sel.add(new Option(S.model, S.model)); sel.value = S.model; sel.disabled = !S.backend; }
  const wl = $('#wlang');
  if (api) {
    wl.textContent = '';
    S.languages.forEach(l => wl.add(new Option(l === 'auto' ? t('langAuto') : (LANG_NAMES[l] || l), l)));
    wl.value = S.lang; wl.disabled = false;
  }
  [$('#secs'), $('#secs2')].forEach(secs => { secs.disabled = !api; if (api && document.activeElement !== secs) secs.value = S.seconds; });
  $('#regenIndex').disabled = $('#editIndex').disabled = !api || S.busy;
  $('#editChapters').disabled = !api || S.busy || !S.tracks.length;
  $('#manualIndexNote').hidden = !S.index_manual;
  $('#fixChapters').disabled = !api || S.busy || !S.tracks.length;
  const o = S.index_opts || { title: true, filename: true, duration: true };
  $('#idxTitle').checked = o.title !== false; $('#idxName').checked = o.filename; $('#idxDur').checked = o.duration;
  $('#idxTitle').disabled = $('#idxName').disabled = $('#idxDur').disabled = !api;
  $('#coverTitles').checked = (S.cover_opts || {}).titles !== false; $('#coverTitles').disabled = !api;
  fillTrLangs(); syncTrOptions();
  $('#trGen').disabled = !api || S.busy || !S.tracks.length;
  $('#burnGen').disabled = !api || S.busy || !S.final || !S.tracks.some(track => track.subs);
  const links = $('#karaokeLinks'), kar = S.karaoke || { ass: [], burned: [] };
  links.textContent = '';
  [...kar.ass.map(file => [file, 'assLink']), ...kar.burned.map(file => [file, 'burnedLink'])].forEach(([file, key]) => {
    const a = Object.assign(document.createElement('a'), { href: encodeURI(file), textContent: `${t(key)} (${file})`, download: file });
    links.append(a, ' ');
  });
  $('#apiHint').textContent = api ? t('dragHint') : t('readOnly');
  ['sortTitle', 'sortFile', 'rebuild'].forEach(id => $('#' + id).disabled = !api);
  $('#retitleAll').disabled = !api || !S.backend;
  $('#genAll').disabled = $('#regenSubs').disabled = !api || !S.backend || !S.tracks.length;
  const empty = !S.tracks.length;
  document.querySelector('main').classList.toggle('empty', empty);
  $('#welcomeGo').disabled = $('#welcomeUrl').disabled = !api;
  if (empty && !api) $('#welcomeMsg').textContent = t('welcomeNoApi');
  $('#viewFull').parentElement.hidden = empty;
  $('#tabLocal').hidden = empty;
  if (empty && subSource.value === 'whisper') subSource.value = 'yt';
  if (empty && ytTitleText) $('#title').textContent = ytTitleText;
  $('#cleanedBanner').hidden = !S.cleaned;
  $('#clean').disabled = !api || !S.final || S.dirty || S.cleaned || !S.tracks.some(x => x.mp4 && !x.video);
  $('#revealFinal').disabled = !api || !S.final;
  $('#revealSrt').disabled = !api || !(S.srt && S.srt.file);
  $('#dirty').hidden = !(api && S.dirty);
  $('#indexText').value = S.index_text || '';
  const len = [...(S.index_text || '')].length, MAX = 5000;   // YouTube: 5000 caracteres en la descripción
  const cnt = $('#idxCount');
  cnt.textContent = t('idxCount', { n: len.toLocaleString(uiLang === 'en' ? 'en-US' : 'es-ES'), max: MAX });
  cnt.className = 'count ' + (len > MAX ? 'over' : len >= MAX * 0.9 ? 'warn' : 'ok');
  $('#idxCountHint').textContent = len > MAX ? t('idxOver', { n: len - MAX }) : len >= MAX * 0.9 ? t('idxNear', { max: MAX }) : '';
  const trLinks = $('#trSrtLinks');
  trLinks.textContent = '';
  (S.translated_srt || []).forEach(item => {
    const a = Object.assign(document.createElement('a'), { href: encodeURI(item.file), download: item.file, textContent: t('trSrtLink', { file: item.file }) });
    trLinks.append(a, ' ');
  });
  const srt = $('#srtLink');
  srt.hidden = !(S.srt && S.srt.file);
  if (!srt.hidden) { srt.href = encodeURI(S.srt.file); srt.textContent = t('srtLink', { file: S.srt.file, done: S.srt.done, total: S.srt.total }); }
  if (!v.getAttribute('src') && view === 'full' && tab === 'local') loadFinal(null, false);
  if (!ytId) {
    let saved = store.get(ytKey()) || S.yt_url || '';
    const found = api && S.subs ? Object.keys(S.subs)[0] : null;
    if (!saved && found) { saved = 'https://youtu.be/' + found; store.set(ytKey(), saved); }
    if (saved) { setYt(saved); setTab('yt'); }
  }
  $('#welcome').hidden = !(empty && !ytId);
  try { renderFolders(); } catch (e) { /* projectsInfo aún sin inicializar */ }
  $('#ytMp3').disabled = $('#ytMp4').disabled = !api || !ytId;
  $('#splitMp3').disabled = $('#splitMp4').disabled = !api || !ytId || !ytChapters.length;
  $('#playPause').disabled = !(S.final || S.tracks.some(x => x.mp4) || ytId);
  renderList();
  renderPdfCard();
  updateModeUI();
  const key = [view, cur, subSource.value, Object.keys(whisperSubs).length, Object.keys(whisperTrs).join(','), S.built_at, ytCues.length].join('|');
  if (key !== cuesKey) { cuesKey = key; rebuildCues(); }
}

function renderList() {
  const ACT_ICON = { actPlay: '▶', actRegen: '↻', actRename: '✎', actRetitle: '🎙' };
  const list = $('#list');
  list.textContent = '';
  S.tracks.forEach((tr, i) => {
    const li = document.createElement('li');
    li.dataset.name = tr.name;
    li.draggable = api && !filterActive();
    const mk = (txt, title, fn, dis, cls) => { const bt = Object.assign(document.createElement('button'), { textContent: txt, title, disabled: !!dis, className: ('icon ' + (cls || '')).trim() }); bt.setAttribute('aria-label', title); bt.onclick = fn; return bt; };
    const handle = Object.assign(document.createElement('span'), { className: 'handle', textContent: api ? '⋮⋮' : '' });
    const num = Object.assign(document.createElement('span'), { className: 'num', textContent: String(i + 1) });
    const tt = document.createElement('div'); tt.className = 'tt';
    const b = document.createElement('b');
    if (tr.video) b.append(Object.assign(document.createElement('span'), { className: 'tag', textContent: t('video') }));
    b.append(document.createTextNode(tr.title || t('untitled')));
    const sm = document.createElement('small'); sm.textContent = `${tr.start == null ? '—' : fmt(tr.start)} · [${tr.name}] · ${fmt(tr.duration)}` + (S.pdf && S.pdf.file && tr.page != null ? ` · p. ${tr.page}` : '');
    tt.append(b, sm);
    let chapters = null;
    if ((tr.chapters || []).length) {
      chapters = document.createElement('div'); chapters.className = 'chapter-list';
      tr.chapters.forEach(chapter => {
        const row = document.createElement('div'); row.className = 'chapter-row';
        const link = Object.assign(document.createElement('a'), { href: '#', className: 'chapter-link', draggable: false });
        link.append(Object.assign(document.createElement('span'), { className: 'chapter-time', textContent: fmt(chapter.start) }),
                    Object.assign(document.createElement('span'), { className: 'chapter-title', textContent: chapter.title }));
        link.onclick = event => { event.preventDefault(); event.stopPropagation(); playChapter(tr, chapter); };
        const controls = document.createElement('div'); controls.className = 'acts chapter-acts';
        const action = fn => event => { event.stopPropagation(); fn(); };
        controls.append(mk(ACT_ICON.actPlay, t('actPlay'), action(() => playChapter(tr, chapter)), false, 'play'));
        if (api) {
          const regenerate = mk(ACT_ICON.actRegen, t('actRegen'), action(() => chapterAction(tr, chapter, 'subs')), !S.backend);
          regenerate.dataset.taskKey = `chapter-subs:${tr.name}:${chapter.start}`;
          const rename = mk(ACT_ICON.actRename, t('actRename'), action(() => chapterAction(tr, chapter, 'rename')));
          rename.dataset.taskKey = `chapter-rename:${tr.name}:${chapter.start}`;
          const title = mk(ACT_ICON.actRetitle, t('actRetitle'), action(() => chapterAction(tr, chapter, 'retitle')), !S.backend);
          title.dataset.taskKey = `chapter-retitle:${tr.name}:${chapter.start}`;
          controls.append(regenerate, rename, title);
        }
        row.append(link, controls); chapters.appendChild(row);
      });
    }
    tt.onclick = () => playTrack(tr);
    const acts = document.createElement('div'); acts.className = 'acts';
    acts.append(mk(ACT_ICON.actPlay, t('actPlay'), () => playTrack(tr), false, 'play'));
    if (api) {
      const ccButton = mk(ACT_ICON.actRegen, t('actRegen'), () => startJob('/api/subs/track', { name: tr.name }), !S.backend, tr.subs ? 'has' : '');
      ccButton.dataset.taskKey = `subs-track:${tr.name}`; acts.append(ccButton);
      acts.append(mk(ACT_ICON.actRename, t('actRename'), () => editTitle(tr, b)));
      const retitleButton = mk(ACT_ICON.actRetitle, t('actRetitle'), e => retitle(tr, e.currentTarget), !S.backend);
      retitleButton.dataset.taskKey = `retitle:${tr.name}`; acts.append(retitleButton);
    }
    li.dataset.search = norm(`${tr.title || ''} ${tr.name} ${(tr.chapters || []).map(chapter => chapter.title).join(' ')}`); li.dataset.video = tr.video ? '1' : '';
    li.append(handle, num, tt, acts);
    if (chapters) li.appendChild(chapters);
    list.appendChild(li);
  });
  applyFilter();
  syncTaskSpinners();
}

// ---- track filter (text on title/file name + audio/video type)
const norm = s => String(s).normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();
const filterActive = () => $('#trackFilter').value.trim() !== '' || $('#trackType').value !== 'all';
function applyFilter() {
  const words = norm($('#trackFilter').value.trim()).split(/\s+/).filter(Boolean), type = $('#trackType').value;
  const items = [...$('#list').children].filter(li => li.tagName === 'LI');
  let shown = 0;
  items.forEach(li => {
    const ok = words.every(w => li.dataset.search.includes(w)) && (type === 'all' || (type === 'video') === !!li.dataset.video);
    li.hidden = !ok; if (ok) shown++;
    li.draggable = api && !filterActive();
  });
  $('#filterCount').textContent = filterActive() ? `${shown} / ${items.length}` : '';
  $('#apiHint').textContent = api ? (filterActive() ? t('filterNoDrag') : t('dragHint')) : t('readOnly');
  let msg = $('#list .nomatch');
  if (items.length && !shown) {
    if (!msg) { msg = Object.assign(document.createElement('li'), { className: 'nomatch muted' }); $('#list').appendChild(msg); }
    msg.textContent = t('noMatches');
  } else if (msg) msg.remove();
}
$('#trackFilter').oninput = applyFilter;
$('#trackFilter').onkeydown = e => { if (e.key === 'Escape') { e.target.value = ''; applyFilter(); } };
$('#trackType').onchange = applyFilter;

function editTitle(tr, node) {
  const input = Object.assign(document.createElement('input'), { type: 'text', className: 'edit', value: tr.title || '', maxLength: 150 });
  node.replaceWith(input);
  input.focus(); input.select();
  let done = false;
  const finish = async save => {
    if (done) return; done = true;
    if (save && input.value.trim() !== (tr.title || '')) {
      try { S = await call('/api/rename', { name: tr.name, title: input.value }); } catch (e) { alert(e.message); }
    }
    render();
  };
  input.onkeydown = e => { if (e.key === 'Enter') finish(true); else if (e.key === 'Escape') finish(false); };
  input.onblur = () => finish(true);
}

async function chapterAction(track, chapter, action) {
  const data = { action, name: track.name, chapter_start: chapter.start, revision: track.chapter_revision,
                 project: S.project?.current || '' };
  if (action === 'rename') {
    const title = prompt(t('rename'), chapter.title);
    if (title == null) return;
    data.title = title;
  }
  if (action === 'subs' && !confirm(t('regenChapterConfirm'))) return;
  await startJob('/api/chapter/action', data);
}

async function retitle(tr, btn) {
  return withTaskSpinner(`retitle:${tr.name}`, async () => {
    btn.disabled = true; btn.textContent = '…';
    try { S = await call('/api/retitle', { name: tr.name }); } catch (e) { alert(e.message); }
    render();
  });
}

async function saveOrder(order) {
  try { S = await call('/api/order', { order }); } catch (e) { alert(e.message); }
  render();
}

function sortBy(key) {
  sortBy.dir = sortBy.dir || { title: 1, file: 1 };
  const dir = sortBy.dir[key]; sortBy.dir[key] = -dir;
  const val = x => key === 'title' ? (x.title || x.name) : x.name;
  saveOrder([...S.tracks].sort((a, b) => dir * val(a).localeCompare(val(b), undefined, { numeric: true, sensitivity: 'base' })).map(x => x.name));
}

// Drag & drop reordering
const listEl = $('#list');
let dragging = null;
listEl.addEventListener('dragstart', e => {
  const row = e.target.closest('li');
  if (!row || !row.draggable) { e.preventDefault(); return; }
  dragging = row;
  dragging.classList.add('dragging'); e.dataTransfer.effectAllowed = 'move';
  e.dataTransfer.setData('text/plain', dragging.dataset.name);
});
listEl.addEventListener('dragover', e => {
  if (!dragging) return;
  e.preventDefault();
  const after = [...listEl.querySelectorAll('li:not(.dragging)')].find(li => { const r = li.getBoundingClientRect(); return e.clientY < r.top + r.height / 2; });
  if (after) listEl.insertBefore(dragging, after); else listEl.appendChild(dragging);
});
listEl.addEventListener('dragend', () => {
  if (!dragging) return;
  dragging.classList.remove('dragging'); dragging = null;
  const order = [...listEl.children].map(li => li.dataset.name);
  if (order.join('\n') !== S.tracks.map(x => x.name).join('\n')) saveOrder(order); else render();
});

// ---- pdf pages synced with the playing track
const PDFJS_BASE = 'https://cdn.jsdelivr.net/npm/pdfjs-dist@4.10.38/build/';
let pdfLib = null, pdfDoc = null, pdfDocName = '', pdfToken = 0, pdfKey = '', pdfViewed = null, pdfNow = '', pdfManualFor = '', pdfSaveTimer = 0;

// Leading digits of a media name are its book page; PDF page = media page + offset.
function pdfPageFor(track, offset, pages) {
  if (!track || track.page == null) return null;
  const real = track.page + offset;
  return { media: track.page, real, out: real < 1 || (pages > 0 && real > pages) };
}

async function pdfEnsure(name) {
  if (pdfDoc && pdfDocName === name) return pdfDoc;
  if (!pdfLib) {
    pdfLib = await import(PDFJS_BASE + 'pdf.min.mjs');
    // A cross-origin worker is blocked by browsers: load its source and run it from a blob URL.
    const worker = await (await fetch(PDFJS_BASE + 'pdf.worker.min.mjs')).text();
    pdfLib.GlobalWorkerOptions.workerSrc = URL.createObjectURL(new Blob([worker], { type: 'text/javascript' }));
  }
  pdfDoc = null; pdfDocName = '';
  const doc = await pdfLib.getDocument({ url: encodeURI(name) }).promise;
  pdfDoc = doc; pdfDocName = name;
  return doc;
}

async function pdfShowPage(n, mediaPage) {
  const token = ++pdfToken, info = $('#pdfInfo');
  $('#pdfStage').hidden = false;
  info.textContent = t('pdfLoading');
  try {
    const doc = await pdfEnsure(S.pdf.file);
    if (token !== pdfToken) return;
    const pages = doc.numPages, canvas = $('#pdfCanvas');
    if (n < 1 || n > pages) {
      canvas.getContext('2d').clearRect(0, 0, canvas.width, canvas.height);
      info.textContent = t('pdfOut', { real: n, pages });
      pdfViewed = null;
      return;
    }
    const page = await doc.getPage(n);
    if (token !== pdfToken) return;
    const width = $('.pdf-wrap').clientWidth || 600, base = page.getViewport({ scale: 1 });
    const viewport = page.getViewport({ scale: width / base.width * (window.devicePixelRatio || 1) });
    canvas.width = viewport.width; canvas.height = viewport.height;
    await page.render({ canvasContext: canvas.getContext('2d'), viewport }).promise;
    if (token !== pdfToken) return;
    pdfViewed = n;
    info.textContent = t('pdfInfo', { media: mediaPage == null ? '-' : mediaPage, real: n, pages });
  } catch (error) { if (token === pdfToken) info.textContent = t('pdfFailed', { e: error.message || error }); }
}

function syncPdf(nowName) {
  const o = S && S.pdf, stage = $('#pdfStage');
  pdfNow = nowName || '';
  if (!o || !o.file || !o.show) { if (!stage.hidden) stage.hidden = true; pdfKey = ''; return; }
  if (pdfManualFor && pdfManualFor !== pdfNow) pdfManualFor = '';   // changing track ends manual browsing
  if (pdfManualFor) return;
  const key = [o.file, o.offset, pdfNow].join('|');
  if (key === pdfKey) return;
  pdfKey = key;
  const track = pdfNow ? trackBy(pdfNow) : null;
  if (!track) { stage.hidden = false; if (pdfViewed == null) $('#pdfInfo').textContent = t('pdfPickTrack'); return; }
  const map = pdfPageFor(track, o.offset, pdfDoc && pdfDocName === o.file ? pdfDoc.numPages : 0);
  if (!map) { stage.hidden = false; $('#pdfInfo').textContent = t('pdfNoPage'); return; }
  pdfShowPage(map.real, map.media);
}

async function savePdf(data) {
  if (!api) return;
  try { S = await call('/api/settings', data); } catch (error) { alert(error.message); }
  pdfKey = ''; render();
}

function renderPdfCard() {
  const o = S.pdf || { files: [], file: '', show: false, offset: 0 }, sel = $('#pdfFile');
  $('#pdfCard').hidden = !o.files.length;
  const sig = o.files.join('\n');
  if (sel.dataset.sig !== sig) {
    sel.textContent = ''; sel.add(new Option(t('pdfNone'), ''));
    o.files.forEach(file => sel.add(new Option(file, file)));
    sel.size = Math.min(8, Math.max(3, o.files.length + 1)); sel.dataset.sig = sig;
  }
  sel.value = o.file; sel.disabled = !api;
  $('#pdfShow').checked = o.show; $('#pdfShow').disabled = !api || !o.file;
  $('#pdfControls').hidden = !o.file;
  $('#pdfEnrichRow').hidden = !o.file; $('#pdfEnrich').disabled = !api || !!S.busy || !o.file;
  $('#pdfEnrichInfo').textContent = o.file ? (o.yt_id ? t('pdfEnrichYt', { id: o.yt_id }) : t('pdfEnrichLocal')) : '';
  const made = $('#pdfEnrichedLinks'); made.textContent = '';
  (o.enriched || []).forEach(file => {
    made.append(Object.assign(document.createElement('a'), { href: encodeURI(file), target: '_blank', rel: 'noopener', textContent: t('pdfEnrichedLink', { file }) }), ' ');
  });
  if (document.activeElement !== $('#pdfOffset')) $('#pdfOffset').value = o.offset;
  syncPdf(pdfNow);
}

$('#pdfEnrich').onclick = () => startJob('/api/pdf/enrich', {});
$('#pdfFile').onchange = e => { pdfViewed = null; pdfManualFor = ''; savePdf({ pdf_file: e.target.value }); };
$('#pdfShow').onchange = async e => { await savePdf({ pdf_show: e.target.checked }); rebuildCoversIfDirty(); };
const setPdfOffset = value => {
  const offset = Math.max(-9999, Math.min(9999, parseInt(value, 10) || 0));
  $('#pdfOffset').value = offset;
  clearTimeout(pdfSaveTimer);
  pdfSaveTimer = setTimeout(() => { pdfManualFor = ''; savePdf({ pdf_offset: offset }); }, 250);
};
$('#pdfOffset').onchange = e => setPdfOffset(e.target.value);
$('#pdfOffsetMinus').onclick = () => setPdfOffset((parseInt($('#pdfOffset').value, 10) || 0) - 1);
$('#pdfOffsetPlus').onclick = () => setPdfOffset((parseInt($('#pdfOffset').value, 10) || 0) + 1);
const pdfBrowse = step => {
  if (!S.pdf || !S.pdf.file) return;
  const n = Math.max(1, (pdfViewed || 1) + step), track = pdfNow ? trackBy(pdfNow) : null;
  pdfManualFor = pdfNow;
  pdfShowPage(n, track ? track.page : null);
};
$('#pdfPrev').onclick = () => pdfBrowse(-1);
$('#pdfNext').onclick = () => pdfBrowse(1);
$('#pdfSyncHere').onclick = () => {
  const track = pdfNow ? trackBy(pdfNow) : null;
  if (!track || track.page == null || pdfViewed == null) { alert(t('pdfPickTrack')); return; }
  pdfManualFor = '';
  savePdf({ pdf_offset: pdfViewed - track.page });
};

// Highlight current track / cue while playing
setInterval(() => {
  if (!S) return;
  const time = currentTime();
  updateBadge(time);
  const nowName = view === 'tracks' && cur ? cur : (time != null && (trackAt(time) || {}).name);
  document.querySelectorAll('#list li').forEach(li => li.classList.toggle('now', li.dataset.name === nowName));
  syncPdf(nowName);
  if (nowName !== lastNow) {
    lastNow = nowName;
    const li = nowName && [...listEl.children].find(x => x.dataset.name === nowName);
    if (li && !listEl.matches(':hover')) listEl.scrollTop = li.offsetTop - listEl.clientHeight / 2 + li.clientHeight / 2;
  }
  if (tab === 'yt' && time != null && ytChapters.length) {
    let idx = -1;
    ytChapters.forEach((c, i) => { if (time >= c.start) idx = i; });
    if (idx !== lastChapter) {
      lastChapter = idx;
      const items = [...$('#chList').children];
      items.forEach((li, i) => li.classList.toggle('now', i === idx));
      const box = $('#chList');
      if (items[idx] && !box.matches(':hover')) box.scrollTop = items[idx].offsetTop - box.clientHeight / 2;
    }
  }
  updateTransport(time);
  updateSegButtons(time);
  saveSession(false);
  tickCues(time);
}, 250);

// ---- karaoke overlay: centred subtitle with the word being spoken highlighted
// Uses real Whisper word times (cue[3]) when present; otherwise words share each cue's duration by length.
let karaokeTimed = null, karaokeKey = '', karaokeSpans = [], karaokeWeights = [], karaokeTotal = 1;
function updateKaraoke(time) {
  const box = $('#karaoke');
  if (!$('#subOverlay').checked || time == null || !curCues.length) { box.hidden = true; return; }
  const [i] = cueLocate(time);
  if (i < 0) { box.hidden = true; return; }
  const cue = curCues[i], key = i + '|' + cue[2];
  if (key !== karaokeKey) {
    karaokeKey = key; box.textContent = '';
    const timed = cue[3] || null;
    karaokeTimed = timed;
    const words = timed ? timed.map(w => w[2]).filter(Boolean) : String(cue[2]).split(/\s+/).filter(Boolean);
    karaokeWeights = words.map(word => word.length + 1);
    karaokeTotal = karaokeWeights.reduce((a, b) => a + b, 0) || 1;
    karaokeSpans = words.map((word, k) => {
      const span = Object.assign(document.createElement('span'), { textContent: word });
      box.append(span); if (k < words.length - 1) box.append(' ');
      return span;
    });
  }
  if (karaokeTimed && karaokeTimed.filter(w => w[2]).length === karaokeSpans.length) {
    karaokeSpans.forEach((span, k) => {
      const [start, end] = karaokeTimed.filter(w => w[2])[k];
      const state = time >= end ? 'done' : time >= start ? 'cur' : '';
      if (span.className !== state) span.className = state;
    });
    box.hidden = false;
    return;
  }
  const progress = Math.min(1, Math.max(0, (time - cue[0]) / Math.max(0.1, cue[1] - cue[0]))) * karaokeTotal;
  let acc = 0;
  karaokeSpans.forEach((span, k) => {
    const state = progress >= acc + karaokeWeights[k] ? 'done' : progress >= acc ? 'cur' : '';
    if (span.className !== state) span.className = state;
    acc += karaokeWeights[k];
  });
  box.hidden = false;
}
let karaokeRunning = false;
function karaokeLoop() {
  if (!$('#subOverlay').checked) { karaokeRunning = false; $('#karaoke').hidden = true; return; }
  updateKaraoke(currentTime());
  requestAnimationFrame(karaokeLoop);
}
function startKaraoke() { if (!karaokeRunning && $('#subOverlay').checked) { karaokeRunning = true; karaokeLoop(); } }
$('#subOverlay').checked = store.get('mp3cover:subs:overlay') === '1';
$('#subOverlay').onchange = e => { store.set('mp3cover:subs:overlay', e.target.checked ? '1' : '0'); karaokeKey = ''; startKaraoke(); };
startKaraoke();

$('#coverTitles').onchange = async e => {
  try { S = await call('/api/settings', { cover_titles: e.target.checked }); } catch (err) { alert(err.message); }
  render();
};
$('#jobStop').onclick = async () => {
  $('#jobStop').disabled = true; $('#jobLine').textContent = t('jobStopping');
  try { await call('/api/job/cancel', {}); } catch (e) { alert(e.message); }
  pollStatus();
};
$('#burnGen').onclick = () => {
  if (!confirm(t('burnConfirm'))) return;
  const lang = subSource.value.startsWith('tr:') ? subSource.value.slice(3) : '';
  startJob('/api/karaoke/burn', { lang });
};
$('#trEngine').value = store.get('mp3cover:trengine') || 'argos';
$('#trLang').onchange = e => store.set('mp3cover:trlang', e.target.value);
$('#trGen').onclick = () => {
  if (!S.tracks.some(track => track.subs)) { alert(t('noTracksForTr')); return; }
  store.set('mp3cover:trlang', $('#trLang').value);
  store.set('mp3cover:trengine', $('#trEngine').value);
  startJob('/api/subs/translate', { lang: $('#trLang').value, engine: $('#trEngine').value });
};

// ------------------------------------------------------------------ wiring
$('#viewFull').onclick = () => setView('full');
$('#viewTracks').onclick = () => setView('tracks');
$('#tabLocal').onclick = () => setTab('local');
$('#tabYt').onclick = () => setTab('yt');
$('#skipBack').onclick = () => skip(-1);
$('#skipFwd').onclick = () => skip(1);
// Playback speed: local video and YouTube player. A new <video> source resets playbackRate, so it is re-applied.
let speed = Number(store.get('mp3cover:speed')) || 1;
function applySpeed() {
  v.defaultPlaybackRate = speed; v.playbackRate = speed; v.preservesPitch = true;
  if (yt && ytReady && yt.setPlaybackRate) {
    try {
      const rates = yt.getAvailablePlaybackRates ? yt.getAvailablePlaybackRates() : [];
      const best = rates.length ? rates.reduce((a, b) => Math.abs(b - speed) < Math.abs(a - speed) ? b : a) : speed;
      if (yt.getPlaybackRate() !== best) yt.setPlaybackRate(best);
    } catch (e) { /* player not ready yet */ }
  }
}
$('#speed').value = String(speed);
$('#speed').onchange = e => { speed = Number(e.target.value) || 1; store.set('mp3cover:speed', String(speed)); applySpeed(); };
['loadstart', 'loadedmetadata'].forEach(ev => v.addEventListener(ev, applySpeed));
applySpeed();
$('#skip').value = store.get('mp3cover:skip') || '5';
$('#skip').onchange = e => store.set('mp3cover:skip', e.target.value);
$('#sortTitle').onclick = () => sortBy('title');
$('#sortFile').onclick = () => sortBy('file');
$('#rebuild').onclick = () => startJob('/api/rebuild', {});
$('#editSubs').onclick = () => openFileEditor(subSource.value === 'yt' ? 'youtube' : 'whisper', view === 'tracks' ? cur : null);
$('#editIndex').onclick = () => openFileEditor('index');
$('#editChapters').onclick = () => openFileEditor('chapters');
$('#editorSave').onclick = saveFileEditor;
$('#editorClose').onclick = closeFileEditor;
$('#editorTrack').onchange = async () => {
  if (editorHasChanges() && !confirm(t('discardEditor'))) { $('#editorTrack').value = editorDocument.name; return; }
  await loadEditorSelection();
};
$('#fileEditor').addEventListener('cancel', event => { event.preventDefault(); closeFileEditor(); });
$('#fileEditor').addEventListener('close', refreshEditedViews);
$('#exportTxt').onclick = event => { event.preventDefault(); downloadTranscript('txt'); };
$('#exportMd').onclick = event => { event.preventDefault(); downloadTranscript('md'); };
$('#genAll').onclick = e => startJob('/api/subs/all', { force: e.shiftKey });
$('#regenSubs').onclick = () => { if (confirm(t('regenSubsConfirm'))) startJob('/api/subs/all', { force: true }, 'regenSubs'); };
async function applyYtUrl(url, msgEl) {
  url = url.trim();
  if (!parseYt(url)) { msgEl.textContent = t('invalidUrl'); return; }
  store.set(ytKey(), url);
  if (api) { try { S = await call('/api/settings', { youtube_url: url }); } catch (e) { msgEl.textContent = e.message; return; } }
  setYt(url); setTab('yt'); msgEl.textContent = t('urlSaved');
  render();
}
$('#ytSave').onclick = () => applyYtUrl($('#ytUrl').value, $('#ytHint'));
$('#welcomeGo').onclick = () => applyYtUrl($('#welcomeUrl').value, $('#welcomeMsg'));
$('#welcomeUrl').onkeydown = e => { if (e.key === 'Enter') $('#welcomeGo').click(); };
$('#ytMp3').onclick = () => { if (ytId) startJob('/api/yt/mp3', { url: ytUrl() }); };
$('#ytMp4').onclick = () => { if (ytId) startJob('/api/yt/mp4', { url: ytUrl() }); };
const splitBy = kind => {
  if (!ytId || !ytChapters.length) return;
  if (!confirm(t('splitConfirm', { n: ytChapters.length, kind: kind.toUpperCase(), reenc: kind === 'mp4' ? t('splitReenc') : '' }))) return;
  startJob('/api/yt/split', { url: ytUrl(), kind });
};
$('#splitMp3').onclick = () => splitBy('mp3');
$('#splitMp4').onclick = () => splitBy('mp4');
$('#ytClear').onclick = async () => {
  store.del(ytKey()); ytTitleText = ''; setChapters([], '');
  if (api) { try { S = await call('/api/settings', { youtube_url: '' }); } catch (e) { /* keep going */ } }
  setYt(''); $('#ytHint').textContent = t('urlRemoved'); render();
};
$('#copy').onclick = async () => {
  const ta = $('#indexText');
  try { await navigator.clipboard.writeText(ta.value); } catch (e) { ta.select(); document.execCommand('copy'); }
  $('#copied').textContent = t('copied'); setTimeout(() => $('#copied').textContent = '', 1500);
};
$('#subOnly').checked = store.get('mp3cover:subs:only') !== '0';
$('#subOnly').onchange = e => { store.set('mp3cover:subs:only', e.target.checked ? '1' : '0'); applySubSearch(); };
$('#subSearch').oninput = () => { clearTimeout(searchTimer); searchTimer = setTimeout(applySubSearch, 150); };
$('#subSearch').onkeydown = e => {
  if (e.key === 'Enter') { e.preventDefault(); clearTimeout(searchTimer); applySubSearch(); goHit(e.shiftKey ? -1 : 1); }
  else if (e.key === 'Escape') { e.target.value = ''; applySubSearch(); }
};
$('#subNext').onclick = () => goHit(1);
$('#subPrev').onclick = () => goHit(-1);
$('#subCtx').checked = store.get('mp3cover:subs:ctx') !== '0';
$('#subCtx').onchange = e => { store.set('mp3cover:subs:ctx', e.target.checked ? '1' : '0'); lastKey = ''; tickCues(currentTime()); };
$('#subShow').checked = store.get('mp3cover:subs:show') !== '0';
$('#subShow').onchange = e => { store.set('mp3cover:subs:show', e.target.checked ? '1' : '0'); $('#transcript').hidden = !e.target.checked; $('#nowCue').hidden = !e.target.checked; $('#subSearchRow').hidden = !e.target.checked; };
subSource.value = store.get('mp3cover:subsrc') || 'whisper';
subSource.onchange = () => { store.set('mp3cover:subsrc', subSource.value); rebuildCues(); };
$('#subDetect').onclick = detectSubs;
$('#subDl').onclick = downloadSubs;
$('#subLang').onchange = async e => { if (!subOnline) await loadYtCues(e.target.value); };
$('#model').onchange = async e => {
  try { S = await call('/api/model', { model: e.target.value }); } catch (err) { alert(err.message); }
  render(); pollStatus();
};
$('#wlang').onchange = async e => {
  try { S = await call('/api/settings', { lang: e.target.value }); } catch (err) { alert(err.message); }
  render();
};
const onSecs = async e => {
  try { S = await call('/api/settings', { seconds: Number(e.target.value) }); } catch (err) { alert(err.message); }
  render();
};
$('#secs').onchange = onSecs;
$('#secs2').onchange = onSecs;
let idxSeq = 0;
const onIdxOpt = async () => {
  const mine = ++idxSeq;  // si hay varios clics seguidos, solo cuenta la última respuesta
  try {
    const s = await call('/api/settings', { index_title: $('#idxTitle').checked, index_filename: $('#idxName').checked, index_duration: $('#idxDur').checked });
    if (mine === idxSeq) S = s; else return;
  } catch (err) { alert(err.message); }
  render();
};
$('#idxTitle').onchange = onIdxOpt;
$('#idxName').onchange = onIdxOpt;
$('#idxDur').onchange = onIdxOpt;
$('#fixChapters').onclick = async () => {
  if (!confirm(t('fixChaptersConfirm'))) return;
  await startJob('/api/index/chapters', {});
};
$('#regenIndex').onclick = async () => {
  if (!confirm(t('regenConfirm', { n: S.tracks.length, s: Number($('#secs2').value) || S.seconds }))) return;
  await startJob('/api/index/regenerate', { seconds: Number($('#secs2').value) || S.seconds });
};
$('#retitleAll').onclick = async () => {
  if (!confirm(t('confirmRetitle', { n: S.tracks.length, s: S.seconds, m: S.model }))) return;
  return withTaskSpinner('retitleAll', async () => {
    const btn = $('#retitleAll'); btn.disabled = true;
    for (const [i, tr] of S.tracks.entries()) {
      $('#apiHint').textContent = t('transcribing', { i: i + 1, n: S.tracks.length });
      try { S = await call('/api/retitle', { name: tr.name }); } catch (e) { alert(e.message); break; }
      renderList();
    }
    btn.disabled = false; render();
  });
};
$('#uiLang').onchange = e => { uiLang = e.target.value; store.set('mp3cover:ui', uiLang); applyI18n(); if (S) { render(); rebuildCues(); setChapters(ytChapters, ytChaptersSource); loadProjects(); } };
$('#theme').onclick = () => { const order = ['auto', 'light', 'dark']; const cur2 = store.get('mp3cover:theme') || 'auto'; store.set('mp3cover:theme', order[(order.indexOf(cur2) + 1) % 3]); applyTheme(); };

$('#prevTrack').onclick = () => gotoSeg(-1);
$('#nextTrack').onclick = () => gotoSeg(1);
v.addEventListener('pause', () => saveSession(true));
document.addEventListener('visibilitychange', () => { if (document.hidden) saveSession(true); });
window.addEventListener('pagehide', () => saveSession(true));
$('#playPause').onclick = playPause;
$('#stop').onclick = stopPlayback;
$('#clean').onclick = async () => {
  const n = S.tracks.filter(x => x.mp4 && !x.video).length + S.tracks.filter(x => x.video && x.mp4).length;
  if (!confirm(t('cleanConfirm', { n, final: S.final }))) return;
  const pos = trackAt(v.currentTime), wasTracks = view === 'tracks';
  try { S = await call('/api/clean', {}); } catch (e) { alert(e.message); return; }
  if (wasTracks) { view = 'full'; cur = null; loadFinal(null, false); }
  v.removeAttribute('src'); loadFinal(null, false);
  render();
};
const reveal = async what => { try { await call('/api/reveal', { what }); } catch (e) { alert(e.message); } };
$('#revealFinal').onclick = () => reveal('final');
$('#revealSrt').onclick = () => reveal('srt');
const copyText = async (text, el) => {
  try { await navigator.clipboard.writeText(text); } catch (e) { const ta = document.createElement('textarea'); ta.value = text; document.body.appendChild(ta); ta.select(); document.execCommand('copy'); ta.remove(); }
  el.textContent = t('copied'); setTimeout(() => el.textContent = '', 1500);
};
$('#copyTitle').onclick = () => copyText(S.folder, $('#copied2'));
$('#copyDesc').onclick = () => copyText(S.index_text || '', $('#copied2'));

// ------------------------------------------------------------------ projects + uploads
let projectsInfo = null;
async function loadProjects() {
  const sel = $('#project');
  if (!api) { sel.disabled = true; return; }
  try { projectsInfo = await call('/api/projects'); } catch (e) { return; }
  sel.textContent = '';
  projectsInfo.projects.forEach(p => sel.add(new Option(`${p.id === '' ? '● ' : ''}${p.name} (${p.tracks})`, p.id)));
  sel.add(new Option(t('newProject'), '__new__'));
  sel.value = projectsInfo.current;
  sel.disabled = false;
  renderFolders();
}
function renderFolders() {
  const box = $('#welcomeFolders'), ul = $('#folderList');
  const items = projectsInfo ? projectsInfo.projects.filter(p => p.id !== projectsInfo.current && p.tracks > 0) : [];
  box.hidden = !items.length;
  ul.textContent = '';
  items.forEach(p => {
    const li = document.createElement('li');
    li.style.cssText = 'display:flex;gap:8px;align-items:center;padding:4px 0;border-top:1px solid var(--line)';
    const name = document.createElement('span');
    name.style.flex = '1';
    name.textContent = `${p.id === '' ? '● ' : ''}${p.name} · ${t('folderTracks', { n: p.tracks })}${p.processed ? ' · ' + t('folderDone') : ''}`;
    const btn = document.createElement('button');
    btn.textContent = t(p.processed ? 'folderReopen' : 'folderOpen');
    btn.onclick = async () => {
      try { await call('/api/project/switch', { project: p.id }); location.reload(); }
      catch (err) { alert(err.message); }
    };
    li.append(name, btn);
    ul.append(li);
  });
}
$('#project').onchange = async e => {
  const value = e.target.value;
  if (value === '__new__') { e.target.value = projectsInfo ? projectsInfo.current : ''; openNewDialog(); return; }
  try { await call('/api/project/switch', { project: value }); location.reload(); }
  catch (err) { alert(err.message); e.target.value = projectsInfo ? projectsInfo.current : ''; }
};

function uploadFile(file, onProgress) {
  return new Promise((resolve, reject) => {
    const x = new XMLHttpRequest();
    x.open('POST', '/api/upload?name=' + encodeURIComponent(file.name));
    x.setRequestHeader('X-Requested-By', 'mp3cover'); x.setRequestHeader('X-Lang', uiLang);
    x.setRequestHeader('Content-Type', 'application/octet-stream');
    x.upload.onprogress = ev => { if (ev.lengthComputable && onProgress) onProgress(ev.loaded / ev.total); };
    x.onload = () => { let j = {}; try { j = JSON.parse(x.responseText); } catch (e) {} if (x.status < 300) resolve(j); else reject(new Error(j.error || x.status)); };
    x.onerror = () => reject(new Error('Network error'));
    x.send(file);
  });
}

const isMedia = f => /\.(mp3|mp4|mov)$/i.test(f.name);
function bindDrop(zone, input, onFiles) {
  zone.onclick = () => input.click();
  zone.onkeydown = e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); input.click(); } };
  zone.ondragover = e => { e.preventDefault(); zone.classList.add('over'); };
  zone.ondragleave = () => zone.classList.remove('over');
  zone.ondrop = e => { e.preventDefault(); zone.classList.remove('over'); onFiles([...e.dataTransfer.files]); };
  input.onchange = () => { onFiles([...input.files]); input.value = ''; };
}

// Welcome card (empty project): upload straight into the current project
bindDrop($('#welcomeDrop'), $('#welcomeFiles'), async files => {
  const media = files.filter(isMedia), msg = $('#welcomeMsg');
  if (!media.length) { msg.textContent = t('npWrongType'); return; }
  try {
    for (const [i, f] of media.entries()) {
      msg.textContent = t('npUploading', { i: i + 1, n: media.length, file: f.name });
      await uploadFile(f, frac => { msg.textContent = t('npUploading', { i: i + 1, n: media.length, file: f.name }) + ' · ' + Math.round(frac * 100) + '%'; });
    }
    S = await call('/api/state'); await loadProjects(); render();
    msg.textContent = '';
    startJob('/api/rebuild', {});
  } catch (e) { msg.textContent = e.message; }
});

// New project dialog
const dlg = $('#newDlg');
let npFiles = [];
function renderNpList() {
  const ul = $('#npList'); ul.textContent = '';
  npFiles.forEach((f, i) => {
    const li = document.createElement('li');
    li.append(Object.assign(document.createElement('span'), { textContent: `${f.name} (${(f.size / 1048576).toFixed(1)} MB)` }));
    const rm = Object.assign(document.createElement('button'), { textContent: '×', title: 'Remove' });
    rm.onclick = () => { npFiles.splice(i, 1); renderNpList(); };
    li.append(rm); ul.appendChild(li);
  });
}
function openNewDialog() {
  npFiles = []; renderNpList();
  $('#npName').value = ''; $('#npUrl').value = ''; $('#npMsg').textContent = ''; $('#npBar').hidden = true;
  $('#npCreate').disabled = $('#npCancel').disabled = false;
  $('#npMp3').checked = true; $('#npMp4').checked = false;
  $('#npFolder').textContent = t('npFolder', { root: (projectsInfo && projectsInfo.root) || (S && S.folder) || '' });
  dlg.showModal();
}
bindDrop($('#npDrop'), $('#npFiles'), files => {
  const bad = files.filter(f => !isMedia(f));
  npFiles.push(...files.filter(isMedia)); renderNpList();
  $('#npMsg').textContent = bad.length ? t('npWrongType') : '';
});
$('#npCancel').onclick = () => dlg.close();
$('#npCreate').onclick = async () => {
  const url = $('#npUrl').value.trim(), msg = $('#npMsg');
  if (url && !parseYt(url)) { msg.textContent = t('invalidUrl'); return; }
  if (!npFiles.length && !url) { msg.textContent = t('npNeed'); return; }
  // Sin nombre: con archivos, el del primero; con solo URL, lo pone el servidor (título del vídeo).
  const name = $('#npName').value.trim() || (npFiles[0] ? npFiles[0].name.replace(/\.[^.]+$/, '') : '');
  return withTaskSpinner('npCreate', async () => {
    $('#npCreate').disabled = $('#npCancel').disabled = true;
    const bar = $('#npBar'), fill = $('#npFill'); bar.hidden = false; fill.style.width = '0%';
    try {
      msg.textContent = t('npCreating');
      await call('/api/project/new', { name, url });
      for (const [i, f] of npFiles.entries()) {
        msg.textContent = t('npUploading', { i: i + 1, n: npFiles.length, file: f.name });
        await uploadFile(f, frac => { fill.style.width = Math.round((i + frac) / npFiles.length * 100) + '%'; });
      }
      if (url) await call('/api/settings', { youtube_url: url });
      const kinds = url ? ['mp3', 'mp4'].filter(k => $('#np' + k[0].toUpperCase() + k.slice(1)).checked) : [];
      if (kinds.length) { msg.textContent = t('npFetching'); await call('/api/yt/fetch', { url, kinds, process: $('#npAuto').checked }); }
      else if (npFiles.length && $('#npAuto').checked) await call('/api/rebuild', {});
      dlg.close(); location.reload();
    } catch (e) { msg.textContent = e.message; $('#npCreate').disabled = $('#npCancel').disabled = false; }
  });
};

applyI18n();
applyTheme();
load().then(loadProjects);
</script>
</body>
</html>
HTMLEOF
}

write_app_files() {
    emit_python | write_if_changed "$APP_PY"
    # index.html solo se crea si no existe. Excepción: un visor generado por una
    # versión anterior de este script (sin la marca actual) se actualiza, dejando
    # copia en index.html.bak. Un index.html ajeno nunca se toca (salvo --regen-html).
    if [ ! -f index.html ]; then
        emit_html | write_if_changed index.html
        echo "Visor creado: $PWD/index.html"
    elif [ "$REGEN_HTML" = "1" ] || { ! grep -q "$VIEWER_MARK" index.html && grep -q "X-Requested-By.*mp3cover" index.html; }; then
        cp -f index.html index.html.bak
        emit_html | write_if_changed index.html
        echo "Visor actualizado: $PWD/index.html (copia anterior en index.html.bak)"
    fi
}

# ------------------------------------------------------------------- utilidades
format_seconds() {
    local total="${1%.*}" h m s
    total=${total:-0}
    h=$((total / 3600)); m=$(((total % 3600) / 60)); s=$((total % 60))
    printf '%02d:%02d:%02d' "$h" "$m" "$s"
}

format_chapter_duration() {
    # Formato compacto apto para añadir al título: 8:03 o 1:08:03.
    local total="${1%.*}" h m s
    total=${total:-0}
    h=$((total / 3600)); m=$(((total % 3600) / 60)); s=$((total % 60))
    if [ "$h" -gt 0 ]; then
        printf '%d:%02d:%02d' "$h" "$m" "$s"
    else
        printf '%d:%02d' "$m" "$s"
    fi
}

title_with_duration() {
    # No duplica una duración que el TXT ya incluya al final del título.
    local title="$1" duration="$2"
    if printf '%s\n' "$title" | grep -Eq '\([0-9]+:[0-9]{2}(:[0-9]{2})?\)[[:space:]]*$'; then
        printf '%s\n' "$title"
    else
        printf '%s (%s)\n' "$title" "$(format_chapter_duration "$duration")"
    fi
}

run_ffmpeg_with_progress() {
    # Uso: run_ffmpeg_with_progress DURACION_ETIQUETA "texto" ffmpeg ...
    # ffmpeg escribe periódicamente out_time_us; se transforma en porcentaje.
    local total_duration="$1" label="$2" progress_file encoded_us encoded_seconds percent current pid status=0
    shift 2
    progress_file="${TMPDIR:-/tmp}/ffmpeg-progress.$$.txt"
    rm -f "$progress_file"
    "$@" -progress "$progress_file" -nostats &
    pid=$!
    if [ -t 1 ]; then
        printf '\r%s:   0%%  00:00:00 / %s' "$label" "$(format_seconds "$total_duration")"
    else
        printf '%s:   0%%  00:00:00 / %s\n' "$label" "$(format_seconds "$total_duration")"
    fi

    while kill -0 "$pid" 2>/dev/null; do
        if [ -r "$progress_file" ]; then
            encoded_us=$(awk -F= '/^out_time_us=/{value=$2} END {print value+0}' "$progress_file")
            encoded_seconds=$(awk -v value="$encoded_us" 'BEGIN { printf "%.0f", value / 1000000 }')
            percent=$(awk -v current="$encoded_seconds" -v total="$total_duration" 'BEGIN { if (total > 0) { p=int(current * 100 / total); if (p > 99) p=99; print p } else print 0 }')
            current=$(format_seconds "$encoded_seconds")
            if [ -n "$PROGRESS_FILE" ]; then
                progress_set "$(awk -v s="$UNIT_PCT_START" -v w="$UNIT_PCT_SPAN" -v p="$percent" 'BEGIN { printf "%.1f", s + w * p / 100 }')" \
                    "$PROGRESS_PHASE" "$PROGRESS_DETAIL (${percent}%)"
            fi
            if [ -t 1 ]; then
                printf '\r%s: %3s%%  %s / %s' "$label" "$percent" "$current" "$(format_seconds "$total_duration")"
            else
                printf '%s: %3s%%  %s / %s\n' "$label" "$percent" "$current" "$(format_seconds "$total_duration")"
            fi
        fi
        sleep 1
    done
    wait "$pid" || status=$?
    rm -f "$progress_file"
    if [ "$status" -eq 0 ]; then
        if [ -t 1 ]; then
            printf '\r%s: 100%%  %s / %s\n' "$label" "$(format_seconds "$total_duration")" "$(format_seconds "$total_duration")"
        else
            printf '%s: 100%%  %s / %s\n' "$label" "$(format_seconds "$total_duration")" "$(format_seconds "$total_duration")"
        fi
    fi
    return "$status"
}

find_cover() {
    local input="$1" directory candidate
    directory=$(dirname "$input")
    local root="${MP3COVER_ROOT:-.}"   # en un proyecto (subcarpeta) también vale la portada de la carpeta raíz
    for candidate in "$directory/cover.jpg" "$directory/cover.jpeg" "$directory/cover.png" \
                     "cover.jpg" "cover.jpeg" "cover.png" \
                     "$root/cover.jpg" "$root/cover.jpeg" "$root/cover.png" "$DEFAULT_COVER"; do
        if [ -f "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
    done
    # Último recurso: la portada incrustada en este script (se extrae una sola vez).
    embedded_cover
}

emit_cover_b64() {
cat <<'COVEREOF'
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
XwEzQ4jocLfaGgAAAABJRU5ErkJggg==
COVEREOF
}

embedded_cover() {
    local target="$APP_HOME/default-cover.png"
    if [ ! -s "$target" ]; then
        mkdir -p "$APP_HOME"
        emit_cover_b64 | "$PY" -c 'import base64, sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.read()))' > "$target.tmp" \
            && mv -f "$target.tmp" "$target" || die "No se pudo extraer la portada incrustada."
        echo "Aviso: no se encontró cover.jpg/png ni $DEFAULT_COVER; se usa la portada incrustada en el script ($target)." >&2
    fi
    printf '%s\n' "$target"
}

time_to_seconds() {
    local timestamp="$1" h=0 m=0 s=0 old_ifs="$IFS"
    IFS=:; set -- $timestamp; IFS="$old_ifs"
    case $# in
        2) m=$1; s=$2 ;;
        3) h=$1; m=$2; s=$3 ;;
        *) die "Marca de tiempo no válida: $timestamp" ;;
    esac
    printf '%d\n' "$((10#$h * 3600 + 10#$m * 60 + 10#$s))"
}

wrap_title() {
    # Evita que los títulos largos se salgan del recuadro inferior.
    local title="$1" word line="" result=""
    for word in $title; do
        if [ -z "$line" ]; then line="$word"
        elif [ $((${#line} + ${#word} + 1)) -le 43 ]; then line="$line $word"
        else result="${result}${line}"$'\n'; line="$word"
        fi
    done
    printf '%s\n' "${result}${line}"
}

# ---------------------------------------------------------------------- vídeo
make_cover() {
    # $1: PNG de salida; $2: título de capítulo opcional; $3: portada base.
    # La cabecera (título Whisper, [nombre], duración) sale de $HEADER_FILE.
    local output="$1" title="$2" source="$3" title_file=""
    if [ -n "$title" ]; then
        title_file="${output%.png}.title.txt"
        wrap_title "$title" > "$title_file"
    fi
    # Se usa Pillow en lugar de drawtext: algunas instalaciones de ffmpeg (como
    # la de macOS) no compilan ese filtro. El título se lee desde un archivo para
    # conservar comillas y caracteres Unicode sin escaparlos.
    COVER_TITLES_ENV="$(cover_titles)" "$PY" - "$source" "$output" "$FONT_FILE" "$title_file" "$HEADER_FILE" <<'PY'
import os
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont
import sys
import textwrap

source, output, font_path, title_path, header_path = sys.argv[1:]
width, height = 1280, 720
image = Image.open(source).convert("RGBA")
image.thumbnail((width, height), Image.Resampling.LANCZOS)
canvas = Image.new("RGBA", (width, height), "black")
canvas.alpha_composite(image, ((width - image.width) // 2, (height - image.height) // 2))

show_titles = os.environ.get("COVER_TITLES_ENV", "1") != "0"
chapter_title = Path(title_path).read_text(encoding="utf-8").strip() if title_path else ""

if header_path and show_titles:
    # Cabecera de la pista: título (Whisper), [nombre de archivo] y duración.
    # Con título de capítulo va arriba y más pequeña; sin él, centrada.
    lines = (Path(header_path).read_text(encoding="utf-8").split("\n") + ["", "", ""])[:3]
    track_title, track_name, track_duration = [line.strip() for line in lines]
    parts = []
    if track_title:
        parts += textwrap.wrap(track_title, 44)
    if track_name:
        parts += textwrap.wrap(track_name, 44, break_long_words=True)
    if track_duration:
        parts.append(track_duration)
    if parts:
        header = "\n".join(parts)
        draw = ImageDraw.Draw(canvas, "RGBA")
        font = ImageFont.truetype(font_path, 34 if chapter_title else 44)
        spacing = 10
        left, top, right, bottom = draw.multiline_textbbox((0, 0), header, font=font, spacing=spacing, align="center")
        text_width, text_height = right - left, bottom - top
        padding_x, padding_y = 36, 24
        x = (width - text_width) // 2
        y = 36 + padding_y if chapter_title else (height - text_height) // 2
        draw.rounded_rectangle((x - padding_x, y - padding_y, x + text_width + padding_x, y + text_height + padding_y), radius=16, fill=(0, 0, 0, 192))
        draw.multiline_text((x, y), header, font=font, fill="white", spacing=spacing, align="center")

if title_path and show_titles:
    title = chapter_title
    if title:
        draw = ImageDraw.Draw(canvas, "RGBA")
        font = ImageFont.truetype(font_path, 44)
        spacing = 12
        left, top, right, bottom = draw.multiline_textbbox((0, 0), title, font=font, spacing=spacing, align="center")
        text_width, text_height = right - left, bottom - top
        padding_x, padding_y = 36, 24
        x = (width - text_width) // 2
        # El título es la información principal de cada capítulo: va centrado
        # tanto horizontal como verticalmente sobre su fondo semitransparente.
        y = (height - text_height) // 2
        draw.rounded_rectangle((x - padding_x, y - padding_y, x + text_width + padding_x, y + text_height + padding_y), radius=16, fill=(0, 0, 0, 192))
        draw.multiline_text((x, y), title, font=font, fill="white", spacing=spacing, align="center")

canvas.convert("RGB").save(output, "PNG")
PY
}

make_video_segment() {
    # Codifica una sola portada durante su tramo. Después los tramos se unen
    # con -c:v copy, evitando recodificar todo el vídeo en una segunda pasada.
    local cover="$1" duration="$2" output="$3" position="$4"
    printf 'Codificando tramo desde %s (%ss a %s fps)...\n' "$position" "${duration%.*}" "$TRACK_FPS"
    ffmpeg -hide_banner -loglevel error -y -loop 1 -framerate "$TRACK_FPS" -i "$cover" -t "$duration" \
        -an -c:v libx264 -preset veryfast -crf 18 $COMPAT_ARGS -r "$TRACK_FPS" -pix_fmt yuv420p -movflags +faststart "$output"
}

is_link_file() {
    # «<pista>.txt» con una sola línea que es un enlace: no contiene capítulos.
    [ "$(grep -c . "$1")" = 1 ] && grep -qE '^[[:space:]]*https?://[^[:space:]]+[[:space:]]*$' "$1"
}

prepare_chapter_indexes() {
    local stem kind chapter_file format answer tracks
    if [ -n "$INPUT_FILE" ]; then
        tracks=$(printf '%s\tmp3\n' "${INPUT_FILE%.*}")
    else
        tracks=$("$PY" "$APP_PY" order .) || die "No se pudieron leer las pistas."
    fi
    while IFS=$'\t' read -r stem kind; do
        chapter_file="$stem.txt"
        [ -s "$chapter_file" ] || continue
        format=$("$PY" "$APP_PY" chapters "$chapter_file" --inspect) \
            || die "Índice de capítulos no válido: $chapter_file"
        [ "$format" = "link" ] && continue
        if [ "$format" = "audible" ]; then
            printf 'El índice %s contiene nombres y duraciones. ¿Proviene de Audible? [sí/no]: ' "$chapter_file" >&2
            IFS= read -r answer <&3 || die "Se necesita confirmar el índice de Audible en una terminal antes de continuar."
            case "$answer" in
                s|S|si|Si|SI|sí|Sí|SÍ|y|Y|yes|Yes|YES)
                    "$PY" "$APP_PY" chapters "$chapter_file" --convert-audible >/dev/null \
                        || die "No se pudo convertir el índice: $chapter_file"
                    printf 'Índice corregido: %s (original: %s.chapters.bak)\n' "$chapter_file" "$chapter_file"
                    ;;
                *) die "Índice sin modificar. Indicá tiempos de inicio o confirmá que son duraciones de Audible." ;;
            esac
        fi
    done 3<&0 <<< "$tracks"
}

parse_chapters() {
    "$PY" "$APP_PY" chapters "$1"
}

convert_with_static_cover() {
    local input="$1" output="$2" cover="$3" tmpdir="$4" audio_duration
    audio_duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")
    echo "Preparando portada fija..."
    make_cover "$tmpdir/static.png" "" "$cover"
    cover="$tmpdir/static.png"
    echo "Creando MP4 para $input..."
    run_ffmpeg_with_progress "$audio_duration" "Codificando vídeo" ffmpeg -hide_banner -loglevel error -y -loop 1 -framerate "$TRACK_FPS" -i "$cover" -i "$input" \
        -metadata title="$TRACK_FULL_TITLE" \
        -c:v libx264 -preset veryfast -crf 18 $COMPAT_ARGS -r "$TRACK_FPS" \
        -vf "scale=${REF_WIDTH}:${REF_HEIGHT}:force_original_aspect_ratio=decrease,pad=${REF_WIDTH}:${REF_HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=black" -pix_fmt yuv420p \
        -c:a aac -b:a "${REF_AUDIO_BITRATE_KBPS}k" -ar "$REF_AUDIO_SR" -ac 2 -t "$audio_duration" -movflags +faststart "$output"
}

convert_with_chapters() {
    local input="$1" output="$2" cover="$3" chapters="$4" tmpdir="$5"
    local audio_duration previous=0 index=0 timestamp title start next duration cover_image segment_image segment_number=0 i
    local starts=() titles=()
    local parsed
    parsed=$(parse_chapters "$chapters") || return 1

    while IFS=$'\t' read -r timestamp title; do
        [ -n "$timestamp" ] || continue
        start=$(time_to_seconds "$timestamp")
        if [ "$start" -le "$previous" ] && [ "$index" -gt 0 ]; then
            die "Las marcas de tiempo del TXT deben estar en orden ascendente ($timestamp)."
        fi
        starts[$index]="$start"; titles[$index]="$title"; previous="$start"; index=$((index + 1))
    done <<< "$parsed"
    [ "$index" -gt 0 ] || return 1

    audio_duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")
    [ -n "$audio_duration" ] || die "No se pudo determinar la duración de $input"
    : > "$tmpdir/segments.txt"
    echo "Preparando portada base (antes del primer capítulo)..."
    make_cover "$tmpdir/base.png" "" "$cover"

    # Portada normal antes del primer título, si corresponde.
    if [ "${starts[0]}" -gt 0 ]; then
        segment_image=$(printf '%s/segment-%03d.mp4' "$tmpdir" "$segment_number")
        make_video_segment "$tmpdir/base.png" "${starts[0]}" "$segment_image" "00:00:00"
        printf "file '%s'\n" "$segment_image" >> "$tmpdir/segments.txt"
        segment_number=$((segment_number + 1))
    fi

    for ((i=0; i<index; i++)); do
        if [ $((i + 1)) -lt "$index" ]; then
            next="${starts[$((i + 1))]}"; duration=$((next - starts[$i]))
        else
            duration=$(LC_NUMERIC=C awk -v total="$audio_duration" -v start="${starts[$i]}" 'BEGIN { d=total-start; if (d > 0) printf "%.6f", d; else print "0" }')
        fi
        if awk -v d="$duration" 'BEGIN { exit !(d > 0) }'; then
            title=$(title_with_duration "${titles[$i]}" "$duration")
            cover_image=$(printf '%s/cover-%03d.png' "$tmpdir" "$i")
            printf 'Generando portada %d/%d — desde %s: %s\n' "$((i + 1))" "$index" "$(format_seconds "${starts[$i]}")" "$title"
            make_cover "$cover_image" "$title" "$cover"
            segment_image=$(printf '%s/segment-%03d.mp4' "$tmpdir" "$segment_number")
            make_video_segment "$cover_image" "$duration" "$segment_image" "$(format_seconds "${starts[$i]}")"
            printf "file '%s'\n" "$segment_image" >> "$tmpdir/segments.txt"
            segment_number=$((segment_number + 1))
        fi
    done

    echo "Uniendo los ${segment_number} tramos y el audio (sin recodificar el vídeo)..."
    run_ffmpeg_with_progress "$audio_duration" "Uniendo vídeo y audio" ffmpeg -hide_banner -loglevel error -y -f concat -safe 0 -i "$tmpdir/segments.txt" -i "$input" \
        -map 0:v:0 -map 1:a:0 -c:v copy ${COMPAT_ARGS:+-video_track_timescale 90000} -metadata title="$TRACK_FULL_TITLE" \
        -c:a aac -b:a "${REF_AUDIO_BITRATE_KBPS}k" -ar "$REF_AUDIO_SR" -ac 2 -t "$audio_duration" -movflags +faststart "$output"
}

cover_titles() {
    # 1 = escribir cabecera y títulos sobre la portada; 0 = portada limpia.
    if [ -n "${COVER_TITLES:-}" ]; then printf '%s\n' "$COVER_TITLES"
    elif grep -q '"titles": false' "$STATE_DIR/cover-options.json" 2>/dev/null; then printf '0\n'
    else printf '1\n'; fi
}

pdf_stamp_for() {
    # Huella de la página del PDF que se dibuja en la portada de esta pista (vacía si no aplica).
    "$PY" "$APP_PY" pdf-stamp "$(basename "$1")" 2>/dev/null || true
}

track_stamp() {
    # Huella de lo que determina el MP4 de una pista (audio, título, capítulos,
    # portada, fps, modo de compatibilidad y página del PDF). Uso: track_stamp STEM mp3|video
    local stem="$1" cover pdf_extra=() pdf_stamp
    if [ "$2" = "video" ]; then
        "$PY" "$APP_PY" stamp --extra "video-v3" --extra "$VIDEO_FPS" "$(video_source "$stem")"
    else
        cover=$(find_cover "$stem.mp3")
        pdf_stamp=$(pdf_stamp_for "$stem")
        [ -n "$pdf_stamp" ] && pdf_extra=(--extra "$pdf_stamp")
        "$PY" "$APP_PY" stamp --extra "render-v4" --extra "$TRACK_FPS" ${COMPAT_ARGS:+--extra compat} \
            $([ "$(cover_titles)" = 0 ] && printf '%s' '--extra notitles') \
            ${pdf_extra[@]+"${pdf_extra[@]}"} \
            "$stem.mp3" "$stem.txt" "$stem.title.txt" "$cover"
    fi
}

convert_file() {
    local input="$1" output chapters cover tmpdir temporary_output name track_duration title_file stamp stamp_file pdf_png
    [ "${input##*.}" = "mp3" ] || die "El archivo de entrada debe ser un .mp3: $input"
    name=$(basename "${input%.*}")
    output="${input%.*}.mp4"; chapters="${input%.*}.txt"; title_file="${input%.*}.title.txt"
    cover=$(find_cover "$input")

    # Si nada cambió desde el último MP4 (audio, título, capítulos, portada), se omite.
    stamp=$(track_stamp "${input%.*}" mp3)
    stamp_file="$STATE_DIR/stamps/$name"
    if [ "$FORCE" != "1" ] && [ -f "$output" ] && [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ]; then
        echo "Al día: $output"
        return 0
    fi

    progress_log "Rendering: $name"
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mp3-cover.XXXXXX")
    temporary_output="$tmpdir/output.mp4"
    trap 'rm -rf "$tmpdir"' RETURN

    # Con «Mostrar las páginas del PDF» activo, la portada de la pista es la página que le corresponde.
    pdf_png="$tmpdir/pdfpage.png"
    if [ -n "$(pdf_stamp_for "$name")" ]; then
        if "$PY" "$APP_PY" pdf-cover "$name" "$pdf_png" >/dev/null 2>&1 && [ -s "$pdf_png" ]; then
            cover="$pdf_png"; echo "Portada: página del PDF"
        else
            echo "Aviso: no se pudo dibujar la página del PDF de $name; se usa la portada normal."
        fi
    fi

    # Cabecera del cover: título (Whisper), [nombre sin .mp3] y duración.
    track_duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")
    [ -n "$track_duration" ] || die "No se pudo determinar la duración de $input"
    TRACK_TITLE=$(head -n 1 "$title_file" 2>/dev/null || true)
    if [ -n "$TRACK_TITLE" ]; then TRACK_FULL_TITLE="$TRACK_TITLE [$name]"; else TRACK_FULL_TITLE="[$name]"; fi
    HEADER_FILE="$tmpdir/header.txt"
    printf '%s\n[%s]\n(%s)\n' "$TRACK_TITLE" "$name" "$(format_chapter_duration "$track_duration")" > "$HEADER_FILE"
    echo "Título: $TRACK_FULL_TITLE"

    if [ -s "$chapters" ] && ! is_link_file "$chapters"; then
        # Un fallo durante la conversión no significa que el TXT sea inválido.
        # Además, el MP4 existente se conserva hasta que la conversión termine.
        convert_with_chapters "$input" "$temporary_output" "$cover" "$chapters" "$tmpdir" \
            || die "No se pudo crear el MP4 con los capítulos de $chapters."
    else
        convert_with_static_cover "$input" "$temporary_output" "$cover" "$tmpdir"
    fi
    mv -f "$temporary_output" "$output"
    mkdir -p "$STATE_DIR/stamps"; printf '%s\n' "$stamp" > "$stamp_file"
    trap - RETURN; rm -rf "$tmpdir"
}

video_source() {
    # Archivo de vídeo original de una pista: .mp4 si existe; si no, .mov.
    local stem="$1" ext
    for ext in mp4 MP4 mov MOV Mov; do
        if [ -f "$stem.$ext" ]; then printf '%s\n' "$stem.$ext"; return 0; fi
    done
    return 1
}

probe_video() {
    # Imprime "ancho alto giro fps codec pix_fmt transferencia" del primer vídeo.
    local input="$1" w h codec pix trc fps rot
    IFS=',' read -r codec w h pix trc fps < <(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name,width,height,pix_fmt,avg_frame_rate,color_transfer -of csv=p=0 "$input" | head -n 1) || true
    rot=$(ffprobe -v error -select_streams v:0 -show_entries stream_side_data=rotation -of csv=p=0 "$input" 2>/dev/null | head -n 1)
    rot=$(printf '%s' "$rot" | tr -dc '0-9.-')
    [ -n "$rot" ] || rot=$(ffprobe -v error -select_streams v:0 -show_entries stream_tags=rotate -of csv=p=0 "$input" 2>/dev/null | head -n 1 | tr -dc '0-9.-')
    printf '%s %s %s %s %s %s %s\n' "${w:-0}" "${h:-0}" "${rot:-0}" "${fps:-0}" "${codec:-?}" "${pix:-?}" "${trc:-unknown}"
}

convert_video() {
    # Vídeo externo (.mp4 o .mov, sin MP3 equivalente): se recodifica a los mismos
    # parámetros que los MP4 generados (H.264 yuv420p 1280x720 a VIDEO_FPS, AAC
    # 44,1 kHz estéreo, sin B-frames, misma escala de tiempo) en .mp3cover/video/
    # para unirlo al vídeo final sin recodificar el conjunto. Un .mov (p. ej. de un
    # iPhone) suele traer giro por metadato, fps variable, HEVC/10 bits o HDR: todo
    # eso se normaliza aquí para que el concat con -c copy no falle.
    local stem="$1" input output="$STATE_DIR/video/$1.mp4" stamp stamp_file="$STATE_DIR/stamps/video-$1"
    local duration tmp_out has_audio vf info w h rot src_fps codec pix trc hdr=0 vcodec_args afilter
    input=$(video_source "$stem") || die "No se encontró el vídeo de la pista $stem"
    stamp=$(track_stamp "$stem" video)
    if [ "$FORCE" != "1" ] && [ -f "$output" ] && [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ]; then
        echo "Al día (vídeo): $input"
        return 0
    fi
    progress_log "Re-encoding external video: $input"
    mkdir -p "$STATE_DIR/video" "$STATE_DIR/stamps"
    duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$input")
    [ -n "$duration" ] && [ "$duration" != "N/A" ] || die "No se pudo determinar la duración de $input"
    has_audio=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_type -of csv=p=0 "$input" | head -n 1)
    info=$(probe_video "$input")
    read -r w h rot src_fps codec pix trc <<< "$info"
    echo "  Origen: ${w}x${h} giro ${rot}° ${src_fps} fps ${codec} ${pix} (${trc}) -> ${REF_WIDTH}x${REF_HEIGHT} ${VIDEO_FPS} fps h264 yuv420p"
    progress_log "Source $input: ${w}x${h} rotation ${rot} ${src_fps}fps ${codec} ${pix} ${trc}"
    case "$trc" in arib-std-b67|smpte2084) hdr=1 ;; esac
    # 1) píxeles cuadrados (SAR), 2) caber en 1280x720 con barras, 3) fps constante,
    # 4) marcas de tiempo desde 0 (los .mov a veces empiezan con offset).
    vf="setpts=PTS-STARTPTS,scale='trunc(iw*sar/2)*2':ih,setsar=1"
    if [ "$hdr" = "1" ]; then
        if ffmpeg -hide_banner -filters 2>/dev/null | grep -q ' zscale '; then
            vf="$vf,zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv"
        else
            echo "  Aviso: vídeo HDR y este ffmpeg no tiene zscale; los colores pueden verse apagados."
            progress_log "HDR source but ffmpeg has no zscale: colors may look washed out"
        fi
    fi
    vf="$vf,scale=${REF_WIDTH}:${REF_HEIGHT}:force_original_aspect_ratio=decrease,pad=${REF_WIDTH}:${REF_HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=black,setsar=1,fps=${VIDEO_FPS},format=yuv420p"
    vcodec_args="-c:v libx264 -preset veryfast -crf 18 -bf 0 -video_track_timescale 90000 -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv"
    afilter="aresample=async=1:first_pts=0"
    tmp_out="$STATE_DIR/video/$stem.tmp.mp4"
    echo "Recodificando vídeo externo: $input"
    # shellcheck disable=SC2086
    if [ -n "$has_audio" ]; then
        run_ffmpeg_with_progress "$duration" "Recodificando $stem" ffmpeg -hide_banner -loglevel error -y -i "$input" \
            -map 0:v:0 -map 0:a:0 -vf "$vf" -af "$afilter" $vcodec_args -pix_fmt yuv420p \
            -c:a aac -b:a "${REF_AUDIO_BITRATE_KBPS}k" -ar "$REF_AUDIO_SR" -ac 2 -t "$duration" -movflags +faststart "$tmp_out"
    else
        run_ffmpeg_with_progress "$duration" "Recodificando $stem" ffmpeg -hide_banner -loglevel error -y -i "$input" \
            -f lavfi -i "anullsrc=r=${REF_AUDIO_SR}:cl=stereo" \
            -map 0:v:0 -map 1:a:0 -vf "$vf" $vcodec_args -pix_fmt yuv420p \
            -c:a aac -b:a "${REF_AUDIO_BITRATE_KBPS}k" -ar "$REF_AUDIO_SR" -ac 2 -t "$duration" -movflags +faststart "$tmp_out"
    fi
    mv -f "$tmp_out" "$output"
    printf '%s\n' "$stamp" > "$stamp_file"
}

build_final() {
    # Une los MP4 (en el orden de order.txt) sin recodificar.
    local list="$STATE_DIR/final-list.txt" stamp_file="$STATE_DIR/final.stamp" stem stamp escaped files=()
    mkdir -p "$STATE_DIR"; : > "$list"
    local i media
    for ((i=0; i<${#stems[@]}; i++)); do
        stem="${stems[$i]}"
        if [ "${kinds[$i]}" = "video" ]; then media="$STATE_DIR/video/$stem.mp4"; else media="$stem.mp4"; fi
        if [ ! -f "$media" ]; then echo "Aviso: falta $media; se omite del vídeo final."; continue; fi
        files+=("$media")
        escaped=$(printf '%s' "$PWD/$media" | sed "s/'/'\\\\''/g")
        printf "file '%s'\n" "$escaped" >> "$list"
    done
    [ "${#files[@]}" -gt 0 ] || return 0
    stamp=$("$PY" "$APP_PY" stamp --extra "final-v1" "${files[@]}")
    if [ "$FORCE" != "1" ] && [ -f "$FINAL_NAME" ] && [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ]; then
        echo "Vídeo final al día: $FINAL_NAME"
        return 0
    fi
    echo "Uniendo ${#files[@]} pistas en $FINAL_NAME..."
    ffmpeg -hide_banner -loglevel error -y -f concat -safe 0 -i "$list" -c copy -movflags +faststart "$STATE_DIR/final.tmp.mp4"
    mv -f "$STATE_DIR/final.tmp.mp4" "$FINAL_NAME"
    printf '%s\n' "$stamp" > "$stamp_file"
}

start_server() {
    local args=(serve --dir "$PWD" --final "$FINAL_NAME" --script "$SCRIPT_PATH" --port "$PORT"
                --model "$WHISPER_MODEL" --lang "$WHISPER_LANGUAGE" --seconds "$INTRO_SECONDS")
    if [ "$OPEN_BROWSER" = "1" ]; then args+=(--open); fi
    exec "$PY" "$APP_PY" "${args[@]}"
}

start_server_bg() {
    # El servidor arranca ANTES del trabajo pesado: el navegador muestra una página de
    # progreso en inglés y pasa solo al editor cuando todo termina.
    local args=(serve --dir "$PWD" --final "$FINAL_NAME" --script "$SCRIPT_PATH" --port "$PORT"
                --model "$WHISPER_MODEL" --lang "$WHISPER_LANGUAGE" --seconds "$INTRO_SECONDS")
    if [ "$OPEN_BROWSER" = "1" ]; then args+=(--open); fi
    "$PY" "$APP_PY" "${args[@]}" &
    SERVER_PID=$!
}

# ----------------------------------------------------------------------- main
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --serve) SERVE_ONLY=1 ;;
            --no-serve) SERVE=0 ;;
            --no-open) OPEN_BROWSER=0 ;;
            --force) FORCE=1 ;;
            --regen-html) REGEN_HTML=1 ;;
            --keep-names) KEEP_NAMES=1 ;;
            --whisper-titles) KEEP_NAMES=0 ;;
            --port) [ $# -ge 2 ] || die "--port necesita un número"; PORT="$2"; shift ;;
            --model) [ $# -ge 2 ] || die "--model necesita un nombre"; WHISPER_MODEL="$2"; shift ;;
            -*) die "Opción desconocida: $1 (usa --help)" ;;
            *) [ -z "$INPUT_FILE" ] || die "Solo se admite un archivo .mp3"; INPUT_FILE="$1" ;;
        esac
        shift
    done
    case "$PORT" in ''|*[!0-9]*) die "Puerto no válido: $PORT" ;; esac
}

migrate_legacy_final() {
    # Versiones anteriores creaban final.mp4 / final.srt: se renombran al nuevo nombre.
    local new_srt="${FINAL_NAME%.mp4}.srt"
    if [ "$FINAL_NAME" != "final.mp4" ] && [ -f final.mp4 ] && [ -f "$STATE_DIR/final.stamp" ] && [ ! -f "$FINAL_NAME" ]; then
        mv final.mp4 "$FINAL_NAME"
        echo "Renombrado: final.mp4 -> $FINAL_NAME"
        if [ -f final.srt ] && [ ! -f "$new_srt" ]; then mv final.srt "$new_srt"; fi
    fi
}

cleaned_is_valid() {
    # Tras «Limpiar» solo queda el vídeo final. Sigue siendo válido mientras no
    # cambien el orden ni nada que afecte a los MP4 (audio, títulos, capítulos...).
    local i name stamp_file
    [ -f "$STATE_DIR/cleaned" ] && [ -f "$FINAL_NAME" ] || return 1
    [ "$(printf '%s\n' "${stems[@]}")" = "$(cat "$STATE_DIR/cleaned")" ] || return 1
    for ((i=0; i<${#stems[@]}; i++)); do
        name="${stems[$i]}"
        if [ "${kinds[$i]}" = "video" ]; then stamp_file="$STATE_DIR/stamps/video-$name"; else stamp_file="$STATE_DIR/stamps/$name"; fi
        [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$(track_stamp "$name" "${kinds[$i]}")" ] || return 1
    done
}

run_pipeline() {
    if [ -n "$INPUT_FILE" ]; then
        [ "${INPUT_FILE##*.}" = "mp3" ] || die "El archivo de entrada debe ser un .mp3: $INPUT_FILE"
        stems=("${INPUT_FILE%.*}"); kinds=("mp3")
    else
        local stem kind
        progress_set 6 "Checking links" "YouTube links in .txt files are downloaded as MP4"
        "$PY" "$APP_PY" links --dir . || echo "Aviso: no se pudieron procesar los enlaces."
        while IFS=$'\t' read -r stem kind; do stems+=("$stem"); kinds+=("$kind"); done < <("$PY" "$APP_PY" order .)
        if [ "${#stems[@]}" -eq 0 ]; then
            echo "No hay archivos .mp3, .mp4 ni .mov: se abre el visor para trabajar con una URL de YouTube."
            progress_log "No MP3 or MP4 files found: opening the editor to work with a YouTube URL"
            return 0
        fi
    fi

    if [ "$KEEP_NAMES" = "1" ]; then
        echo "Se conservan los nombres de archivo: no se generan títulos con Whisper."
        progress_log "Keeping file names: Whisper titles skipped"
    elif [ "$NO_WHISPER" != "1" ]; then
        progress_set 8 "Reading track titles with Whisper" "Checking which tracks need a title"
        local line
        "$PY" "$APP_PY" titles --dir . --model "$WHISPER_MODEL" --lang "$WHISPER_LANGUAGE" \
            --seconds "$INTRO_SECONDS" "${stems[@]}" 2>&1 | while IFS= read -r line; do
                echo "$line"
                progress_log "$line"
                if [[ $line =~ \[([0-9]+)/([0-9]+)\] ]]; then
                    progress_set "$(awk -v i="${BASH_REMATCH[1]}" -v n="${BASH_REMATCH[2]}" 'BEGIN { printf "%.1f", 8 + 10 * i / n }')" \
                        "Reading track titles with Whisper" "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
                fi
            done || echo "Aviso: no se pudieron generar títulos automáticos."
    fi

    local i k n="${#stems[@]}"
    if [ -z "$INPUT_FILE" ]; then
        # Vía rápida por defecto; los parámetros de compatibilidad solo si hay MP4 externos.
        for k in "${kinds[@]}"; do
            if [ "$k" = "video" ]; then COMPAT_ARGS="-bf 0 -video_track_timescale 90000"; fi
        done
        if [ -n "$COMPAT_ARGS" ]; then
            echo "Hay vídeos externos (.mp4/.mov): se usa codificación compatible para poder unirlos."
            progress_log "External MP4 files found: using compatible encoding"
        fi
        if [ "$FORCE" != "1" ] && cleaned_is_valid; then
            echo "Modo limpio: solo se conserva $FINAL_NAME (nada ha cambiado desde la limpieza)."
            progress_log "Clean mode: only $FINAL_NAME is kept"
            progress_set 97 "Building index and subtitles" "$FINAL_NAME"
            "$PY" "$APP_PY" finalize --dir . --final "$FINAL_NAME"
            return 0
        fi
        rm -f "$STATE_DIR/cleaned"
    fi
    UNIT_PCT_SPAN=$(awk -v n="$n" 'BEGIN { printf "%.3f", 72 / n }')
    for ((i=0; i<n; i++)); do
        UNIT_PCT_START=$(awk -v i="$i" -v n="$n" 'BEGIN { printf "%.3f", 18 + 72 * i / n }')
        PROGRESS_PHASE="Rendering track $((i + 1)) of $n"; PROGRESS_DETAIL="${stems[$i]}"
        progress_set "$UNIT_PCT_START" "$PROGRESS_PHASE" "$PROGRESS_DETAIL"
        if [ "${kinds[$i]}" = "video" ]; then convert_video "${stems[$i]}"; else convert_file "${stems[$i]}.mp3"; fi
    done

    if [ -n "$INPUT_FILE" ]; then
        echo "Solo se convirtió $INPUT_FILE; ejecuta el script sin argumentos para el vídeo final y el índice."
        return 0
    fi
    progress_set 91 "Joining tracks" "Concatenating $n videos into $FINAL_NAME (no re-encoding)"
    progress_log "Joining $n tracks into $FINAL_NAME"
    build_final
    progress_set 97 "Building index and subtitles" "$FINAL_NAME"
    progress_log "Building the YouTube index and the viewer data"
    "$PY" "$APP_PY" finalize --dir . --final "$FINAL_NAME"
}

main() {
    parse_args "$@"
    if [ -n "$INPUT_FILE" ]; then
        [ -f "$INPUT_FILE" ] || die "El archivo '$INPUT_FILE' no existe."
        cd "$(dirname "$INPUT_FILE")"
        INPUT_FILE="$(basename "$INPUT_FILE")"
    fi
    if [ -z "$FINAL_NAME" ]; then FINAL_NAME="$(basename "$PWD").mp4"; fi
    # Si hay un MP3 con ese nombre, su MP4 se llamaría igual que el final y se pisarían.
    if [ -f "${FINAL_NAME%.mp4}.mp3" ] && [[ "$FINAL_NAME" != *" (final).mp4" ]]; then FINAL_NAME="${FINAL_NAME%.mp4} (final).mp4"; fi
    export FINAL_NAME
    ensure_system_packages
    ensure_venv
    migrate_legacy_final
    write_app_files
    if [ "$SERVE_ONLY" != "1" ]; then prepare_chapter_indexes; fi

    if [ "$SERVE_ONLY" = "1" ]; then
        ensure_python_packages
        ensure_font
        start_server
    fi

    mkdir -p "$STATE_DIR"
    PROGRESS_FILE="$STATE_DIR/progress.json"
    : > "$STATE_DIR/progress.log"
    trap on_exit EXIT
    trap 'INTERRUPTED=1; exit 130' INT TERM
    progress_set 1 "Starting" "Checking requirements"
    progress_log "Checking requirements..."
    if [ "$SERVE" = "1" ] && [ -z "$INPUT_FILE" ]; then start_server_bg; fi
    ensure_python_packages
    ensure_font

    run_pipeline

    progress_finish 0
    if [ -n "$SERVER_PID" ]; then
        echo "Listo. El visor sigue en marcha (Ctrl+C para salir)."
        wait "$SERVER_PID" || true
    fi
}

main "$@"
