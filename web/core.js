// Pure logic of the AudioCover web edition. No DOM access: unit-tested with Node.

export const PAIRS = new Set([
  'de-en', 'de-es', 'de-fr', 'en-de', 'en-es', 'en-fr', 'en-it', 'es-de', 'es-en',
  'es-fr', 'es-it', 'fr-de', 'fr-en', 'fr-es', 'it-en', 'it-es', 'it-fr',
]);

export const KARAOKE_YELLOW = '#ffd400';

/** [[from, to], ...] translation hops using the in-browser opus-mt models, or null if impossible. */
export function translationPlan(src, dst) {
  if (!src || !dst) return null;
  if (src === dst) return [];
  if (PAIRS.has(`${src}-${dst}`)) return [[src, dst]];
  if (PAIRS.has(`${src}-en`) && PAIRS.has(`en-${dst}`)) return [[src, 'en'], ['en', dst]];
  return null;
}

export const modelFor = (from, to) => `Xenova/opus-mt-${from}-${to}`;

export function formatTime(seconds, forceHours = false) {
  const total = Math.max(0, Math.floor(seconds || 0));
  const h = Math.floor(total / 3600), m = Math.floor(total / 60) % 60, s = total % 60;
  const mm = String(m).padStart(2, '0'), ss = String(s).padStart(2, '0');
  return h || forceHours ? `${h}:${mm}:${ss}` : `${m}:${ss}`;
}

export function parseTimestamp(text) {
  const match = /^(?:(\d+):)?(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?$/.exec(String(text).trim());
  if (!match) return null;
  const [, h, m, s, ms] = match;
  return Number(h || 0) * 3600 + Number(m) * 60 + Number(s) + (ms ? Number(ms.padEnd(3, '0')) / 1000 : 0);
}

export const normalize = text => String(text).normalize('NFD').replace(/[̀-ͯ]/g, '')
  .toLowerCase().replace(/\s+/g, ' ').trim();

// ---------------------------------------------------------------- chapters
/** "HH:MM:SS Title" lines -> [{start, title}], strictly ascending (out-of-order lines are dropped). */
export function parseChapters(text) {
  const chapters = [];
  for (const line of String(text).split(/\r?\n/)) {
    const match = /^\s*(\d+(?::\d{1,2}){1,2})\s+(.+?)\s*$/.exec(line);
    if (!match) continue;
    const start = parseTimestamp(match[1]);
    if (start === null || (chapters.length && start <= chapters[chapters.length - 1].start)) continue;
    chapters.push({ start, title: match[2] });
  }
  return chapters;
}

export const chaptersToText = chapters =>
  chapters.map(c => `${formatTime(c.start, true).replace(/^(\d):/, '0$1:')} ${c.title}`).join('\n');

const CHAPTER_WORD = /^(capitulo|chapter|kapitel)(?![\p{L}\p{N}])/u;

/** Subtitle lines that start with Capitulo/Chapter/Kapitel become chapters (title: first 50 characters). */
export function detectChapters(cues, limit = 50) {
  const chapters = [];
  for (const cue of cues) {
    if (!CHAPTER_WORD.test(normalize(cue.text))) continue;
    if (chapters.length && cue.start <= chapters[chapters.length - 1].start) continue;
    chapters.push({ start: cue.start, title: cue.text.replace(/\s+/g, ' ').trim().slice(0, limit).trimEnd() });
  }
  return chapters;
}

export function chapterIndexAt(chapters, time) {
  let found = -1;
  for (let i = 0; i < chapters.length && chapters[i].start <= time; i++) found = i;
  return found;
}

// --------------------------------------------------------------- subtitles
export function parseSubtitles(text) {
  const clean = String(text).replace(/^﻿/, '').replace(/\r\n?/g, '\n');
  const cues = [];
  for (const block of clean.split(/\n{2,}/)) {
    const lines = block.split('\n').filter(line => line.trim() !== '');
    const at = lines.findIndex(line => line.includes('-->'));
    if (at < 0) continue;
    const [a, b] = lines[at].split('-->').map(part => part.trim().split(/\s+/)[0]);
    const start = parseTimestamp(a), end = parseTimestamp(b);
    const body = lines.slice(at + 1).join(' ').replace(/<[^>]+>/g, '').replace(/\s+/g, ' ').trim();
    if (start === null || end === null || !body) continue;
    cues.push({ start, end, text: body });
  }
  return cues;
}

const pad = (n, size = 2) => String(n).padStart(size, '0');
function clock(seconds, comma) {
  const ms = Math.max(0, Math.round(seconds * 1000));
  const h = Math.floor(ms / 3600000), m = Math.floor(ms / 60000) % 60, s = Math.floor(ms / 1000) % 60;
  return `${pad(h)}:${pad(m)}:${pad(s)}${comma ? ',' : '.'}${pad(ms % 1000, 3)}`;
}

export const toSrt = cues => cues.map((cue, i) =>
  `${i + 1}\n${clock(cue.start, true)} --> ${clock(cue.end, true)}\n${cue.text}\n`).join('\n');

export const toVtt = cues => 'WEBVTT\n\n' + cues.map(cue =>
  `${clock(cue.start, false)} --> ${clock(cue.end, false)}\n${cue.text}\n`).join('\n');

/** Per-word timing: real Whisper times while they still match the text, else spread by length. */
export function cueWords(cue) {
  const squash = s => String(s).replace(/\s+/g, '');
  if (cue.words && cue.words.length && squash(cue.words.map(w => w.text).join('')) === squash(cue.text)) {
    return cue.words.map(w => ({ start: w.start, end: w.end, text: String(w.text).trim() })).filter(w => w.text);
  }
  const tokens = String(cue.text).split(/\s+/).filter(Boolean);
  if (!tokens.length) return [];
  const weights = tokens.map(t => t.length + 1), total = weights.reduce((a, b) => a + b, 0);
  const span = Math.max(0.1, cue.end - cue.start);
  let acc = 0;
  return tokens.map((text, i) => {
    const start = cue.start + span * acc / total;
    acc += weights[i];
    return { start, end: cue.start + span * acc / total, text };
  });
}

/** 'done' | 'cur' | '' for each word of the cue at `time`. */
export function karaokeStates(cue, time) {
  return cueWords(cue).map(w => (time >= w.end ? 'done' : time >= w.start ? 'cur' : ''));
}

function assClock(seconds) {
  const cs = Math.max(0, Math.round(seconds * 100));
  const h = Math.floor(cs / 360000), m = Math.floor(cs / 6000) % 60, s = Math.floor(cs / 100) % 60;
  return `${h}:${pad(m)}:${pad(s)}.${pad(cs % 100)}`;
}

/** ASS with \kf karaoke on a dark box (VLC/mpv). */
export function toAss(cues, { width = 1280, height = 720, fontSize = 44, font = 'Arial' } = {}) {
  const out = ['[Script Info]', 'ScriptType: v4.00+', `PlayResX: ${width}`, `PlayResY: ${height}`, 'WrapStyle: 0', '',
    '[V4+ Styles]',
    'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
    `Style: Karaoke,${font},${fontSize},&H00D4FF,&H00FFFFFF,&H4D000000,&H4D000000,-1,0,0,0,100,100,0,0,3,14,0,5,90,90,0,1`,
    '', '[Events]', 'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text'];
  for (const cue of cues) {
    const words = cueWords(cue);
    if (!words.length) continue;
    const end = Math.max(cue.end, words[words.length - 1].end);
    let text = words[0].start - cue.start > 0.01 ? `{\\k${Math.round((words[0].start - cue.start) * 100)}}` : '';
    words.forEach((w, i) => {
      const next = i + 1 < words.length ? words[i + 1].start : end;
      const safe = w.text.replace(/[{}]/g, m => (m === '{' ? '(' : ')')).replace(/\\/g, '/');
      text += `{\\kf${Math.max(1, Math.round((next - w.start) * 100))}}${safe}${i + 1 < words.length ? ' ' : ''}`;
    });
    out.push(`Dialogue: 0,${assClock(cue.start)},${assClock(end)},Karaoke,,0,0,0,,${text}`);
  }
  return out.join('\n') + '\n';
}

/** Whisper word chunks [{text, start, end}] -> readable cues keeping the word times. */
export function wordsToCues(words, { maxChars = 84, maxGap = 0.9, maxDuration = 7 } = {}) {
  const cues = [];
  let current = [];
  const flush = () => {
    if (!current.length) return;
    const text = current.map(w => w.text).join('').replace(/\s+/g, ' ').trim();
    if (text) cues.push({ start: current[0].start, end: current[current.length - 1].end, text, words: current });
    current = [];
  };
  for (const word of words) {
    if (!String(word.text).trim()) continue;
    const last = current[current.length - 1];
    const chars = current.reduce((n, w) => n + w.text.length, 0);
    if (last && (word.start - last.end > maxGap || chars + word.text.length > maxChars
        || word.end - current[0].start > maxDuration)) flush();
    current.push(word);
    const text = current.map(w => w.text).join('');
    if (/[.!?…]["'”’)]*$/.test(word.text.trim()) && text.length >= 24) flush();
  }
  flush();
  return cues;
}

export function locateCue(cues, time) {
  let lo = 0, hi = cues.length - 1, found = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (cues[mid].start <= time) { found = mid; lo = mid + 1; } else hi = mid - 1;
  }
  return found >= 0 && time < Math.max(cues[found].end, cues[found].start + 0.05) ? found : -1;
}

// ------------------------------------------------------------------ layout
/** Greedy word wrap: returns lines of word indices. measure(text) -> pixel width. */
export function layoutWords(words, maxWidth, measure) {
  const space = measure(' ');
  const lines = [];
  let line = [], used = 0;
  words.forEach((word, index) => {
    const width = measure(word);
    if (line.length && used + space + width > maxWidth) { lines.push(line); line = []; used = 0; }
    used += (line.length ? space : 0) + width;
    line.push(index);
  });
  if (line.length) lines.push(line);
  return lines;
}

/** Wrap plain text to at most `limit` characters per line (header box). */
export function wrapText(text, limit) {
  const lines = [];
  let line = '';
  for (const word of String(text).split(/\s+/).filter(Boolean)) {
    if (line && line.length + 1 + word.length > limit) { lines.push(line); line = word; }
    else line = line ? `${line} ${word}` : word;
  }
  if (line) lines.push(line);
  return lines;
}

/** Best MediaRecorder container: MP4 where the browser can (Safari, recent Chrome), otherwise WebM. */
export function pickRecorderMime(isSupported) {
  const candidates = [
    ['video/mp4;codecs=avc1.42E01E,mp4a.40.2', 'mp4'], ['video/mp4;codecs=avc1,mp4a.40.2', 'mp4'], ['video/mp4', 'mp4'],
    ['video/webm;codecs=vp9,opus', 'webm'], ['video/webm;codecs=vp8,opus', 'webm'], ['video/webm', 'webm'],
  ];
  const hit = candidates.find(([mime]) => isSupported(mime));
  return hit ? { mime: hit[0], ext: hit[1] } : null;
}

// ------------------------------------------------------------ PDF pages
/** Leading digits of a title or file name are its book page ("010 Unit 1" -> 10). */
export function leadingPage(title) {
  const match = /^\s*(\d+)/.exec(String(title));
  return match ? parseInt(match[1], 10) : null;
}

/**
 * Page to show at `time`: the current chapter's leading digits (the page the track starts on) plus one
 * global offset. With no numbered chapters at all, the audio file's own leading digits are used.
 * Returns {media, real} or null when there is no page for this moment.
 */
export function pageForTime(chapters, time, offset = 0, fileName = '') {
  const i = chapterIndexAt(chapters, time);
  let media = i >= 0 ? leadingPage(chapters[i].title) : null;
  if (media === null && !chapters.some(c => leadingPage(c.title) !== null)) media = leadingPage(fileName);
  return media === null ? null : { media, real: media + offset };
}

/** Insert (or replace) a track line "HH:MM:SS 010 Title" keeping the list sorted by time. */
export function insertChapterLine(text, time, page, title = '') {
  const list = parseChapters(text).filter(c => Math.abs(c.start - Math.floor(time)) >= 1);
  const label = [page !== null && page !== undefined && page !== '' ? String(page).padStart(3, '0') : '', String(title).trim()]
    .filter(Boolean).join(' ') || 'Track';
  list.push({ start: Math.floor(time), title: label });
  list.sort((a, b) => a.start - b.start);
  return chaptersToText(list);
}

/** "<base>.srt" for the original, "<base>_<lang>.srt" for a translation (e.g. project_es.srt). */
export const exportFileName = (base, track, ext) => `${base}${!track || track === 'orig' ? '' : '_' + track}.${ext}`;

export const baseName = file => String(file || 'audio').replace(/\.[^.]+$/, '');
