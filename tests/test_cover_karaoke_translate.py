"""Clean covers, karaoke overlay and synced subtitle translation."""
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'
SOURCE = SCRIPT.read_text()
VENV_PY = Path.home() / '.cache/mp3-cover/venv/bin/python'


class Base(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mp3cover-ckt-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        helper = self.root / 'helper.py'
        helper.write_text(SOURCE.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0])
        spec = importlib.util.spec_from_file_location('ckt_helper', helper)
        self.app = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.app)


class TranslationTests(Base):
    def make_app(self, fake):
        state = self.root / '.mp3cover'
        (state / 'subs').mkdir(parents=True)
        segments = [[0, 2, 'Hola mundo.'], [3.5, 5, 'Adiós.']]
        (state / 'subs/book.json').write_text(json.dumps({'lang': 'es', 'model': 'small', 'segments': segments}))
        (state / 'built.json').write_text(json.dumps({'tracks': [{'name': 'book', 'start': 100, 'duration': 10}],
                                                      'order': ['book'], 'total': 110}))
        (self.root / 'book.mp3').write_bytes(b'x')
        tr = SimpleNamespace(model='small', language=None, backend=None)
        app = self.app.App(self.root, 'final.mp4', str(SCRIPT), tr, 10)
        app.translate_fn = fake
        return app

    def test_translation_keeps_timings_and_writes_language_srt(self):
        calls = []
        def fake(texts, src, dst):
            calls.append((src, dst)); return [f'[{dst}] {t}' for t in texts]
        app = self.make_app(fake)
        job = self.app.Job()
        app.task_translate(job, ['book'], 'en')
        saved = json.loads((self.root / '.mp3cover/subs-tr/en/book.json').read_text())
        self.assertEqual(saved['segments'], [[0, 2, '[en] Hola mundo.'], [3.5, 5, '[en] Adiós.']])
        self.assertEqual(calls, [('es', 'en')])
        srt = (self.root / 'final_en.srt').read_text()
        self.assertIn('00:01:40,000 --> 00:01:42,000\n[en] Hola mundo.', srt)
        self.assertEqual(self.app.translation_langs(self.root), ['en'])
        self.assertFalse((self.root / 'final.srt').exists())

    def test_requires_existing_whisper_subtitles_and_same_count(self):
        app = self.make_app(lambda texts, s, d: texts[:1])
        job = self.app.Job()
        with self.assertRaises(ValueError):
            app.task_translate(job, ['book'], 'en')
        self.assertFalse((self.root / '.mp3cover/subs-tr').exists())
        with self.assertRaises(ValueError):
            app.task_translate(job, ['missing'], 'en')

    def test_cover_options_default_on_and_persisted(self):
        self.assertEqual(self.app.load_cover_opts(self.root), {'titles': True})
        (self.root / '.mp3cover').mkdir()
        (self.root / '.mp3cover/cover-options.json').write_text(json.dumps({'titles': False}))
        self.assertEqual(self.app.load_cover_opts(self.root), {'titles': False})


@unittest.skipUnless(VENV_PY.exists(), 'Pillow venv missing')
class CoverTests(unittest.TestCase):
    def render(self, titles):
        block = SOURCE.split('make_cover() {', 1)[1].split("<<'PY'\n", 1)[1].split('\nPY\n', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            base = tmp / 'base.png'
            subprocess.run([str(VENV_PY), '-c', f"from PIL import Image; Image.new('RGB',(1280,720),(30,80,160)).save(r'{base}')"], check=True)
            header, title, out = tmp / 'h.txt', tmp / 't.txt', tmp / 'o.png'
            header.write_text('Track title\n[book]\n(1:00)\n'); title.write_text('Chapter One')
            font = next((f for f in ['/System/Library/Fonts/Helvetica.ttc', '/Library/Fonts/Arial Unicode.ttf',
                                     '/System/Library/Fonts/Supplemental/Arial.ttf'] if Path(f).exists()), '')
            if not font:
                self.skipTest('no font')
            subprocess.run([str(VENV_PY), '-c', block, str(base), str(out), font, str(title), str(header)],
                           check=True, env=dict(os.environ, COVER_TITLES_ENV='1' if titles else '0'))
            return out.read_bytes(), base

    def test_clean_cover_has_no_text_but_default_does(self):
        clean, _ = self.render(False)
        titled, _ = self.render(True)
        self.assertNotEqual(clean, titled)
        from_check = subprocess.run([str(VENV_PY), '-c',
            'import sys,io;from PIL import Image;im=Image.open(io.BytesIO(sys.stdin.buffer.read()));'
            'print(len(set(im.getdata())))'], input=clean, capture_output=True)
        self.assertEqual(from_check.stdout.strip(), b'1')  # one flat colour: nothing drawn


class KaraokeTests(unittest.TestCase):
    def test_words_highlight_progressively(self):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        fn = 'let karaokeTimed' + html.split('let karaokeTimed', 1)[1].split('let karaokeRunning', 1)[0]
        harness = r'''
const assert = require('node:assert/strict');
class El { constructor(){this.children=[];this.className='';this.hidden=true;this.textContent='';}
  append(...n){n.forEach(x=>{ if(typeof x!=='string') this.children.push(x); });} }
const box = new El(), checks = { '#subOverlay': { checked: true }, '#karaoke': box };
const $ = sel => checks[sel];
const document = { createElement: () => new El() };
let curCues = [[10, 14, 'uno dos tres cuatro']];
const cueLocate = time => [time >= 10 && time < 14 ? 0 : -1, 0];
''' + fn + r'''
const states = () => box.children.map(c => c.className);
updateKaraoke(10.0); assert.equal(box.hidden, false); assert.deepEqual(states(), ['cur', '', '', '']);
updateKaraoke(12.0); assert.ok(states()[0] === 'done' && states().includes('cur'));
updateKaraoke(13.99); assert.deepEqual(states().slice(0, 3), ['done', 'done', 'done']);
updateKaraoke(20); assert.equal(box.hidden, true);
checks['#subOverlay'].checked = false; updateKaraoke(11); assert.equal(box.hidden, true);
'''
        r = subprocess.run(['node', '-e', harness], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == '__main__':
    unittest.main()


class RealWordTimesTests(unittest.TestCase):
    def run_js(self, body):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        fn = 'function activeCues' + html.split('function activeCues', 1)[1].split('// ---- readable transcript exports', 1)[0]
        harness = r'''
const assert = require('node:assert/strict');
const S = { tracks: [{ name: 'a', start: 100, duration: 50 }] };
let view = 'full', cur = '', ytCues = [], whisperSubs = {}, whisperTrs = {};
const subSource = { value: 'whisper' };
const trackBy = n => S.tracks.find(x => x.name === n);
''' + fn + body
        r = subprocess.run(['node', '-e', harness], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_real_words_attach_only_while_they_match_the_text(self):
        self.run_js(r'''
whisperSubs = { a: { segments: [[0, 2, 'hola mundo'], [2, 4, 'editado distinto']],
  words: [[[0, 0.5, ' hola'], [0.6, 2, ' mundo']], [[2, 3, ' otro'], [3, 4, ' texto']]] } };
const cues = activeCues();
assert.deepEqual(cues[0], [100, 102, 'hola mundo', [[100, 100.5, 'hola'], [100.6, 102, 'mundo']]]);
assert.equal(cues[1].length, 3);   // edited text no longer matches: estimated timing is used
''')

    def test_karaoke_uses_real_word_times(self):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        fn = 'let karaokeTimed' + html.split('let karaokeTimed', 1)[1].split('let karaokeRunning', 1)[0]
        harness = r'''
const assert = require('node:assert/strict');
class El { constructor(){this.children=[];this.className='';this.hidden=true;this.textContent='';}
  append(...n){n.forEach(x=>{ if(typeof x!=='string') this.children.push(x); });} }
const box = new El(), checks = { '#subOverlay': { checked: true }, '#karaoke': box };
const $ = sel => checks[sel];
const document = { createElement: () => new El() };
let curCues = [[10, 20, 'uno dos', [[10, 11, 'uno'], [18, 19, 'dos']]]];
const cueLocate = time => [time >= 10 && time < 20 ? 0 : -1, 0];
''' + fn + r'''
const states = () => box.children.map(c => c.className);
updateKaraoke(10.5); assert.deepEqual(states(), ['cur', '']);
updateKaraoke(15); assert.deepEqual(states(), ['done', '']);      // long pause: still on word 1
updateKaraoke(18.5); assert.deepEqual(states(), ['done', 'cur']);
'''
        r = subprocess.run(['node', '-e', harness], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


class KaraokeExportTests(Base):
    def setup_subs(self, with_words=True):
        state = self.root / '.mp3cover'
        (state / 'subs').mkdir(parents=True, exist_ok=True)
        data = {'lang': 'es', 'segments': [[1, 3, 'hola mundo'], [4, 5, 'adiós']]}
        if with_words:
            data['words'] = [[[1, 1.5, ' hola'], [1.6, 3, ' mundo']], []]
        (state / 'subs/book.json').write_text(json.dumps(data))
        (state / 'built.json').write_text(json.dumps({'tracks': [{'name': 'book', 'start': 100, 'duration': 10}],
                                                      'order': ['book'], 'total': 110}))

    def test_ass_uses_real_word_times_and_offsets(self):
        self.setup_subs()
        self.assertEqual(self.app.compose_ass(self.root, 'final.mp4'), 2)
        ass = (self.root / 'final.karaoke.ass').read_text()
        self.assertIn('Dialogue: 0,0:01:41.00,0:01:43.00,Karaoke,,0,0,0,,{\\kf60}hola {\\kf140}mundo', ass)
        self.assertIn('{\\kf100}adiós', ass)  # no real words: estimated
        self.assertIn(',3,14,0,5,', ass)   # boxed, centred

    def test_ass_estimates_when_words_missing_and_ignored_when_text_edited(self):
        self.setup_subs(with_words=False)
        cues = self.app.karaoke_cues(self.root)
        self.assertEqual([w for _, _, w in cues[0][2]], ['hola', 'mundo'])
        self.assertAlmostEqual(cues[0][2][0][0], 101)
        self.setup_subs()
        saved = json.loads((self.root / '.mp3cover/subs/book.json').read_text())
        saved['segments'][0][2] = 'hola mundo cruel'
        (self.root / '.mp3cover/subs/book.json').write_text(json.dumps(saved))
        self.assertEqual([w for _, _, w in self.app.karaoke_cues(self.root)[0][2]], ['hola', 'mundo', 'cruel'])

    def test_burned_video_is_never_a_track(self):
        (self.root / 'book.mp3').write_bytes(b'x')
        (self.root / 'final (karaoke).mp4').write_bytes(b'x')
        (self.root / 'final.es (karaoke).mp4').write_bytes(b'x')
        self.assertEqual(self.app.source_stems(self.root), ['book'])
        self.assertEqual(self.app.karaoke_files(self.root, 'final.mp4')['burned'],
                         ['final (karaoke).mp4', 'final.es (karaoke).mp4'])


@unittest.skipUnless(VENV_PY.exists(), 'Pillow venv missing')
class BurnInTests(Base):
    def test_burn_in_draws_dark_box_and_keeps_audio(self):
        final = self.root / 'final.mp4'
        subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'color=c=0xDDEEFF:s=640x360:r=1:d=6',
                        '-f', 'lavfi', '-i', 'sine=d=6', '-shortest', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', str(final)], check=True)
        state = self.root / '.mp3cover'; (state / 'subs').mkdir(parents=True)
        (state / 'subs/book.json').write_text(json.dumps({'lang': 'es', 'segments': [[1, 5, 'hola mundo bonito']],
            'words': [[[1, 2, ' hola'], [2, 3, ' mundo'], [3, 5, ' bonito']]]}))
        (state / 'built.json').write_text(json.dumps({'tracks': [{'name': 'book', 'start': 0, 'duration': 6}], 'order': ['book'], 'total': 6}))
        script = f'''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("h", {str(self.root / "helper.py")!r})
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
from pathlib import Path
seen = []
print(m.burn_karaoke(Path({str(self.root)!r}), "final.mp4", None, lambda f, l: seen.append(f)))
'''
        # the helper under test is the one extracted by Base.setUp
        out = subprocess.run([str(VENV_PY), '-c', script], capture_output=True, text=True, env=dict(os.environ, FONT_FILE=''))
        self.assertEqual(out.returncode, 0, out.stderr)
        burned = self.root / 'final (karaoke).mp4'
        self.assertTrue(burned.is_file())
        self.assertFalse((self.root / 'final.partial.mp4').exists())
        info = subprocess.run(['ffprobe', '-v', 'error', '-show_entries', 'stream=codec_type', '-of', 'csv=p=0', str(burned)],
                              capture_output=True, text=True).stdout.split()
        self.assertEqual(sorted(info), ['audio', 'video'])
        def centre(path, at):
            raw = subprocess.run(['ffmpeg', '-v', 'error', '-ss', str(at), '-i', str(path), '-frames:v', '1', '-vf', 'crop=300:50:170:155',
                                  '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], capture_output=True)
            self.assertTrue(raw.stdout, raw.stderr)
            return sum(raw.stdout) / len(raw.stdout)
        self.assertLess(centre(burned, 2.5), 0.6 * centre(final, 2.5))   # dark box behind the text
        self.assertGreater(centre(burned, 5.5), 200)  # no box when nobody speaks: original bright colour
        self.assertEqual(centre(final, 2.5) > 200, True)


class ProgressScrollTests(unittest.TestCase):
    def run_start(self, result, path='/api/rebuild'):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        code = 'function showProgressTop' + html.split('function showProgressTop', 1)[1].split('// ---------------', 1)[0]
        harness = r'''
const assert = require('node:assert/strict');
const scrolls = [], els = { '#job': { hidden: true }, '#jobLine': { textContent: '' }, '#jobStop': { hidden: true } };
const $ = s => els[s];
const t = k => k;
const document = { querySelector: () => ({ scrollIntoView: o => scrolls.push(o) }) };
const window = {};
let S = null, jobWasRunning = false, polls = 0;
const render = () => {}, pollStatus = () => polls++, rebuildCoversIfDirty = () => {};
const withTaskSpinner = async (key, action) => action();
const call = async () => (''' + result + r''');
const taskKeyForRequest = () => 'rebuild';
''' + code + r'''
(async () => { await startJob(''' + repr(path) + r''', {}); 
  ''' + self.expect + r'''
})().catch(e => { console.error(e); process.exitCode = 1; });
'''
        r = subprocess.run(['node', '-e', harness], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_started_job_scrolls_to_progress_and_shows_it(self):
        self.expect = "assert.deepEqual(scrolls, [{ behavior: 'smooth', block: 'start' }]); assert.equal(els['#job'].hidden, false); assert.equal(polls, 1);"
        self.run_start("{ running: true, kind: 'rebuild' }")
        self.run_start("{ state: {}, job: { running: true } }")

    def test_no_scroll_when_nothing_started(self):
        self.expect = "assert.deepEqual(scrolls, []); assert.equal(els['#job'].hidden, true);"
        self.run_start("{ state: {}, job: null }")


class CertificateTests(Base):
    def test_ca_bundle_is_set_when_missing_and_user_choice_is_kept(self):
        import types, sys
        fake = types.ModuleType('certifi'); bundle = self.root / 'ca.pem'; bundle.write_text('x'); fake.where = lambda: str(bundle)
        saved = {k: os.environ.pop(k, None) for k in ('SSL_CERT_FILE', 'REQUESTS_CA_BUNDLE')}
        sys.modules['certifi'] = fake
        try:
            self.assertEqual(self.app.ensure_ca_bundle(), str(bundle))
            self.assertEqual(os.environ['SSL_CERT_FILE'], str(bundle))
            mine = self.root / 'mine.pem'; mine.write_text('y'); os.environ['SSL_CERT_FILE'] = str(mine)
            self.app.ensure_ca_bundle()
            self.assertEqual(os.environ['SSL_CERT_FILE'], str(mine))
        finally:
            sys.modules.pop('certifi', None)
            for k, v in saved.items():
                os.environ.pop(k, None)
                if v is not None:
                    os.environ[k] = v


class CancelTests(Base):
    make_app = TranslationTests.make_app

    def wait(self, app):
        import time
        for _ in range(200):
            if not app.job.running:
                return
            time.sleep(0.05)
        self.fail('job did not stop')

    def test_cancel_kills_child_process_and_marks_job_cancelled(self):
        import time
        app = self.make_app(lambda texts, s, d: texts)
        marker = self.root / 'child-finished'
        def task(job):
            proc = job.spawn(['bash', '-c', f'sleep 20; touch {marker}'])
            return proc.wait()
        self.assertTrue(app.start('rebuild', task))
        time.sleep(0.3)
        self.assertTrue(app.job.cancel())
        self.assertTrue(app.job.snapshot()['cancelling'])
        self.wait(app)
        snap = app.job.snapshot()
        self.assertEqual((snap['cancelled'], snap['returncode'], snap['running']), (True, 0, False))
        self.assertFalse(marker.exists())
        self.assertFalse(app.job.cancel())            # nothing running any more
        self.assertTrue(app.start('rebuild', lambda job: 0))   # next job starts clean
        self.wait(app)
        self.assertFalse(app.job.snapshot()['cancelled'])

    def test_cancel_stops_whisper_midway_and_keeps_existing_subtitles(self):
        app = self.make_app(lambda texts, s, d: texts)
        (self.root / '.mp3cover/subs/book.json').unlink()
        calls = []
        class Slow:
            model, language, backend = 'small', None, 'fake'
            def transcribe_segments(self, media, progress=None, **kw):
                for step in range(50):
                    calls.append(step)
                    if step == 3:
                        app.job.cancel()
                    progress(step / 50)
                return [[0, 1, 'x']], 'es'
        app.tr = Slow()
        self.assertTrue(app.start('subs-all', lambda job: app.task_subs(job, ['book'], True)))
        self.wait(app)
        self.assertTrue(app.job.snapshot()['cancelled'])
        self.assertEqual(calls, [0, 1, 2, 3])
        self.assertFalse((self.root / '.mp3cover/subs/book.json').exists())
        self.assertFalse(app.tr.__dict__.get('want_words', False))

    def test_cancel_translation_between_chunks_writes_nothing(self):
        app = self.make_app(lambda texts, s, d: texts)
        def fake(texts, src, dst):
            app.job.cancel(); return texts
        app.translate_fn = fake
        self.assertTrue(app.start('translate', lambda job: app.task_translate(job, ['book'], 'en')))
        self.wait(app)
        self.assertTrue(app.job.snapshot()['cancelled'])
        self.assertEqual(self.app.translation_langs(self.root), [])


class LlmEngineTests(TranslationTests):
    def test_numbered_output_is_parsed_with_noise_and_missing_lines_retried(self):
        replies = iter(['Here you go:\n1| Hello world.\n3. Bye\nnote: done',   # line 2 missing, noise around
                        '1| Second line'])                                      # retry for line 2 only
        seen = []
        def generate(messages):
            seen.append(messages[-1]['content']); return next(replies)
        out = self.app.translate_with_llm(['hola mundo.', 'segunda', 'adiós'], 'es', 'en', generate)
        self.assertEqual(out, ['Hello world.', 'Second line', 'Bye'])
        self.assertEqual(seen, ['1| hola mundo.\n2| segunda\n3| adiós', '1| segunda'])

    def test_hopeless_output_keeps_original_text_and_batches_are_cancelable(self):
        out = self.app.translate_with_llm(['uno', 'dos'], 'es', 'en', lambda m: 'sorry, I cannot')
        self.assertEqual(out, ['uno', 'dos'])
        job = self.app.Job(); job.cancel_event.set()
        with self.assertRaises(self.app.JobCancelled):
            self.app.translate_with_llm(['uno'], 'es', 'en', lambda m: '1| one', job)

    def test_engine_choice_routes_to_llm_with_its_model_and_records_it(self):
        app = self.make_app(lambda *a: self.fail('argos must not run'))
        calls = []
        def fake_llm(texts, src, dst, repo, job):
            calls.append((src, dst, repo)); return [f'<{t}>' for t in texts]
        app.llm_translate_fn = fake_llm
        app.task_translate(self.app.Job(), ['book'], 'en', 'llm-7b')
        saved = json.loads((self.root / '.mp3cover/subs-tr/en/book.json').read_text())
        self.assertEqual(saved['engine'], 'llm-7b')
        self.assertEqual(saved['segments'][0][2], '<Hola mundo.>')
        self.assertEqual(calls, [('es', 'en', 'mlx-community/Qwen2.5-7B-Instruct-4bit')])
        self.assertEqual(set(self.app.TRANSLATE_ENGINES), {'argos', 'llm-3b', 'llm-7b'})


class ArgosStaleCacheTests(Base):
    """Regression: right after installing language packages Argos kept its old language objects, so
    translate() raised "'NoneType' object has no attribute 'translate'" until the app was restarted."""

    def install_fakes(self):
        import functools, sys, types
        state = {'installed': set(), 'loaded': []}
        package, translate = types.ModuleType('argostranslate.package'), types.ModuleType('argostranslate.translate')
        root = types.ModuleType('argostranslate'); root.package, root.translate = package, translate
        index = [('de', 'en'), ('en', 'es'), ('es', 'en'), ('en', 'de')]
        package.update_package_index = lambda: None
        package.get_available_packages = lambda: [types.SimpleNamespace(from_code=a, to_code=b, download=lambda a=a, b=b: (a, b)) for a, b in index]
        package.install_from_path = lambda path: state['installed'].add(path)
        translate.installed_translates = state['loaded']       # module-level list that keeps stale state

        class Language:
            def __init__(self, code, reach): self.code, self.reach = code, reach
            def get_translation(self, other):
                return self if other.code == self.code or other.code in self.reach else None

        @functools.lru_cache()
        def get_installed_languages():
            if not state['loaded']:
                state['loaded'].append(frozenset(state['installed']))   # snapshot taken once, like Argos' list
            pairs = state['loaded'][0]
            codes = {c for pair in pairs for c in pair}
            reach = {c: {b for a, b in pairs if a == c} for c in codes}
            for c in codes:                                       # pivot through English
                reach[c] |= {z for y in list(reach[c]) for z in reach.get(y, ())}
            return [Language(c, reach[c]) for c in sorted(codes)]

        def translate_fn(text, src, dst):
            langs = {l.code: l for l in get_installed_languages()}
            translation = langs.get(src) and langs.get(dst) and langs[src].get_translation(langs[dst])
            return translation.translate(text)                   # None -> AttributeError, the reported error
        translate.get_installed_languages, translate.translate = get_installed_languages, translate_fn
        for lang_cls_patch in (Language,):
            lang_cls_patch.translate = lambda self, text: f'[{self.code}]{text}'
        sys.modules.update({'argostranslate': root, 'argostranslate.package': package, 'argostranslate.translate': translate})
        self.addCleanup(lambda: [sys.modules.pop(k, None) for k in ('argostranslate', 'argostranslate.package', 'argostranslate.translate')])
        return state

    def test_first_translation_after_installing_packages_works_without_restart(self):
        self.app.ensure_ca_bundle = lambda: None        # never touch the network or pip in tests
        state = self.install_fakes()
        out = self.app.argos_translate(['hola'], 'de', 'es')      # needs de->en and en->es installed on the spot
        self.assertEqual(len(out), 1)
        self.assertEqual(state['installed'], {('de', 'en'), ('en', 'es')})

    def test_clear_error_when_argos_still_has_no_path(self):
        self.app.ensure_ca_bundle = lambda: None
        self.install_fakes()
        with self.assertRaises(Exception) as caught:
            self.app.argos_translate(['hola'], 'de', 'fr')         # no package exists for French
        self.assertNotIn("'NoneType'", str(caught.exception))


class TranslatedSrtNamingTests(Base):
    def test_translated_srt_is_named_project_underscore_language(self):
        self.assertEqual(self.app.srt_name('Mi libro.mp4'), 'Mi libro.srt')
        self.assertEqual(self.app.srt_name('Mi libro.mp4', 'es'), 'Mi libro_es.srt')
        self.assertEqual(self.app.srt_name('Mi libro.mp4', 'de'), 'Mi libro_de.srt')

    def test_existing_translations_are_listed_and_legacy_names_renamed(self):
        (self.root / 'book_en.srt').write_text('1\n')
        (self.root / 'book.de.srt').write_text('legacy')                # old naming: must become book_de.srt
        (self.root / 'book.srt').write_text('original')                  # the Whisper SRT is not a translation
        (self.root / 'book.es.srt').write_text('old'); (self.root / 'book_es.srt').write_text('new')   # both: keep new
        found = self.app.translated_srt_files(self.root, 'book.mp4')
        self.assertEqual(found, [{'lang': 'de', 'file': 'book_de.srt'}, {'lang': 'en', 'file': 'book_en.srt'},
                                 {'lang': 'es', 'file': 'book_es.srt'}])
        self.assertEqual((self.root / 'book_de.srt').read_text(), 'legacy')
        self.assertFalse((self.root / 'book.de.srt').exists())
        self.assertEqual((self.root / 'book_es.srt').read_text(), 'new')   # never overwritten
        self.assertEqual((self.root / 'book.srt').read_text(), 'original')

    def test_state_exposes_translated_srt_for_the_download_links(self):
        (self.root / '.mp3cover').mkdir(exist_ok=True)
        (self.root / 'a.mp3').write_bytes(b'x')
        final = self.app.final_name_for(self.root)
        (self.root / (Path(final).stem + '_es.srt')).write_text('1\n')
        state = self.app.build_state(self.root, final)
        self.assertEqual([i['lang'] for i in state['translated_srt']], ['es'])

    def run_js(self, body):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        fn = 'function triggerDownload' + html.split('function triggerDownload', 1)[1].split('async function startJob', 1)[0]
        harness = r'''
const assert = require('node:assert/strict');
const clicks = [], appended = [];
const document = { createElement: () => ({ click() { clicks.push([this.href, this.download]); }, remove() {} }), body: { append: a => appended.push(a) } };
''' + fn + body
        r = subprocess.run(['node', '-e', harness], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_download_helper_saves_the_file_with_its_own_name(self):
        self.run_js("triggerDownload('Mi libro_es.srt'); assert.deepEqual(clicks, [['Mi%20libro_es.srt', 'Mi libro_es.srt']]);")

    def test_viewer_downloads_automatically_when_a_translation_finishes(self):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        block = html.split("job.kind === 'translate'", 1)[1].split("job.kind.startsWith('subs')", 1)[0]
        self.assertIn('translated_srt', block)
        self.assertIn('triggerDownload(made.file)', block)
        self.assertIn('!job.cancelled', html.split("job.kind === 'translate'", 1)[1][:80])   # not after a stop
        self.assertIn('id="trSrtLinks"', html)
