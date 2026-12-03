"""Pure logic of the web edition (web/core.js), exercised with Node."""
import subprocess
import unittest
from pathlib import Path

CORE = Path(__file__).resolve().parents[1] / 'web' / 'core.js'


def run_js(body):
    script = f"import * as c from {CORE.as_uri()!r};\nimport assert from 'node:assert/strict';\n{body}"
    result = subprocess.run(['node', '--input-type=module', '-e', script], capture_output=True, text=True)
    return result


class WebCoreTests(unittest.TestCase):
    def check(self, body):
        result = run_js(body)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_subtitle_parsing_and_export_roundtrip(self):
        self.check(r'''
const srt = '﻿1\r\n00:00:01,000 --> 00:00:03,500\r\nHola <i>mundo</i>\r\n\r\n2\r\n00:01:00,000 --> 00:01:02,000\r\nAdios\r\n';
const cues = c.parseSubtitles(srt);
assert.deepEqual(cues, [{start: 1, end: 3.5, text: 'Hola mundo'}, {start: 60, end: 62, text: 'Adios'}]);
assert.equal(c.toSrt(cues), '1\n00:00:01,000 --> 00:00:03,500\nHola mundo\n\n2\n00:01:00,000 --> 00:01:02,000\nAdios\n');
assert.deepEqual(c.parseSubtitles(c.toVtt(cues)), cues);
assert.ok(c.toVtt(cues).startsWith('WEBVTT\n\n00:00:01.000 --> 00:00:03.500'));
''')

    def test_ass_karaoke_uses_real_words_boxed_and_centred(self):
        self.check(r'''
const cue = {start: 101, end: 103, text: 'hola mundo', words: [{start: 101, end: 101.5, text: ' hola'}, {start: 101.6, end: 103, text: ' mundo'}]};
const ass = c.toAss([cue, {start: 104, end: 105, text: 'adios'}]);
assert.ok(ass.includes('Dialogue: 0,0:01:41.00,0:01:43.00,Karaoke,,0,0,0,,{\\kf60}hola {\\kf140}mundo'), ass);
assert.ok(ass.includes('{\\kf100}adios'));          // no real words: estimated
assert.ok(ass.includes(',3,14,0,5,'));               // boxed, centred
assert.deepEqual(c.karaokeStates(cue, 101.2), ['cur', '']);
assert.deepEqual(c.karaokeStates(cue, 102), ['done', 'cur']);
// edited text invalidates the real word times
assert.deepEqual(c.cueWords({...cue, text: 'hola mundo cruel'}).map(w => w.text), ['hola', 'mundo', 'cruel']);
''')

    def test_chapters_parse_detect_and_format(self):
        self.check(r'''
const text = '00:00:00 Opening\n0:12:30 Chapter 1\n0:05:00 out of order\nnoise\n1:00:00 End';
const chapters = c.parseChapters(text);
assert.deepEqual(chapters.map(x => x.start), [0, 750, 3600]);
assert.equal(c.chaptersToText(chapters), '00:00:00 Opening\n00:12:30 Chapter 1\n01:00:00 End');
const cues = [{start: 5, end: 6, text: '  CAPÍTULO   uno ' + 'palabra '.repeat(12)}, {start: 9, end: 10, text: 'Chapters of life'},
              {start: 20, end: 21, text: 'kapitel zwei'}, {start: 30, end: 31, text: 'Chapter'}];
const found = c.detectChapters(cues);
assert.deepEqual(found.map(x => x.start), [5, 20, 30]);        // "Chapters" is a different word
assert.ok(found[0].title.length <= 50 && found[0].title.startsWith('CAPÍTULO uno'));
assert.equal(c.chapterIndexAt(chapters, 800), 1);
assert.equal(c.chapterIndexAt(chapters, -1), -1);
''')

    def test_whisper_words_group_into_cues(self):
        self.check(r'''
const w = (text, start, end) => ({text, start, end});
const words = [w(' Hola', 0, .4), w(' mundo.', .5, 1), w(' Esto', 1.1, 1.4), w(' sigue', 1.5, 2), w(' mucho', 2.1, 2.5), w(' tiempo', 2.6, 3),
               w(' despues', 6, 6.5), w(' vuelve', 6.6, 7)];
const cues = c.wordsToCues(words);
assert.equal(cues.length, 2);                                      // pause of 3 s splits
assert.equal(cues[0].text, 'Hola mundo. Esto sigue mucho tiempo');
assert.equal(cues[0].start, 0); assert.equal(cues[1].start, 6);
assert.equal(c.locateCue(cues, 0.2), 0);
assert.equal(c.locateCue(cues, 4), -1);
assert.equal(c.locateCue(cues, 6.5), 1);
''')

    def test_translation_plan_matches_available_models(self):
        self.check(r'''
assert.deepEqual(c.translationPlan('es', 'en'), [['es', 'en']]);
assert.deepEqual(c.translationPlan('de', 'it'), [['de', 'en'], ['en', 'it']]);
assert.equal(c.translationPlan('pt', 'en'), null);                // no Portuguese models
assert.equal(c.translationPlan('es', 'pt'), null);
assert.deepEqual(c.translationPlan('es', 'es'), []);
assert.equal(c.modelFor('es', 'en'), 'Xenova/opus-mt-es-en');
''')

    def test_layout_wrap_and_recorder_choice(self):
        self.check(r'''
const lines = c.layoutWords(['aaaa', 'bbbb', 'cc', 'dddddd'], 11, s => s.length);   // space = 1
assert.deepEqual(lines, [[0, 1], [2, 3]]);
assert.deepEqual(c.wrapText('uno dos tres cuatro', 8), ['uno dos', 'tres', 'cuatro']);
assert.deepEqual(c.pickRecorderMime(m => m.startsWith('video/mp4')), {mime: 'video/mp4;codecs=avc1.42E01E,mp4a.40.2', ext: 'mp4'});
assert.deepEqual(c.pickRecorderMime(m => m === 'video/webm'), {mime: 'video/webm', ext: 'webm'});
assert.equal(c.pickRecorderMime(() => false), null);
assert.equal(c.formatTime(3725), '1:02:05'); assert.equal(c.formatTime(65), '1:05');
assert.equal(c.parseTimestamp('1:02:03,5'), 3723.5); assert.equal(c.parseTimestamp('bad'), null);
''')

    def test_pdf_page_for_time_uses_track_digits_global_offset_and_file_name(self):
        self.check(r'''
const chapters = c.parseChapters('00:00:00 001 Welcome\n00:00:09 004 Next\n00:00:30 Unnumbered');
assert.deepEqual(c.pageForTime(chapters, 3, 1), {media: 1, real: 2});          // preface of 1 page
assert.deepEqual(c.pageForTime(chapters, 10, 4), {media: 4, real: 8});
assert.equal(c.pageForTime(chapters, 31, 0), null);                              // numbered tracks exist: no guess
assert.deepEqual(c.pageForTime([], 5, 2, '010_unit.mp3'), {media: 10, real: 12});   // file name is the fallback
assert.deepEqual(c.pageForTime(c.parseChapters('00:00:00 Intro'), 1, 0, '012_x'), {media: 12, real: 12});
assert.equal(c.pageForTime([], 1, 0, 'plain'), null);
assert.equal(c.leadingPage('Intro'), null); assert.equal(c.leadingPage('  007 Unit'), 7);
''')

    def test_insert_track_line_keeps_the_list_sorted_and_replaces_the_same_second(self):
        self.check(r'''
let text = '00:00:00 001 Welcome\n00:05:00 004 Later';
text = c.insertChapterLine(text, 125.7, 12, 'Unit 1');
assert.equal(text, '00:00:00 001 Welcome\n00:02:05 012 Unit 1\n00:05:00 004 Later');
text = c.insertChapterLine(text, 125.2, 13, 'Fixed');                              // same second: replaced
assert.equal(text, '00:00:00 001 Welcome\n00:02:05 013 Fixed\n00:05:00 004 Later');
assert.equal(c.insertChapterLine('', 3, '', ''), '00:00:03 Track');
assert.equal(c.insertChapterLine('', 3725, 7, ''), '01:02:05 007');
''')

    def test_export_names_use_underscore_language_suffix(self):
        self.check(r'''
assert.equal(c.exportFileName('My book', 'orig', 'srt'), 'My book.srt');
assert.equal(c.exportFileName('My book', 'es', 'srt'), 'My book_es.srt');
assert.equal(c.exportFileName('My book', 'de', 'karaoke.ass'), 'My book_de.karaoke.ass');
assert.equal(c.exportFileName('x', undefined, 'vtt'), 'x.vtt');
''')


if __name__ == '__main__':
    unittest.main()
