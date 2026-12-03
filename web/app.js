import {
  KARAOKE_YELLOW, baseName, exportFileName, insertChapterLine, leadingPage, pageForTime, chapterIndexAt, chaptersToText, cueWords, detectChapters, formatTime, karaokeStates,
  layoutWords, locateCue, modelFor, parseChapters, parseSubtitles, pickRecorderMime, toAss, toSrt, toVtt,
  translationPlan, wordsToCues, wrapText,
} from './core.js';

const TRANSFORMERS_URL = 'https://cdn.jsdelivr.net/npm/@huggingface/transformers@3.5.1';
const W = 1280, H = 720;
const PDFJS_BASE = 'https://cdn.jsdelivr.net/npm/pdfjs-dist@4.10.38/build/';
const ASSET_V = ''; // the deploy workflow stamps '?v=<commit>' here so browsers never mix old and new files
const $ = id => document.getElementById(id);

// ------------------------------------------------------------------- i18n
const STRINGS = {
  en: {
    pdfTitle: 'PDF', pdfFile: 'PDF file (optional)', pdfShow: 'Show PDF pages while playing (also in the recorded video)', pdfOffset: 'Global offset (PDF page = track page + offset)',
    pdfOffsetTip: 'One value for the whole PDF: the preface pages that shift it. With 4 preface pages, track page 10 is on PDF page 14.',
    pdfInfo: 'Track page {media} → PDF page {real} of {pages}', pdfNoPage: 'No page for this moment: number the tracks (for example "010 Unit 1") or the file name.', pdfOut: 'PDF page {real} does not exist ({pages} pages).',
    pdfLoading: 'Loading PDF…', pdfFailed: 'Could not open the PDF: {e}',
    trackHint: 'Each line is a track: time, then an optional page number, then the title. The page is the one shown from the PDF while the track plays.',
    trackPage: 'Page', trackTitle: 'Track title', trackInsert: 'Insert track at current time', trackInsertTip: 'Adds a line with the current time of the audio',
    newProject: 'New project', loadExample: 'Load example', loadExampleTip: 'Loads a sample audio, cover, chapters and subtitles so you can try every feature',
    confirmNew: 'Start a new project? The current audio, subtitles and chapters will be discarded.', loadingExample: 'Loading example…', exampleReady: 'Example loaded: press play, or generate the subtitles again with Whisper.',
    edition: 'web edition', play: 'Play', pause: 'Pause', fullscreen: 'Fullscreen', fullscreenTip: 'Fullscreen: record your screen to capture the video',
    fsHint: 'Tip: use Fullscreen and your system screen recorder to capture exactly what the final video would show.',
    stop: 'Stop', inputs: 'Files', audio: 'Audio file', cover: 'Cover image (optional)', title: 'Title',
    optTitles: 'Write titles on the cover', optKaraoke: 'Karaoke subtitles on the video', chapters: 'Chapters',
    detect: 'Detect from subtitles', subtitles: 'Subtitles', importSubs: 'Import SRT / VTT', speechLang: 'Audio language', auto: 'Auto',
    model: 'Model', modelTip: 'Larger models are more accurate and slower; they download once and are cached by the browser.',
    whisper: 'Generate with Whisper', translateTo: 'Translate to', translate: 'Translate',
    translateTip: 'Local translation in the browser (opus-mt). Needs a known audio language; Portuguese is not available.',
    track: 'Subtitle track', original: 'Original', export: 'Export', assTip: 'Karaoke subtitles for VLC / mpv', record: 'Record video',
    privacy: 'Everything runs in your browser. Files never leave your device; only models are downloaded from the CDN when you use Whisper or translation.',
    macos: 'macOS detected: Safari and recent Chrome can write MP4 directly; WebGPU speeds up Whisper when available.',
    otherOs: 'Best on Safari or recent Chrome (MP4 recording, WebGPU).',
    mp4: 'Recording format: MP4.', webm: 'This browser cannot write MP4: recording as WebM (convert it with ffmpeg if you need MP4).',
    noRecorder: 'This browser cannot record video. Use Fullscreen and a screen recorder instead.',
    recNote: 'The video is recorded in real time while the audio plays: keep this tab visible until it finishes.',
    loaded: 'Loaded {name} ({time}).', noCues: 'No subtitles yet', cues: '{n} subtitles', chaptersFound: '{n} chapters found.',
    needAudio: 'Load an audio file first.', needLang: 'Pick the audio language first (not Auto) to translate.',
    noPlan: 'No translation model for {src} to {dst} in the browser.', downloading: 'Downloading {what}', decoding: 'Decoding audio…',
    transcribing: 'Transcribing…', translating: 'Translating {i}/{n}', done: 'Done.', failed: 'Error: {e}', stopped: 'Stopped.',
    recording: 'Recording {pct}%', recDone: 'Video ready: {name}',
  },
  es: {
    pdfTitle: 'PDF', pdfFile: 'Archivo PDF (opcional)', pdfShow: 'Mostrar las páginas del PDF mientras suena (también en el vídeo grabado)', pdfOffset: 'Desfase global (página del PDF = página de la pista + desfase)',
    pdfOffsetTip: 'Un único valor para todo el PDF: las páginas de prefacio que lo desplazan. Con 4 páginas de prefacio, la pista de la página 10 está en la página 14 del PDF.',
    pdfInfo: 'Página de la pista {media} → página {real} del PDF de {pages}', pdfNoPage: 'No hay página para este momento: numera las pistas (por ejemplo "010 Unidad 1") o el nombre del archivo.', pdfOut: 'La página {real} del PDF no existe ({pages} páginas).',
    pdfLoading: 'Cargando PDF…', pdfFailed: 'No se pudo abrir el PDF: {e}',
    trackHint: 'Cada línea es una pista: tiempo, un número de página opcional y el título. Esa página del PDF se muestra mientras suena la pista.',
    trackPage: 'Página', trackTitle: 'Título de la pista', trackInsert: 'Insertar pista en el tiempo actual', trackInsertTip: 'Añade una línea con el tiempo actual del audio',
    newProject: 'Nuevo proyecto', loadExample: 'Cargar ejemplo', loadExampleTip: 'Carga un audio de ejemplo con portada, capítulos y subtítulos para probar todas las funciones',
    confirmNew: '¿Empezar un proyecto nuevo? Se descartarán el audio, los subtítulos y los capítulos actuales.', loadingExample: 'Cargando ejemplo…', exampleReady: 'Ejemplo cargado: pulsa reproducir, o vuelve a generar los subtítulos con Whisper.',
    edition: 'edición web', play: 'Reproducir', pause: 'Pausar', fullscreen: 'Pantalla completa', fullscreenTip: 'Pantalla completa: graba la pantalla para capturar el vídeo',
    fsHint: 'Consejo: usa Pantalla completa y el grabador de pantalla del sistema para capturar justo lo que mostraría el vídeo final.',
    stop: 'Detener', inputs: 'Archivos', audio: 'Archivo de audio', cover: 'Portada (opcional)', title: 'Título',
    optTitles: 'Escribir títulos sobre la portada', optKaraoke: 'Subtítulos karaoke sobre el vídeo', chapters: 'Capítulos',
    detect: 'Detectar desde subtítulos', subtitles: 'Subtítulos', importSubs: 'Importar SRT / VTT', speechLang: 'Idioma del audio', auto: 'Auto',
    model: 'Modelo', modelTip: 'Los modelos grandes son más precisos y lentos; se descargan una vez y el navegador los guarda.',
    whisper: 'Generar con Whisper', translateTo: 'Traducir a', translate: 'Traducir',
    translateTip: 'Traducción local en el navegador (opus-mt). Necesita conocer el idioma del audio; no hay portugués.',
    track: 'Pista de subtítulos', original: 'Original', export: 'Exportar', assTip: 'Subtítulos karaoke para VLC / mpv', record: 'Grabar vídeo',
    privacy: 'Todo se ejecuta en tu navegador. Los archivos no salen de tu equipo; solo se descargan modelos de la CDN si usas Whisper o la traducción.',
    macos: 'macOS detectado: Safari y Chrome reciente pueden escribir MP4 directamente; WebGPU acelera Whisper si está disponible.',
    otherOs: 'Mejor en Safari o Chrome reciente (grabación MP4, WebGPU).',
    mp4: 'Formato de grabación: MP4.', webm: 'Este navegador no escribe MP4: se graba en WebM (conviértelo con ffmpeg si necesitas MP4).',
    noRecorder: 'Este navegador no puede grabar vídeo. Usa Pantalla completa y un grabador de pantalla.',
    recNote: 'El vídeo se graba en tiempo real mientras suena el audio: mantén esta pestaña visible hasta que termine.',
    loaded: 'Cargado {name} ({time}).', noCues: 'Aún no hay subtítulos', cues: '{n} subtítulos', chaptersFound: '{n} capítulos encontrados.',
    needAudio: 'Carga primero un archivo de audio.', needLang: 'Elige antes el idioma del audio (no Auto) para traducir.',
    noPlan: 'No hay modelo de traducción de {src} a {dst} en el navegador.', downloading: 'Descargando {what}', decoding: 'Decodificando audio…',
    transcribing: 'Transcribiendo…', translating: 'Traduciendo {i}/{n}', done: 'Listo.', failed: 'Error: {e}', stopped: 'Detenido.',
    recording: 'Grabando {pct}%', recDone: 'Vídeo listo: {name}',
  },
};
const lang = (navigator.language || 'en').toLowerCase().startsWith('es') ? 'es' : 'en';
const t = (key, vars = {}) => (STRINGS[lang][key] ?? STRINGS.en[key] ?? key).replace(/\{(\w+)\}/g, (_, k) => vars[k] ?? '');
document.documentElement.lang = lang;
document.querySelectorAll('[data-i18n]').forEach(el => { el.textContent = t(el.dataset.i18n); });
document.querySelectorAll('[data-i18n-title]').forEach(el => { el.title = t(el.dataset.i18nTitle); });

// ------------------------------------------------------------------ state
const audio = $('audio'), canvas = $('screen'), ctx = canvas.getContext('2d'), stage = $('stage');
const state = {
  file: null, url: '', cover: null, title: '', chapters: [], pdf: { doc: null, name: '', show: false, offset: 0, pages: 0, bitmap: null, page: 0, want: 0, token: 0, cache: new Map() },
  tracks: { orig: [] }, track: 'orig', recording: null, job: null,
};
const cues = () => state.tracks[state.track] || [];

// ----------------------------------------------------------------- status
function showJob(line, pct = null, stoppable = false) {
  const job = $('job'), wasHidden = job.hidden;
  job.hidden = false; $('jobLine').textContent = line;
  $('jobFill').style.width = pct == null ? '100%' : `${Math.round(pct)}%`;
  $('jobStop').hidden = !stoppable;
  if (wasHidden) job.scrollIntoView({ behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth', block: 'nearest' });
}
const hideJob = () => { $('job').hidden = true; };
function setBusy(button, busy) { button.classList.toggle('busy', busy); button.setAttribute('aria-busy', String(busy)); }

// ------------------------------------------------------------------ drawing
function roundRect(x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y); ctx.arcTo(x + w, y, x + w, y + h, r); ctx.arcTo(x + w, y + h, x, y + h, r);
  ctx.arcTo(x, y + h, x, y, r); ctx.arcTo(x, y, x + w, y, r); ctx.closePath();
}

function drawDefaultCover() {
  const g = ctx.createLinearGradient(0, 0, W, H);
  g.addColorStop(0, '#1e3a8a'); g.addColorStop(1, '#7c3aed');
  ctx.fillStyle = g; ctx.fillRect(0, 0, W, H);
  ctx.strokeStyle = 'rgba(255,255,255,.12)'; ctx.lineWidth = 3;
  for (let r = 120; r < 900; r += 90) { ctx.beginPath(); ctx.arc(W / 2, H / 2, r, 0, Math.PI * 2); ctx.stroke(); }
  ctx.fillStyle = 'rgba(255,255,255,.9)';
  ctx.beginPath(); ctx.arc(W / 2, H / 2, 70, 0, Math.PI * 2); ctx.fill();
  ctx.fillStyle = '#1e3a8a'; ctx.beginPath(); ctx.arc(W / 2, H / 2, 16, 0, Math.PI * 2); ctx.fill();
}

const pdfActive = () => state.pdf.show && state.pdf.doc && state.pdf.bitmap;

function drawCover() {
  ctx.fillStyle = '#000'; ctx.fillRect(0, 0, W, H);
  if (pdfActive()) {
    const page = state.pdf.bitmap, scale = Math.min(W / page.width, H / page.height);
    ctx.fillStyle = '#181a20'; ctx.fillRect(0, 0, W, H);
    ctx.drawImage(page, (W - page.width * scale) / 2, (H - page.height * scale) / 2, page.width * scale, page.height * scale);
    return;
  }
  if (!state.cover) return drawDefaultCover();
  const img = state.cover, scale = Math.min(W / img.width, H / img.height);
  const w = img.width * scale, h = img.height * scale;
  ctx.drawImage(img, (W - w) / 2, (H - h) / 2, w, h);
}

function drawTextBox(lines, { cy, top, left, size, color = '#fff', radius = 16, pad = 36 }) {
  ctx.font = `700 ${size}px system-ui, -apple-system, "Segoe UI", sans-serif`;
  ctx.textBaseline = 'top'; ctx.textAlign = 'center';
  const lineHeight = Math.round(size * 1.3), widest = Math.max(...lines.map(l => ctx.measureText(l).width));
  const boxW = widest + pad * 2, boxH = lineHeight * lines.length + 40;
  const y = top ?? cy - boxH / 2, x = left ?? W / 2 - boxW / 2;
  ctx.fillStyle = 'rgba(0,0,0,.78)'; roundRect(x, y, boxW, boxH, radius); ctx.fill();
  ctx.fillStyle = color;
  lines.forEach((line, i) => ctx.fillText(line, x + boxW / 2, y + 20 + i * lineHeight));
}

function drawHeader() {
  // Over a PDF page the header is compact and sits in the free left margin instead of covering the page.
  const lines = [...wrapText(state.title, pdfActive() ? 20 : 44)];
  if (state.file && state.title.trim().toLowerCase() !== baseName(state.file.name).toLowerCase()) lines.push(`[${baseName(state.file.name)}]`);
  if (audio.duration) lines.push(`(${formatTime(audio.duration)})`);
  if (lines.length) drawTextBox(lines, pdfActive() ? { top: 20, left: 20, size: 24, pad: 20, radius: 12 } : { top: 28, size: 30 });
}

function drawChapter(time) {
  if (pdfActive()) return;   // the page itself is the content: do not hide it behind a title box
  const i = chapterIndexAt(state.chapters, time);
  if (i >= 0) drawTextBox(wrapText(state.chapters[i].title, 43), { cy: H * 0.4, size: 42 });
}

function drawKaraoke(time) {
  const list = cues(), index = locateCue(list, time);
  if (index < 0) return;
  const words = cueWords(list[index]);
  if (!words.length) return;
  const size = 44;
  ctx.font = `700 ${size}px system-ui, -apple-system, "Segoe UI", sans-serif`;
  ctx.textBaseline = 'top'; ctx.textAlign = 'left';
  const space = ctx.measureText(' ').width;
  const lines = layoutWords(words.map(w => w.text), W * 0.82, s => ctx.measureText(s).width);
  const states = karaokeStates(list[index], time);
  const lineHeight = Math.round(size * 1.3);
  const widths = lines.map(line => line.reduce((n, wi) => n + ctx.measureText(words[wi].text).width, 0) + space * (line.length - 1));
  const boxW = Math.max(...widths) + 72, boxH = lineHeight * lines.length + 40;
  const centre = pdfActive() ? H * 0.86 : state.chapters.length || (state.title && $('optTitles').checked) ? H * 0.68 : H * 0.5;
  const y0 = Math.min(H - boxH - 24, centre - boxH / 2);
  ctx.fillStyle = 'rgba(0,0,0,.78)'; roundRect(W / 2 - boxW / 2, y0, boxW, boxH, 18); ctx.fill();
  lines.forEach((line, row) => {
    let x = W / 2 - widths[row] / 2;
    for (const wi of line) {
      const s = states[wi];
      ctx.fillStyle = s === 'done' ? '#fff' : s === 'cur' ? KARAOKE_YELLOW : 'rgba(255,255,255,.62)';
      ctx.fillText(words[wi].text, x, y0 + 20 + row * lineHeight);
      x += ctx.measureText(words[wi].text).width + space;
    }
  });
}

function frame() {
  const time = audio.currentTime || 0;
  pdfSync(time);
  drawCover();
  if ($('optTitles').checked) { drawHeader(); drawChapter(time); }
  if ($('optKaraoke').checked) drawKaraoke(time);
  requestAnimationFrame(frame);
}

// ------------------------------------------------------------- transport
function updateClock() {
  const d = audio.duration || 0;
  $('clock').textContent = `${formatTime(audio.currentTime)} / ${formatTime(d)}`;
  if (!$('seek').matches(':active')) $('seek').value = d ? Math.round(audio.currentTime / d * 1000) : 0;
}
audio.addEventListener('timeupdate', updateClock);
audio.addEventListener('play', () => { $('play').textContent = t('pause'); });
audio.addEventListener('pause', () => { $('play').textContent = t('play'); });
$('play').onclick = () => (audio.paused ? audio.play() : audio.pause());
$('seek').oninput = e => { if (audio.duration) audio.currentTime = e.target.value / 1000 * audio.duration; };

const fullscreenEl = () => document.fullscreenElement || document.webkitFullscreenElement;
$('fs').onclick = () => {
  if (fullscreenEl()) (document.exitFullscreen || document.webkitExitFullscreen).call(document);
  else (stage.requestFullscreen || stage.webkitRequestFullscreen).call(stage);
};
let idleTimer = 0;
const wake = () => { stage.classList.remove('idle'); clearTimeout(idleTimer); idleTimer = setTimeout(() => { if (fullscreenEl() || state.recording) stage.classList.add('idle'); }, 2500); };
stage.addEventListener('mousemove', wake); stage.addEventListener('click', wake);
document.addEventListener('keydown', e => {
  if (e.target.matches('input, textarea, select')) return;
  if (e.code === 'Space') { e.preventDefault(); if (!$('play').disabled) $('play').click(); }
  if (e.key === 'f') $('fs').click();
});

// ---------------------------------------------------------------- inputs
function refreshInfo() {
  const n = cues().length;
  $('subInfo').textContent = n ? t('cues', { n }) : t('noCues');
  const enabled = !!state.file;
  $('whisper').disabled = !enabled;
  $('translate').disabled = !n;
  ['dlSrt', 'dlVtt', 'dlAss'].forEach(id => { $(id).disabled = !n; });
  $('detectChapters').disabled = !n;
  $('trackInsert').disabled = !enabled;
  $('record').disabled = !enabled || !pickRecorderMime(m => window.MediaRecorder && MediaRecorder.isTypeSupported(m));
}

function setAudio(file) {
  if (state.url) URL.revokeObjectURL(state.url);
  state.file = file; state.url = URL.createObjectURL(file);
  audio.src = state.url;
  state.title = state.title || baseName(file.name).replace(/[_]+/g, ' ');
  $('titleText').value = state.title;
  audio.addEventListener('loadedmetadata', () => {
    $('play').disabled = false; $('seek').disabled = false; updateClock();
    showJob(t('loaded', { name: file.name, time: formatTime(audio.duration) }), 100);
    setTimeout(() => { if (!state.job && !state.recording) hideJob(); }, 2500);
  }, { once: true });
  refreshInfo();
}
async function setCover(file) { state.cover = file ? await createImageBitmap(file) : null; }
$('audioFile').onchange = e => { if (e.target.files[0]) setAudio(e.target.files[0]); };
$('coverFile').onchange = e => setCover(e.target.files[0]);
$('titleText').oninput = e => { state.title = e.target.value; };
$('chapterText').oninput = e => { state.chapters = parseChapters(e.target.value); pdfInvalidate(); };
$('subFile').onchange = async e => {
  const file = e.target.files[0];
  if (!file) return;
  setTracks({ orig: parseSubtitles(await file.text()) });
};
$('detectChapters').onclick = () => {
  state.chapters = detectChapters(cues());
  $('chapterText').value = chaptersToText(state.chapters);
  showJob(t('chaptersFound', { n: state.chapters.length }), 100);
  setTimeout(hideJob, 2500);
};

function setTracks(tracks, select = 'orig') {
  state.tracks = { ...state.tracks, ...tracks };
  const sel = $('trackSelect');
  sel.textContent = '';
  sel.add(new Option(t('original'), 'orig'));
  Object.keys(state.tracks).filter(k => k !== 'orig').forEach(k => sel.add(new Option(k, k)));
  state.track = select in state.tracks ? select : 'orig';
  sel.value = state.track;
  refreshInfo();
}
$('trackSelect').onchange = e => { state.track = e.target.value; refreshInfo(); };

// ------------------------------------------------------- new project / example
const hasWork = () => state.file || state.cover || state.pdf.doc || state.title || state.chapters.length || state.tracks.orig.length;

function newProject(ask = true) {
  if (ask && hasWork() && !confirm(t('confirmNew'))) return false;
  if (state.recording) stopRecording(true);
  if (state.job) state.job.cancelled = true;
  audio.pause(); audio.removeAttribute('src'); audio.load();
  if (state.url) URL.revokeObjectURL(state.url);
  Object.assign(state, { file: null, url: '', cover: null, title: '', chapters: [], tracks: { orig: [] }, track: 'orig', job: null });
  ['audioFile', 'coverFile', 'subFile', 'pdfFile'].forEach(id => { $(id).value = ''; });
  state.pdf.offset = 0; setPdf(null);
  $('trackPage').value = ''; $('trackTitle').value = '';
  $('titleText').value = ''; $('chapterText').value = '';
  setTracks({}, 'orig');
  $('play').disabled = true; $('seek').disabled = true; $('play').textContent = t('play');
  updateClock(); hideJob(); refreshInfo();
  return true;
}
$('newProject').onclick = () => newProject(true);

async function loadExample() {
  if (!newProject(true)) return;
  showJob(t('loadingExample'), null);
  try {
    const get = async (url, as) => { const r = await fetch(url); if (!r.ok) throw new Error(`${url}: ${r.status}`); return r[as](); };
    const [audioBlob, coverBlob, meta] = await Promise.all([
      get(`sample/sample.mp3${ASSET_V}`, 'blob'), get(`sample/cover.jpg${ASSET_V}`, 'blob').catch(() => null),
      get(`sample/sample.json${ASSET_V}`, 'json').catch(() => null),
    ]);
    if (meta?.title) { state.title = meta.title; }
    setAudio(new File([audioBlob], 'audiocover-sample.mp3', { type: 'audio/mpeg' }));
    try { if (coverBlob) await setCover(new File([coverBlob], 'cover.jpg', { type: 'image/jpeg' })); } catch { /* the default cover is used */ }
    if (meta) {
      $('speechLang').value = meta.lang || 'en';
      $('chapterText').value = meta.chapters || ''; state.chapters = parseChapters(meta.chapters || '');
      setTracks({ orig: meta.cues || [] });
      if (meta.pdf) {
        const pdfBlob = await get(`${meta.pdf.file}${ASSET_V}`, 'blob');
        state.pdf.offset = meta.pdf.offset || 0;
        await setPdf(new File([pdfBlob], 'sample.pdf', { type: 'application/pdf' }));
      }
    }
    showJob(t('exampleReady'), 100); setTimeout(() => { if (!state.job) hideJob(); }, 4000);
  } catch (error) { showJob(t('failed', { e: error.message || error }), 100); }
}
$('loadExample').onclick = loadExample;

// ------------------------------------------------------- downloads/export
function download(name, text, type = 'text/plain') {
  const url = URL.createObjectURL(new Blob([text], { type: `${type};charset=utf-8` }));
  const a = Object.assign(document.createElement('a'), { href: url, download: name });
  document.body.append(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}
const exportName = ext => exportFileName(baseName(state.file ? state.file.name : 'audiocover'), state.track, ext);
$('dlSrt').onclick = () => download(exportName('srt'), toSrt(cues()), 'application/x-subrip');
$('dlVtt').onclick = () => download(exportName('vtt'), toVtt(cues()), 'text/vtt');
$('dlAss').onclick = () => download(exportName('karaoke.ass'), toAss(cues(), { width: W, height: H }));

// ----------------------------------------------------------------- jobs
function startJob(name) {
  state.job = { name, cancelled: false };
  return state.job;
}
$('jobStop').onclick = () => {
  if (state.recording) { stopRecording(true); return; }
  if (state.job) { state.job.cancelled = true; hideJob(); showJob(t('stopped'), 100); setTimeout(hideJob, 2000); }
};

let transformers = null;
async function loadTransformers() {
  if (!transformers) {
    transformers = await import(TRANSFORMERS_URL);
    transformers.env.allowLocalModels = false;
    if (transformers.env.backends?.onnx?.wasm) transformers.env.backends.onnx.wasm.proxy = true;
  }
  return transformers;
}
const progressReporter = job => info => {
  if (job.cancelled || !info) return;
  if (info.status === 'progress' && info.file) showJob(`${t('downloading', { what: info.file.split('/').pop() })} ${Math.round(info.progress || 0)}%`, info.progress || 0, true);
};

async function decodeMono16k(file) {
  const AC = window.AudioContext || window.webkitAudioContext;
  const ac = new AC();
  try {
    const decoded = await ac.decodeAudioData(await file.arrayBuffer());
    const off = new OfflineAudioContext(1, Math.max(1, Math.ceil(decoded.duration * 16000)), 16000);
    const source = off.createBufferSource();
    source.buffer = decoded; source.connect(off.destination); source.start();
    return (await off.startRendering()).getChannelData(0);
  } finally { ac.close(); }
}

$('whisper').onclick = async () => {
  if (!state.file) return showJob(t('needAudio'), 100);
  const job = startJob('whisper'), button = $('whisper');
  setBusy(button, true);
  try {
    showJob(t('decoding'), null, true);
    const samples = await decodeMono16k(state.file);
    if (job.cancelled) return;
    const { pipeline } = await loadTransformers();
    const size = $('whisperModel').value, language = $('speechLang').value;
    const build = (device, dtype) => pipeline('automatic-speech-recognition', `Xenova/whisper-${size}`,
      { device, dtype, progress_callback: progressReporter(job) });
    let asr;
    try { asr = navigator.gpu ? await build('webgpu', { encoder_model: 'fp32', decoder_model_merged: 'q4' }) : await build('wasm', 'q8'); }
    catch { asr = await build('wasm', 'q8'); }
    if (job.cancelled) return;
    const total = Math.ceil(samples.length / 16000 / 25);
    let chunks = 0;
    showJob(t('transcribing'), 0, true);
    const result = await asr(samples, {
      return_timestamps: 'word', chunk_length_s: 30, stride_length_s: 5,
      ...(language !== 'auto' ? { language, task: 'transcribe' } : {}),
      chunk_callback: () => { chunks += 1; if (!job.cancelled) showJob(t('transcribing'), Math.min(99, chunks / total * 100), true); },
    });
    if (job.cancelled) return;
    const words = (result.chunks || []).map((c, i, all) => ({
      text: c.text, start: c.timestamp[0] ?? 0,
      end: c.timestamp[1] ?? (all[i + 1]?.timestamp[0] ?? (c.timestamp[0] ?? 0) + 0.3),
    }));
    setTracks({ orig: wordsToCues(words) });
    showJob(t('done'), 100); setTimeout(hideJob, 2500);
  } catch (error) { showJob(t('failed', { e: error.message || error }), 100); }
  finally { setBusy(button, false); state.job = null; }
};

$('translate').onclick = async () => {
  const src = $('speechLang').value, dst = $('trLang').value, button = $('translate');
  if (src === 'auto') return showJob(t('needLang'), 100);
  const plan = translationPlan(src, dst);
  if (plan === null) return showJob(t('noPlan', { src, dst }), 100);
  const job = startJob('translate');
  setBusy(button, true);
  try {
    const { pipeline } = await loadTransformers();
    let texts = state.tracks.orig.map(c => c.text);
    for (const [hop, [from, to]] of plan.entries()) {
      const translator = await pipeline('translation', modelFor(from, to), { progress_callback: progressReporter(job) });
      const out = [];
      for (let i = 0; i < texts.length; i += 8) {
        if (job.cancelled) return;
        showJob(t('translating', { i: Math.min(i + 8, texts.length) + hop * texts.length, n: texts.length * plan.length }),
          (i + hop * texts.length) / (texts.length * plan.length) * 100, true);
        const batch = await translator(texts.slice(i, i + 8), { max_new_tokens: 256 });
        out.push(...batch.map(r => r.translation_text));
      }
      texts = out;
    }
    const translated = state.tracks.orig.map((c, i) => ({ start: c.start, end: c.end, text: texts[i] || c.text }));
    setTracks({ [dst]: translated }, dst);
    download(exportName('srt'), toSrt(translated), 'application/x-subrip');   // saved as soon as it is ready
    showJob(t('done'), 100); setTimeout(hideJob, 2500);
  } catch (error) { showJob(t('failed', { e: error.message || error }), 100); }
  finally { setBusy(button, false); state.job = null; }
};

// ----------------------------------------------------------- recording
let mixer = null;
function audioStream() {
  if (!mixer) {
    const AC = window.AudioContext || window.webkitAudioContext;
    const ac = new AC(), source = ac.createMediaElementSource(audio), dest = ac.createMediaStreamDestination();
    source.connect(dest); source.connect(ac.destination);
    mixer = { ac, dest };
  }
  mixer.ac.resume();
  return mixer.dest.stream;
}

function stopRecording(discard = false) {
  const rec = state.recording;
  if (!rec) return;
  rec.discard = discard;
  if (rec.recorder.state !== 'inactive') rec.recorder.stop();
  audio.pause();
}

$('record').onclick = () => {
  if (!state.file) return showJob(t('needAudio'), 100);
  const choice = pickRecorderMime(m => MediaRecorder.isTypeSupported(m));
  if (!choice) return showJob(t('noRecorder'), 100);
  const stream = new MediaStream([...canvas.captureStream(30).getVideoTracks(), ...audioStream().getAudioTracks()]);
  const recorder = new MediaRecorder(stream, { mimeType: choice.mime, videoBitsPerSecond: 4_000_000 });
  const parts = [], button = $('record');
  state.recording = { recorder, discard: false };
  setBusy(button, true);
  recorder.ondataavailable = e => { if (e.data.size) parts.push(e.data); };
  recorder.onstop = () => {
    const rec = state.recording;
    state.recording = null; setBusy(button, false); audio.removeEventListener('timeupdate', progress);
    if (rec && !rec.discard && parts.length) {
      const name = `${baseName(state.file.name)}.${choice.ext}`;
      const url = URL.createObjectURL(new Blob(parts, { type: choice.mime.split(';')[0] }));
      const a = Object.assign(document.createElement('a'), { href: url, download: name });
      document.body.append(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 60000);
      showJob(t('recDone', { name }), 100);
    } else showJob(t('stopped'), 100);
    setTimeout(hideJob, 4000);
  };
  const progress = () => showJob(t('recording', { pct: Math.round(audio.currentTime / (audio.duration || 1) * 100) }),
    audio.currentTime / (audio.duration || 1) * 100, true);
  audio.pause(); audio.currentTime = 0;
  audio.onended = () => { audio.onended = null; stopRecording(false); };
  audio.addEventListener('timeupdate', progress);
  recorder.start(1000);
  audio.play().then(() => { progress(); wake(); }).catch(() => stopRecording(true));
};

// ----------------------------------------------------------------- PDF pages
let pdfLib = null;
async function pdfLibrary() {
  if (!pdfLib) {
    pdfLib = await import(PDFJS_BASE + 'pdf.min.mjs');
    // A cross-origin worker is blocked by browsers: load its source and run it from a blob URL.
    const worker = await (await fetch(PDFJS_BASE + 'pdf.worker.min.mjs')).text();
    pdfLib.GlobalWorkerOptions.workerSrc = URL.createObjectURL(new Blob([worker], { type: 'text/javascript' }));
  }
  return pdfLib;
}
const setPdfInfo = text => { $('pdfInfo').textContent = text; };
const pdfInvalidate = () => { state.pdf.want = -1; };

function refreshPdfUi() {
  const pdf = state.pdf;
  $('pdfShow').disabled = !pdf.doc; $('pdfShow').checked = !!(pdf.doc && pdf.show);
  $('pdfOffset').value = pdf.offset;
  pdfInvalidate();
}

async function setPdf(file) {
  const pdf = state.pdf;
  pdf.token += 1; pdf.cache.clear(); pdf.bitmap = null; pdf.page = 0; pdf.doc = null; pdf.pages = 0; pdf.name = file ? file.name : '';
  if (!file) { pdf.show = false; setPdfInfo(''); refreshPdfUi(); return; }
  setPdfInfo(t('pdfLoading'));
  try {
    const lib = await pdfLibrary();
    pdf.doc = await lib.getDocument({ data: new Uint8Array(await file.arrayBuffer()) }).promise;
    pdf.pages = pdf.doc.numPages;
    pdf.show = true;   // choosing a PDF turns the page display on
    setPdfInfo('');
  } catch (error) { pdf.doc = null; setPdfInfo(t('pdfFailed', { e: error.message || error })); }
  refreshPdfUi();
}

async function showPdfPage(n) {
  const pdf = state.pdf, token = pdf.token;
  if (pdf.cache.has(n)) { pdf.bitmap = pdf.cache.get(n); pdf.page = n; return; }
  const page = await pdf.doc.getPage(n);
  const base = page.getViewport({ scale: 1 }), viewport = page.getViewport({ scale: 1080 / base.height });
  const canvas = document.createElement('canvas');
  canvas.width = Math.ceil(viewport.width); canvas.height = Math.ceil(viewport.height);
  await page.render({ canvasContext: canvas.getContext('2d'), viewport }).promise;
  if (token !== pdf.token) return;                       // another PDF was loaded meanwhile
  pdf.cache.set(n, canvas);
  if (pdf.cache.size > 6) pdf.cache.delete(pdf.cache.keys().next().value);
  if (pdf.want === n) { pdf.bitmap = canvas; pdf.page = n; }
}

/** Called every frame: shows the page of the track playing at `time` (cheap when nothing changes). */
function pdfSync(time) {
  const pdf = state.pdf;
  if (!pdf.show || !pdf.doc) return;
  const target = pageForTime(state.chapters, time, pdf.offset, state.file ? state.file.name : '');
  const wanted = target ? target.real : 0;
  if (wanted === pdf.want) return;
  pdf.want = wanted;
  if (!target) { setPdfInfo(t('pdfNoPage')); return; }          // keep the previous page on screen
  if (target.real < 1 || target.real > pdf.pages) {
    pdf.bitmap = null; setPdfInfo(t('pdfOut', { real: target.real, pages: pdf.pages })); return;
  }
  setPdfInfo(t('pdfInfo', { media: target.media, real: target.real, pages: pdf.pages }));
  showPdfPage(target.real).catch(error => setPdfInfo(t('pdfFailed', { e: error.message || error })));
}

$('pdfFile').onchange = e => setPdf(e.target.files[0] || null);
$('pdfShow').onchange = e => { state.pdf.show = e.target.checked; pdfInvalidate(); };
const setPdfOffset = value => {
  state.pdf.offset = Math.max(-9999, Math.min(9999, parseInt(value, 10) || 0));
  $('pdfOffset').value = state.pdf.offset; pdfInvalidate();
};
$('pdfOffset').onchange = e => setPdfOffset(e.target.value);
$('pdfOffsetMinus').onclick = () => setPdfOffset(state.pdf.offset - 1);
$('pdfOffsetPlus').onclick = () => setPdfOffset(state.pdf.offset + 1);

$('trackInsert').onclick = () => {
  const text = insertChapterLine($('chapterText').value, audio.currentTime || 0, $('trackPage').value, $('trackTitle').value);
  $('chapterText').value = text; state.chapters = parseChapters(text);
  $('trackTitle').value = ''; pdfInvalidate();
};

// ---------------------------------------------------------------- start
(() => {
  const mac = /Mac/i.test(navigator.platform || navigator.userAgent);
  $('platform').textContent = mac ? t('macos') : t('otherOs');
  const choice = window.MediaRecorder ? pickRecorderMime(m => MediaRecorder.isTypeSupported(m)) : null;
  $('recInfo').textContent = choice ? `${choice.ext === 'mp4' ? t('mp4') : t('webm')} ${t('recNote')}` : t('noRecorder');
  refreshInfo();
  requestAnimationFrame(frame);
})();

// Exposed for automated tests.
window.__audiocover = { state, cues, setTracks, pdfSync };
