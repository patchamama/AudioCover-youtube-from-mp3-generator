<div align="center">

# AudioCover · YouTube from MP3 generator

**Turn a folder of MP3s (and MP4s) into one YouTube-ready video — with covers, chapter index, Whisper subtitles, translations and karaoke-style highlighting.**

![Bash](https://img.shields.io/badge/Bash-4EAA25?logo=gnubash&logoColor=white)
![Python](https://img.shields.io/badge/Python_3-3776AB?logo=python&logoColor=white)
![JavaScript](https://img.shields.io/badge/JavaScript-F7DF1E?logo=javascript&logoColor=black)
![HTML5](https://img.shields.io/badge/HTML5-E34F26?logo=html5&logoColor=white)
![CSS3](https://img.shields.io/badge/CSS3-1572B6?logo=css3&logoColor=white)
![FFmpeg](https://img.shields.io/badge/FFmpeg-007808?logo=ffmpeg&logoColor=white)
![Whisper](https://img.shields.io/badge/Whisper-412991?logo=openai&logoColor=white)
![MLX](https://img.shields.io/badge/MLX-Apple_Silicon-000000?logo=apple&logoColor=white)
![Pillow](https://img.shields.io/badge/Pillow-3776AB)
![yt-dlp](https://img.shields.io/badge/yt--dlp-FF0000?logo=youtube&logoColor=white)
![Argos Translate](https://img.shields.io/badge/Argos_Translate-0A7EA4)
![Qwen](https://img.shields.io/badge/Local_LLM-Qwen2.5-615CED)
![Transformers.js](https://img.shields.io/badge/Transformers.js-FFD21E?logo=huggingface&logoColor=black)
![GitHub Pages](https://img.shields.io/badge/GitHub_Pages-222222?logo=githubpages&logoColor=white)
![macOS](https://img.shields.io/badge/macOS-000000?logo=apple&logoColor=white)
![Linux](https://img.shields.io/badge/Linux-FCC624?logo=linux&logoColor=black)

</div>

<p align="center"><a href="https://patchamama.github.io/AudioCover-youtube-from-mp3-generator/"><b>Live demo: open the web edition</b></a> (runs in your browser, no install)</p>

---

## What it does

Drop MP3s (and optional MP4s) in a folder, run one script, and get a local web app plus a final video:

| | |
|---|---|
| **Covers** | One MP4 per MP3 with a cover, the track title, file name and duration. Chapter titles can change the cover mid-track. Titles can be switched off for a clean cover. |
| **Single final video** | Tracks (and external videos) are joined without re-encoding, in the order you drag them to. |
| **YouTube index** | `youtube-index.txt` with timestamps, ready to paste in the description (5,000-character counter included). |
| **Whisper titles & subtitles** | Titles are read from the first seconds of each track; full subtitles with per-word timing. Apple Silicon uses MLX on the GPU, other machines use faster-whisper. |
| **Chapter detection** | Finds *Capítulo / Chapter / Kapitel* headings in the transcript and aligns the chapter file, ignoring case, accents and double spaces. |
| **Translated subtitles** | Saved as `<project>_es.srt`, `<project>_de.srt`, `<project>_en.srt`… and downloaded automatically when ready, with a download link kept in the page. Same timings as the original. Choose **Argos Translate** (fast, small) or a **local LLM** (Qwen2.5 3B/7B via `mlx-lm`, better quality, Apple Silicon only). |
| **Karaoke highlighting** | Centered subtitles on a dark box with the spoken word highlighted — live in the viewer, as a `.ass` file for VLC/mpv, or burned into a new MP4. |
| **PDF pages in sync** | If the media folder has PDFs, pick one from a list and show its pages while each track plays. Names that start with digits (`010_Audio_…`) are read as book page numbers; one global offset (for example the preface pages) maps them to the real PDF page. With the option on, the page is also drawn as the cover of each track in the final MP4. |
| **Enriched PDF** | With a PDF chosen, *Generate PDF with links* writes `<pdf>_enriquecido.pdf` (the original is never touched): a clickable vertical label per audio, named without the leading page number, in a new strip to the right of its page. Links go to the matching second of the YouTube video when an id is set, otherwise to the local `.mp3` (or the video, for video tracks). Links found in `.txt` files (Spotify, YouTube, online exercises) are added on their own pages. |
| **Readable transcripts** | Export plain text or Markdown without timestamps; chapter lines become headings. |
| **Built-in editors** | Edit subtitles, chapter files and the YouTube index in a modal, with backups. |
| **Cancelable tasks** | Every background task reports in a progress bar and can be stopped. |
| **YouTube tools** | Download audio/video, fetch YouTube subtitles, split a video by its chapters. |

## Web edition (no install)

A static page that runs entirely in the browser: **<https://patchamama.github.io/AudioCover-youtube-from-mp3-generator/>**

Load one audio file and, optionally, a cover image (a default cover is drawn when you skip it). The page emulates the final video on a canvas:

- **Player that behaves like the final MP4:** cover, header box (title, file name, duration), chapter titles and karaoke subtitles on a dark box. Use **Fullscreen** with your system screen recorder (on macOS: Shift+Command+5) to capture it.
- **Video export:** *Record video* renders the canvas and the audio in real time with `MediaRecorder`. Safari and recent Chrome write **MP4 (H.264 + AAC)**; other browsers fall back to WebM. The recording lasts as long as the audio and the tab must stay visible.
- **PDF pages:** load a PDF, write one track per line (`00:12:30 010 Unit 1`: time, page number, title) or use *Insert track at current time*, and the matching PDF page is shown while that track plays, in the player and in the recorded video. One global offset covers preface pages. If there are no numbered tracks, the leading digits of the audio file name are used.
- **New project and example:** *New project* clears everything; *Load example* loads a bundled audio, cover, PDF, numbered tracks and word-timed subtitles (from `web/sample/`) so you can try the player, record it, translate it or run Whisper again.
- **Whisper in the browser:** `tiny`, `base` or `small` through `transformers.js` (WebGPU when available, WebAssembly otherwise), with per-word timing for the karaoke effect.
- **Translation in the browser:** opus-mt models for German, English, Spanish, French and Italian (direct pair or pivot through English). Portuguese is not available in the browser; use the local app for it.
- **Import and export:** import SRT/VTT; export SRT, VTT and `.ass` karaoke subtitles; detect chapters from lines starting with *Capitulo / Chapter / Kapitel*.
- **Private:** files never leave your device. Models are downloaded once from a CDN and cached by the browser.

What the web edition does not do (use the local script for these): multi-track projects, joining many MP3s, YouTube downloads, the chapter/subtitle file editors, the local LLM translation and fast offline MP4 encoding with FFmpeg.

To run it locally: `cd web && python3 -m http.server 8000`, then open <http://localhost:8000>. It is deployed from `web/` by the GitHub Actions workflow in `.github/workflows/pages.yml`.

## Quick start

```bash
git clone https://github.com/patchamama/AudioCover-youtube-from-mp3-generator.git
cd AudioCover-youtube-from-mp3-generator

# 1. Go to a folder with your .mp3 (and optional .mp4/.mov) files
cd ~/Music/my-audiobook

# 2. Run the script (it installs ffmpeg, Python deps and Whisper on first run)
/path/to/AudioCover-youtube-from-mp3-generator/audiocover.sh
```

The viewer opens at <http://127.0.0.1:8765>. Output appears in the same folder:

```
my-audiobook.mp4            final video
my-audiobook.srt            subtitles for YouTube
my-audiobook.<lang>.srt     translated subtitles
my-audiobook.karaoke.ass    karaoke subtitles for VLC/mpv
my-audiobook (karaoke).mp4  video with burned-in karaoke (optional)
youtube-index.txt           chapter index for the description
```

### Options

```text
./audiocover.sh [options] [file.mp3]
  --serve            only start the viewer/server (no conversion)
  --no-serve         do not start the server when done
  --no-open          do not open the browser
  --port N           server port (8765)
  --model NAME       Whisper model: tiny|base|small|medium|large-v3|turbo (small)
  --keep-names       keep file names as titles (no Whisper titles)
  --force            rebuild every MP4 even if up to date
  --regen-html       overwrite index.html with this script's version
```

Useful environment variables: `WHISPER_MODEL`, `WHISPER_LANGUAGE`, `INTRO_SECONDS`, `TRACK_FPS`, `VIDEO_FPS`, `FINAL_NAME`, `FONT_FILE`, `DEFAULT_COVER`, `KEEP_NAMES`.

Chapters inside a track: put a `<track>.txt` next to the MP3 with lines like `00:12:30 Chapter 3`.

## Translation engines

| Engine | Size | Speed | Notes |
|---|---|---|---|
| **Argos Translate** | ~100 MB per language pair | fast | Runs on CPU, works offline once models are downloaded; pivots through English when there is no direct pair. |
| **Local LLM 3B** | ~2 GB | medium | `mlx-lm` + Qwen2.5-3B-Instruct (4-bit). Apple Silicon only. |
| **Local LLM 7B** | ~4.5 GB | slower | Qwen2.5-7B-Instruct (4-bit), best quality. Apple Silicon only. |

Everything is installed on demand into `~/.cache/mp3-cover/venv`. Translations keep the original timings, one subtitle per subtitle.

## Karaoke: three ways

1. **Viewer overlay** — tick *Subtitle over the video* to see the highlighted word live.
2. **`.ass` file** — generated next to the SRT; open the final MP4 with VLC or mpv.
3. **Burned in** — *Burn karaoke into the video* creates `<final> (karaoke).mp4`. It re-encodes the video (audio is copied) and does not need `libass`.

Word times come from Whisper when available; older subtitles fall back to an estimate until you regenerate them.

## Tech stack

- **Orchestration:** Bash (`audiocover.sh`), with an embedded Python 3 helper/server.
- **Media:** FFmpeg / FFprobe.
- **Speech to text:** `mlx-whisper` (Apple Silicon) or `faster-whisper`.
- **Images:** Pillow.
- **Web viewer:** vanilla HTML/CSS/JavaScript served by a small local HTTP server (no framework, no build step).
- **Web edition:** vanilla ES modules, Canvas 2D, Web Audio, `MediaRecorder`, `transformers.js` (Whisper and opus-mt), GitHub Pages.
- **Downloads:** `yt-dlp`.
- **Translation:** Argos Translate · `mlx-lm` with Qwen2.5.

## Tests

```bash
python3 -m unittest discover -s tests
```

`tests/test_feature_inventory.py` lists every feature and every function, element id and API route recorded in `tests/feature_manifest.json`: it fails if one disappears. After a deliberate removal, run `python3 tests/update_manifest.py`.

Some tests need Node.js (viewer logic) and the app's virtualenv (Pillow); they are skipped when unavailable.

## Project layout

```
audiocover.sh     the local app: CLI, local server and embedded viewer
web/              static web edition (index.html, app.js, core.js, style.css)
tests/            unittest suite (Python + Node harnesses)
LICENSE           MIT
```

The viewer's `index.html` is generated by the script, so it is not tracked.

## License

MIT. See [LICENSE](LICENSE).

## Privacy

Everything runs on your machine. Network access is only used to install dependencies, download Whisper/translation models and, if you ask for it, YouTube content.
