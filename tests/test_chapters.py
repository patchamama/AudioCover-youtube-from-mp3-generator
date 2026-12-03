"""Chapter formats, startup consent, and transcript alignment regressions."""
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'
PAIRS = 'Opening Credits\r\n0:19\r\n\r\nCapítulo 1\r\n1:33\r\n\r\nCapítulo 2\r\n15:55\r\n'
EXPECTED = '00:00:00 Opening Credits\n00:00:19 Capítulo 1\n00:01:52 Capítulo 2\n'


class ChapterTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mp3cover-chapters-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        source = SCRIPT.read_text()
        self.helper = self.root / 'helper.py'
        self.helper.write_text(source.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0])
        self.library = self.root / 'library.sh'
        self.library.write_text(source.rsplit('\nmain "$@"', 1)[0])
        spec = importlib.util.spec_from_file_location('chapter_helper', self.helper)
        self.app = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.app)
        self.index = self.root / 'book.txt'
        self.index.write_bytes(PAIRS.encode())
        (self.root / 'book.mp3').write_bytes(b'fixture')

    def cli(self, *args):
        return subprocess.run([sys.executable, str(self.helper), 'chapters', str(self.index), *args],
                              capture_output=True, text=True)

    def prepare(self, answer):
        return subprocess.run(['bash', '-c', 'source "$1"; PY="$2"; APP_PY="$3"; prepare_chapter_indexes',
                               'test', str(self.library), sys.executable, str(self.helper)],
                              cwd=self.root, input=answer, capture_output=True, text=True)

    def test_audible_conversion_is_cumulative_and_backed_up(self):
        original = self.index.read_bytes()
        inspected = self.cli('--inspect')
        self.assertEqual((inspected.returncode, inspected.stdout), (0, 'audible\n'))
        result = self.cli('--convert-audible')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.index.read_text(), EXPECTED)
        self.assertEqual(Path(str(self.index) + '.chapters.bak').read_bytes(), original)
        result = self.cli()
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (0, '00:00:00\tOpening Credits\n00:00:19\tCapítulo 1\n00:01:52\tCapítulo 2\n', ''))

    def test_link_only_txt_next_to_a_downloaded_video_is_not_a_chapter_index(self):
        """Regression: «<video>.txt» holding only a YouTube link made startup fail with
        'No valid chapter lines found' / 'Índice de capítulos no válido'."""
        (self.root / 'book.txt').write_text('0:00 Intro\n')           # a real chapter index keeps working
        (self.root / 'clip_youtube_[abc].mp4').write_bytes(b'fixture')
        link = self.root / 'clip_youtube_[abc].txt'
        link.write_text('https://youtu.be/abc?si=xyz\n')
        before = link.read_bytes()
        inspected = subprocess.run([sys.executable, str(self.helper), 'chapters', str(link), '--inspect'],
                                   capture_output=True, text=True)
        self.assertEqual((inspected.returncode, inspected.stdout, inspected.stderr), (0, 'link\n', ''))
        plain = subprocess.run([sys.executable, str(self.helper), 'chapters', str(link)], capture_output=True, text=True)
        self.assertEqual((plain.returncode, plain.stdout), (0, ''))
        result = self.prepare('')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(link.read_bytes(), before)                   # never rewritten or backed up
        self.assertFalse(Path(str(link) + '.chapters.bak').exists())
        # a text that is not a lone link, or has an invalid index, is still reported
        link.write_text('not a link and no chapters\n')
        self.assertNotEqual(self.prepare('').returncode, 0)

    def test_legacy_format_unchanged(self):
        self.index.write_text('  0:00 Intro\n\n01:02:03 Main ---\n')
        original = self.index.read_bytes()
        result = self.cli()
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (0, '0:00\tIntro\n01:02:03\tMain\n', ''))
        self.assertEqual(self.index.read_bytes(), original)

    def test_legacy_shell_parser_skips_notes_and_preserves_timestamps(self):
        self.index.write_text('# Chapters\n  0:00 Intro\nA note\n01:02:03 Main ---\n')
        result = subprocess.run(['bash', '-c', 'source "$1"; PY="$2"; APP_PY="$3"; parse_chapters "$4"',
            'test', str(self.library), sys.executable, str(self.helper), str(self.index)],
            capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (0, '0:00\tIntro\n01:02:03\tMain\n', ''))
        self.assertEqual(self.prepare('').returncode, 0)


    def test_startup_yes_converts_and_second_run_does_not_prompt(self):
        result = self.prepare('sí\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Audible', result.stderr)
        self.assertEqual(self.index.read_text(), EXPECTED)
        again = self.prepare('')
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertNotIn('Audible', again.stderr)

    def test_startup_decline_or_eof_preserves_original(self):
        original = self.index.read_bytes()
        for answer in ('no\n', ''):
            with self.subTest(answer=answer):
                result = self.prepare(answer)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.index.read_bytes(), original)
                self.assertFalse(Path(str(self.index) + '.chapters.bak').exists())

    def test_invalid_pairs_and_nonascending_starts_are_rejected_without_writes(self):
        for text in ('Name\n0:99\n', 'Name\n', '0:10 One\n0:05 Two\n'):
            with self.subTest(text=text):
                self.index.write_text(text)
                original = self.index.read_bytes()
                result = self.cli('--convert-audible')
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.index.read_bytes(), original)
                self.assertFalse(Path(str(self.index) + '.chapters.bak').exists())


    def test_aligns_numbered_multilingual_and_named_chapters(self):
        old = [(0, 'Opening Credits'), (19, 'Capítulo 1'), (112, 'Capítulo 2'),
               (180, 'Training Basics'), (250, 'Kapitel 3')]
        segments = [[0, 2, 'Opening Credits.'], [25, 27, 'Chapter 1.'],
                    [90, 93, 'We refer to chapter 2 in this sentence.'],
                    [130, 132, 'Capítulo'], [132, 134, 'dos.'],
                    [200, 202, 'Training'], [202, 204, 'Basics.'], [260, 262, 'Kapitel drei.'],
                    [300, 302, 'Chapter 10.']]
        chapters, missed = self.app.align_chapters(old, segments)
        self.assertEqual(chapters, [(0, 'Opening Credits'), (25, 'Chapter 1.'),
                                    (130, 'Capítulo dos.'), (200, 'Training Basics'), (260, 'Kapitel drei.')])
        self.assertEqual(missed, [])

    def test_detected_title_is_full_line_capped_at_50_chars_ignoring_case_accents_spaces(self):
        long = 'CAPÍTULO   uno ' + 'palabra ' * 12
        chapters, missed = self.app.align_chapters([(0, 'Capítulo 1')], [[7, 9, long]])
        self.assertEqual(missed, [])
        self.assertEqual(chapters, [(7, ' '.join(long.split())[:50].rstrip())])
        self.assertLessEqual(len(chapters[0][1]), 50)
        chapters, _ = self.app.align_chapters([], [[3, 4, 'kapitel   ZWEI: Äpfel']])
        self.assertEqual(chapters, [(3, 'kapitel ZWEI: Äpfel')])

    def test_detection_without_txt_and_number_boundaries(self):
        chapters, missed = self.app.align_chapters([], [[1, 2, 'Chapter 1.'],
            [5, 6, 'Chapter 10.'], [10, 11, 'Kapitel zwei.'], [15, 16, 'Capítulo 3.']])
        self.assertEqual([c[0] for c in chapters], [1, 5, 10, 15])
        self.assertEqual(missed, [])
        chapters, missed = self.app.align_chapters([(0, 'Capítulo 1')], [[5, 6, 'Chapter 10.']])
        self.assertEqual(chapters, [(0, 'Capítulo 1')])
        self.assertEqual(missed, ['Capítulo 1'])

    def test_unmatched_estimates_preserved_or_retimed_when_they_conflict(self):
        chapters, missed = self.app.align_chapters([(0, 'Intro'), (30, 'Missing'), (60, 'Chapter 2')],
                                                 [[70, 72, 'Chapter 2.']])
        self.assertEqual(chapters, [(0, 'Intro'), (30, 'Missing'), (70, 'Chapter 2.')])
        self.assertEqual(missed, ['Intro', 'Missing'])
        fixed, missed = self.app.align_chapters([(0, 'Chapter 1'), (30, 'Missing')], [[50, 52, 'Chapter 1.']])
        self.assertEqual(fixed, [(50, 'Chapter 1.'), (80, 'Missing')])
        self.assertEqual(missed, ['Missing'])
        fixed, missed = self.app.align_chapters([(0, 'Chapter 1'), (30, 'Missing')],
            [[50, 52, 'Chapter 1.']], duration=100, nominal_duration=60)
        self.assertEqual(fixed, [(50, 'Chapter 1.'), (75, 'Missing')])

    def test_unmatched_tail_fits_audio_and_middle_uses_matched_anchors(self):
        old = [(0, 'Intro'), (19, 'Chapter 1'), (112, 'Chapter 2'),
               (117, 'Missing 1'), (125, 'Missing 2')]
        fixed, missed = self.app.align_chapters(old, [[116,118,'Chapter 1.'],[200,202,'Chapter 2.']],
                                              duration=220, nominal_duration=130)
        self.assertEqual([start for start, _ in fixed], [0, 116, 200, 206, 214])
        self.assertEqual(missed, ['Intro', 'Missing 1', 'Missing 2'])
        middle, missed = self.app.align_chapters([(0,'Chapter 1'),(30,'Missing'),(60,'Chapter 2')],
                                                [[50,52,'Chapter 1'],[100,102,'Chapter 2']])
        self.assertEqual(middle, [(50,'Chapter 1'),(75,'Missing'),(100,'Chapter 2')])


    def test_conflicting_chapter_job_saves_estimates_and_keeps_original_backup(self):
        self.index.write_text('0:00 Chapter 1\n0:30 Missing\n')
        backup = Path(str(self.index) + '.chapters.bak')
        original = b'Chapter 1\r\n0:30\r\nMissing\r\n0:30\r\n'
        backup.write_bytes(original)
        state = self.root / '.mp3cover'; (state / 'subs').mkdir(parents=True)
        (state / 'subs/book.json').write_text(json.dumps({'segments': [[50,52,'Chapter 1.']]}))
        transcriber = SimpleNamespace(model='small', language='en', backend=None)
        app = self.app.App(self.root, 'final.mp4', str(SCRIPT), transcriber, 10)
        self.app.duration_of = lambda path: 100
        job = self.app.Job()
        app.task_chapters(job, ['book'])
        expected = '00:00:50 Chapter 1.\n00:01:15 Missing\n'
        self.assertEqual(self.index.read_text(), expected)
        self.assertEqual(backup.read_bytes(), original)
        self.assertTrue(any('estimated time' in line and 'Missing' in line for line in job.log))
        app.task_chapters(job, ['book'])
        self.assertEqual(self.index.read_text(), expected)
        self.assertEqual(backup.read_bytes(), original)

    def test_impossible_match_spacing_preserves_index_and_backup(self):
        self.index.write_text('0:00 Chapter 1\n0:01 Missing\n0:02 Chapter 2\n')
        original = self.index.read_bytes()
        state = self.root / '.mp3cover'; (state / 'subs').mkdir(parents=True)
        (state / 'subs/book.json').write_text(json.dumps({'segments': [[50,51,'Chapter 1.'],[51,52,'Chapter 2.']]}))
        transcriber = SimpleNamespace(model='small', language='en', backend=None)
        app = self.app.App(self.root, 'final.mp4', str(SCRIPT), transcriber, 10)
        self.app.duration_of = lambda path: 100
        job = self.app.Job()
        with self.assertRaisesRegex(ValueError, 'Not enough room'):
            app.task_chapters(job, ['book'])
        self.assertEqual(self.index.read_bytes(), original)
        self.assertFalse(Path(str(self.index) + '.chapters.bak').exists())


    def test_chapter_job_reuses_cache_and_exposes_index_offsets(self):
        self.index.write_text('0:00 Intro\n0:20 Chapter 1\n')
        state = self.root / '.mp3cover'; (state / 'subs').mkdir(parents=True)
        segments = [[0, 2, 'Intro.'], [25, 27, 'Chapter 1.']]
        (state / 'subs/book.json').write_text(json.dumps({'segments': segments, 'lang': 'en', 'model': 'small'}))
        (state / 'built.json').write_text(json.dumps({'tracks': [{'name': 'book', 'start': 100,
            'duration': 80, 'title': ''}], 'order': ['book'], 'total': 180}))
        class FakeTranscriber:
            model = 'small'
            language = 'en'
            backend = None
            def transcribe_segments(self, media, progress=None):
                raise AssertionError('Must reuse cached transcript')
        app = self.app.App(self.root, 'final.mp4', str(SCRIPT), FakeTranscriber(), 10)
        job = self.app.Job()
        app.task_chapters(job, ['book'])
        self.assertEqual(self.index.read_text(), '00:00:00 Intro\n00:00:25 Chapter 1.\n')
        result = self.app.build_state(self.root, 'final.mp4')
        self.assertIn('2:05 Chapter 1', result['index_text'])
        self.assertIn('1:40 Intro', result['index_text'])

    def test_chapter_job_transcribes_when_needed(self):
        self.index.unlink()
        calls = []
        class FakeTranscriber:
            model = 'small'
            language = 'en'
            backend = 'fake'
            def transcribe_segments(self, media, progress=None):
                calls.append(media.name)
                return [[3, 5, 'Chapter one.'], [15, 17, 'Kapitel zwei.']], 'en'
        app = self.app.App(self.root, 'final.mp4', str(SCRIPT), FakeTranscriber(), 10)
        job = self.app.Job()
        app.task_chapters(job, ['book'])
        self.assertEqual(calls, ['book.mp3'])
        self.assertEqual(self.index.read_text(), '00:00:03 Chapter one.\n00:00:15 Kapitel zwei.\n')
        self.assertTrue((self.root / '.mp3cover/subs/book.json').exists())


    def test_chapter_api_guards_and_background_dispatch(self):
        state = self.root / '.mp3cover'; (state / 'subs').mkdir(parents=True)
        (state / 'subs/book.json').write_text(json.dumps({'segments': [[0, 1, 'Chapter 1']]}))
        calls = []
        app = SimpleNamespace(folder=self.root, tr=SimpleNamespace(backend=None),
            state=lambda: {}, job=SimpleNamespace(snapshot=lambda: {}),
            task_chapters=lambda job, targets: calls.append(targets))
        app.start = lambda kind, fn: calls.append(kind) or True
        def request(host='localhost', requested='mp3cover'):
            handler = object.__new__(self.app.Handler)
            handler.app = app
            handler.path = '/api/index/chapters'
            handler.headers = {'Host': host, 'X-Requested-By': requested, 'Content-Length': '2'}
            handler.rfile = io.BytesIO(b'{}')
            result = []
            handler._json = lambda obj, code=200: result.append((code, obj))
            handler._post()
            return result[0]
        original = self.index.read_bytes()
        self.assertEqual(request(host='evil.invalid')[0], 403)
        self.assertEqual(request(requested='invalid')[0], 403)
        self.assertEqual(calls, [])
        self.assertEqual(request()[0], 200)
        self.assertEqual(calls, ['chapters'])
        app.start = lambda *args: False
        self.assertEqual(request()[0], 409)
        (state / 'subs/book.json').unlink()
        self.assertEqual(request()[0], 503)
        self.assertEqual(self.index.read_bytes(), original)

    def test_actual_audible_fixture_converts_only_in_scratch(self):
        actual = SCRIPT.parent / 'Clint_Sharp-Taekwondo.txt'
        if not actual.exists():
            self.skipTest('Local user fixture unavailable')
        original = actual.read_bytes()
        self.index.write_bytes(original)
        result = self.cli('--convert-audible')
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = self.index.read_text().splitlines()
        self.assertEqual(len(lines), 17)
        self.assertEqual(lines[0], '00:00:00 Opening Credits')
        self.assertEqual(lines[2], '00:01:52 Capítulo 2')
        self.assertEqual(lines[-1], '03:28:28 End Credits')
        self.assertEqual(actual.read_bytes(), original)

    def test_tiny_audible_chapter_video_renders(self):
        import shutil
        if not shutil.which('ffmpeg') or not shutil.which('ffprobe'):
            self.skipTest('ffmpeg unavailable')
        self.index.write_text('Intro\n0:01\nChapter 1\n0:01\n')
        setup = subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y',
            '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2', str(self.root / 'book.mp3')],
            capture_output=True, text=True)
        self.assertEqual(setup.returncode, 0, setup.stderr)
        # Exercise real chapter segmentation/concatenation with tiny test images.
        harness = r'''source "$1"
PY="$2"; APP_PY="$3"; INPUT_FILE="book.mp3"; HEADER_FILE=""; TRACK_FULL_TITLE="Test"
REF_WIDTH=32; REF_HEIGHT=32; TRACK_FPS=1
make_cover() { ffmpeg -hide_banner -loglevel error -y -f lavfi -i color=c=black:s=32x32 -frames:v 1 "$1"; }
run_ffmpeg_with_progress() { shift 2; "$@"; }
mkdir -p render
prepare_chapter_indexes
convert_with_chapters book.mp3 output.mp4 unused book.txt "$PWD/render"
'''
        result = subprocess.run(['bash', '-c', harness, 'test', str(self.library),
            sys.executable, str(self.helper)], cwd=self.root, input='yes\n', capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])
        probe = subprocess.run(['ffprobe', '-v', 'error', '-show_entries', 'format=duration',
            '-of', 'default=noprint_wrappers=1:nokey=1', str(self.root / 'output.mp4')],
            capture_output=True, text=True)
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertAlmostEqual(float(probe.stdout), 2, delta=0.15)


    def test_track_state_exposes_visible_chapters_without_creating_tracks(self):
        self.index.write_text('0:00 Intro\n0:20 Chapter 1\n1:10 Outside\n')
        state = self.root / '.mp3cover'; state.mkdir()
        (state / 'built.json').write_text(json.dumps({'tracks': [{'name': 'book', 'start': 100,
            'duration': 60, 'title': ''}], 'order': ['book'], 'total': 160}))
        result = self.app.build_state(self.root, 'final.mp4')
        self.assertEqual(len(result['tracks']), 1)
        self.assertEqual(result['tracks'][0]['chapters'],
                         [{'start': 0, 'title': 'Intro'}, {'start': 20, 'title': 'Chapter 1'}])
        self.assertEqual(result['tracks'][0]['start'], 100)
        self.assertEqual(result['index_text'], '1:40 Intro [book] (0:20)\n2:00 Chapter 1 [book] (0:40)')
        self.index.unlink()
        self.assertEqual(self.app.build_state(self.root, 'final.mp4')['tracks'][0]['chapters'], [])

    def test_viewer_renders_chapters_and_seeks_without_restarting_track(self):
        source = SCRIPT.read_text()
        html = source.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        render = html.split('function renderList() {', 1)[1].split('// ---- track filter', 1)[0]
        playback = html.split('function playChapter(', 1)[1].split('function skip(', 1)[0]
        harness = r'''
const assert = require('node:assert/strict');
class Element {
  constructor(tag) { this.tagName = tag; this.children = []; this.dataset = {}; this.textContent = ''; this.attrs = {}; }
  setAttribute(k, v) { this.attrs[k] = v; }
  get textContent() { return this._text + this.children.map(child => child.textContent || '').join(''); }
  set textContent(value) { this._text = value; this.children = []; }
  append(...nodes) { this.children.push(...nodes); }
  appendChild(node) { this.append(node); }
}
const list = new Element('ol');
const $ = () => list;
const document = { createElement: tag => new Element(tag), createTextNode: text => ({ textContent: text }) };
const api = false, filterActive = () => false, applyFilter = () => {}, norm = s => s.toLowerCase();
const fmt = s => String(s), t = s => s;
const syncTaskSpinners = () => {};
const calls = [];
let view = 'full', tab = 'local';
const seekFull = s => calls.push(['full', s]);
const loadTrack = (...args) => calls.push(['track', ...args]);
const alert = text => calls.push(['alert', text]);
const playTrack = () => calls.push(['parent']);
const tr = { name: 'book', title: 'Book', duration: 60, start: 100,
             chapters: [{start: 0, title: 'Intro'}, {start: 20, title: 'Chapter 1'}] };
const S = { tracks: [tr] };
'''
        harness += 'function playChapter(' + playback + '\nfunction renderList() {' + render
        harness += r'''
renderList();
const all = node => [node, ...(node.children || []).flatMap(all)];
const buttons = all(list).filter(node => node.className === 'chapter-link');
assert.equal(buttons.length, 2);
assert.ok(buttons[1].textContent.includes('Chapter 1'));
assert.equal(buttons[1].tagName, 'a');
assert.equal(buttons[1].draggable, false);
const row = list.children[0];
assert.equal(row.children[4].className, 'chapter-list');
assert.equal(row.children[2].className, 'tt');
assert.ok(!row.children[2].children.some(child => child.className === 'chapter-list'));
let stopped = false, prevented = false;
buttons[1].onclick({ stopPropagation: () => { stopped = true; }, preventDefault: () => { prevented = true; } });
assert.equal(prevented, true);
assert.equal(stopped, true);
assert.deepEqual(calls.pop(), ['full', 120]);
view = 'tracks';
buttons[1].onclick({ stopPropagation() {}, preventDefault() {} });
assert.deepEqual(calls.pop(), ['track', 'book', 20, true]);
view = 'full'; tr.start = null;
buttons[1].onclick({ stopPropagation() {}, preventDefault() {} });
assert.deepEqual(calls.pop(), ['alert', 'notBuilt']);
assert.equal(list.children.length, 1);
assert.equal(list.children[0].dataset.name, 'book');
assert.ok(list.children[0].dataset.search.includes('chapter 1'));
assert.ok(!calls.some(call => call[0] === 'parent'));
all(list).find(node => (node.className || '').split(' ').includes('play')).onclick();
assert.deepEqual(calls.pop(), ['parent']);
delete tr.chapters; list.children = [];
renderList();
assert.equal(list.children.length, 1);
assert.equal(all(list).filter(node => node.className === 'chapter-link').length, 0);
'''
        result = subprocess.run(['node', '-e', harness], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)


    def test_chapter_link_drag_cannot_reorder_a_filtered_or_readonly_track(self):
        source = SCRIPT.read_text()
        code = source.split('// Drag & drop reordering\n', 1)[1].split('// Highlight current track', 1)[0]
        harness = r'''
const assert=require('node:assert/strict');
const listeners={}; let marked=false,written='',prevented=false;
const row={draggable:false,dataset:{name:'book'},classList:{add(){marked=true;},remove(){}}};
const list={addEventListener(name,fn){listeners[name]=fn;}};
const $=()=>list;
'''+code+r'''
const event={target:{closest(){return row;}},preventDefault(){prevented=true;},
 dataTransfer:{setData(type,name){written=name;}}};
listeners.dragstart(event);
assert.equal(prevented,true); assert.equal(marked,false); assert.equal(written,'');
row.draggable=true; prevented=false;
listeners.dragstart(event);
assert.equal(prevented,false); assert.equal(marked,true); assert.equal(written,'book');
'''
        result=subprocess.run(['node','-e',harness],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)


if __name__ == '__main__':
    unittest.main()
