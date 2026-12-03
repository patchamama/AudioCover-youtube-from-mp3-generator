"""Enriched PDF: clickable labels per audio in the right margin, YouTube/local/text-file links."""
import importlib.util
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'
SOURCE = SCRIPT.read_text()
VENV_PY = Path.home() / '.cache/mp3-cover/venv/bin/python'
HELPER_CODE = SOURCE.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0]


def silent_mp3(path, seconds=2):
    subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'anullsrc=r=22050:cl=mono',
                    '-t', str(seconds), '-c:a', 'libmp3lame', str(path)], check=True)


class Base(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mp3cover-enrich-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / '.mp3cover').mkdir()
        helper = self.root / 'helper.py'
        helper.write_text(HELPER_CODE)
        spec = importlib.util.spec_from_file_location('enrich_helper', helper)
        self.app = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.app)
        self.app.ROOT = self.root

    def choose_pdf(self, offset=0, show=True):
        (self.root / 'book.pdf').write_bytes(b'%PDF-1.4')
        self.app.update_pdf_opts(self.root, {'pdf_file': 'book.pdf', 'pdf_show': show, 'pdf_offset': offset})


@unittest.skipUnless(shutil.which('ffmpeg'), 'ffmpeg missing')
class EnrichPlanTests(Base):
    def test_label_drops_the_leading_page_number(self):
        label = self.app.label_from_stem
        self.assertEqual(label('010_Audio_2.8_LB_Kap._6_Mod._1_Aufg.2a,b'), 'Audio 2.8 LB Kap. 6 Mod. 1 Aufg.2a,b')
        self.assertEqual(label('003_Transkript'), 'Transkript')
        self.assertEqual(label('12 - intro'), 'intro')
        self.assertEqual(label('Audio_1'), 'Audio 1')

    def test_local_links_point_to_the_mp3_never_to_the_mp4_generated_from_it(self):
        silent_mp3(self.root / '010_unit.mp3')
        (self.root / '010_unit.mp4').write_bytes(b'generated from the mp3')   # must NOT be linked
        (self.root / '012_clip.mp4').write_bytes(b'external video')           # a real video track: linked as is
        (self.root / '014_move.mov').write_bytes(b'external mov')
        self.choose_pdf()
        plan = self.app.enrich_plan(self.root, 'final.mp4')
        by_page = {page: items[0] for page, items in plan.items()}
        self.assertTrue(by_page[10]['url'].endswith('/010_unit.mp3'), by_page[10])
        self.assertTrue(by_page[12]['url'].endswith('/012_clip.mp4'))
        self.assertTrue(by_page[14]['url'].endswith('/014_move.mov'))
        self.assertTrue(all(i['kind'] == 'local' and i['url'].startswith('file:///') for i in by_page.values()))

    def test_global_offset_moves_every_page_and_names_without_digits_are_skipped(self):
        silent_mp3(self.root / '003_intro.mp3'); silent_mp3(self.root / 'plain.mp3')
        self.choose_pdf(offset=4)
        plan = self.app.enrich_plan(self.root, 'final.mp4')
        self.assertEqual(sorted(plan), [7])
        self.assertEqual(plan[7][0]['label'], 'intro')

    def test_youtube_links_use_the_track_start_in_seconds(self):
        for name in ('010_a', '012_b', '020_c'):
            silent_mp3(self.root / f'{name}.mp3', 2)
        self.choose_pdf()
        (self.root / '.mp3cover' / 'built.json').write_text(json.dumps({'tracks': [
            {'name': '010_a', 'start': 0, 'duration': 2}, {'name': '012_b', 'start': 125.7, 'duration': 2},
            {'name': '020_c', 'start': 3600, 'duration': 2}], 'order': ['010_a', '012_b', '020_c'], 'total': 3602}))
        plan = self.app.enrich_plan(self.root, 'final.mp4', 'k9EYjn5f_nE')
        self.assertEqual({p: i[0]['url'] for p, i in plan.items()}, {
            10: 'https://youtu.be/k9EYjn5f_nE?t=0', 12: 'https://youtu.be/k9EYjn5f_nE?t=125', 20: 'https://youtu.be/k9EYjn5f_nE?t=3600'})
        self.assertTrue(all(i[0]['kind'] == 'youtube' for i in plan.values()))

    def test_youtube_seconds_are_estimated_from_durations_when_not_built_yet(self):
        silent_mp3(self.root / '010_a.mp3', 2); silent_mp3(self.root / '012_b.mp3', 2)
        self.choose_pdf()
        plan = self.app.enrich_plan(self.root, 'final.mp4', 'ID')
        self.assertEqual(plan[10][0]['url'], 'https://youtu.be/ID?t=0')
        self.assertIn(plan[12][0]['url'], ('https://youtu.be/ID?t=2', 'https://youtu.be/ID?t=1'))   # mp3 duration rounding

    def test_text_file_links_land_on_their_page_with_a_service_label(self):
        silent_mp3(self.root / '064_Audio_3.29.mp3')
        (self.root / '064_Audio_3.29_spotify.txt').write_text('https://open.spotify.com/intl-de/track/abc?si=1\n')
        (self.root / '064_Audio_3.29_youtube_[k9].txt').write_text('https://youtu.be/k9?si=2\n')
        (self.root / '099_Kap._1_Onlineübungen.txt').write_text('https://example.org/uebungen\n')
        (self.root / 'no_digits.txt').write_text('https://example.org/skipped\n')
        (self.root / '010_notes.txt').write_text('00:00 Intro\n')            # chapters, not a link: ignored
        self.choose_pdf()
        plan = self.app.enrich_plan(self.root, 'final.mp4')
        page64 = {(i['kind'], i['label']) for i in plan[64]}
        self.assertEqual(page64, {('local', 'Audio 3.29'), ('spotify', 'Spotify: Audio 3.29 spotify'),
                                  ('youtube', 'YouTube: Audio 3.29 youtube [k9]')})
        self.assertEqual(plan[64][0]['kind'], 'local')                         # tracks first, then text links
        self.assertEqual(plan[99], [{'kind': 'link', 'url': 'https://example.org/uebungen', 'label': 'Link: Kap. 1 Onlineübungen'}])
        self.assertNotIn(10, plan)

    def test_several_audios_on_one_page_keep_playback_order(self):
        for name in ('010_b_second', '010_a_first'):
            silent_mp3(self.root / f'{name}.mp3')
        self.choose_pdf()
        (self.root / 'order.txt').write_text('010_a_first\n010_b_second\n')
        labels = [i['label'] for i in self.app.enrich_plan(self.root, 'final.mp4')[10]]
        self.assertEqual(labels, ['a first', 'b second'])


class EnrichedPathTests(Base):
    def test_new_name_replaces_only_pdfs_made_by_this_app(self):
        path = self.app.enriched_pdf_path
        self.assertEqual(path(self.root, 'Book.pdf').name, 'Book_enriquecido.pdf')
        (self.root / 'Book_enriquecido.pdf').write_bytes(b'%PDF made by hand')           # the user's own file
        self.assertEqual(path(self.root, 'Book.pdf').name, 'Book_enriquecido (2).pdf')
        (self.root / 'Book_enriquecido (2).pdf').write_bytes(b'%PDF ' + self.app.ENRICH_MARK + b' 1')   # ours: replaceable
        self.assertEqual(path(self.root, 'Book.pdf').name, 'Book_enriquecido (2).pdf')
        self.assertEqual((self.root / 'Book_enriquecido.pdf').read_bytes(), b'%PDF made by hand')

    def test_listing_shows_only_enriched_versions_of_the_chosen_pdf(self):
        for name in ('Book.pdf', 'Book_enriquecido.pdf', 'Book_enriquecido (2).pdf', 'Other_enriquecido.pdf', '._Book_enriquecido.pdf'):
            (self.root / name).write_bytes(b'%PDF')
        self.assertEqual(self.app.enriched_pdf_files(self.root, 'Book.pdf'), ['Book_enriquecido (2).pdf', 'Book_enriquecido.pdf'])
        self.assertEqual(self.app.enriched_pdf_files(self.root, ''), [])


@unittest.skipUnless(VENV_PY.exists(), 'app virtualenv missing')
class WriteEnrichedPdfTests(Base):
    """Real PDF round trip in the app's virtualenv (pypdf, reportlab and pypdfium2 are installed on demand)."""

    def run_py(self, body):
        script = f'''
import importlib.util, json, sys
from pathlib import Path
try:
    import pypdf, reportlab, pypdfium2
except ImportError:
    print("SKIP"); sys.exit(0)
from PIL import Image
spec = importlib.util.spec_from_file_location("h", {str(self.root / "helper.py")!r}); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
root = Path({str(self.root)!r})
pages = [Image.new("RGB", (600, 800), "white") for _ in range(5)]
pages[0].save(root / "book.pdf", save_all=True, append_images=pages[1:])
{body}
'''
        result = subprocess.run([str(VENV_PY), '-c', script], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        if result.stdout.startswith('SKIP'):
            self.skipTest('pypdf/reportlab/pypdfium2 not installed in the app virtualenv')
        return result.stdout

    def test_labels_and_links_are_added_to_the_right_pages_and_the_original_is_untouched(self):
        out = self.run_py('''
import hashlib
original = (root / "book.pdf").read_bytes()
plan = {2: [{"kind": "youtube", "url": "https://youtu.be/ID?t=125", "label": "Audio 2.8 LB Kap. 6 äöüß"},
            {"kind": "spotify", "url": "https://open.spotify.com/track/x", "label": "Spotify: Audio 2.8"}],
        4: [{"kind": "local", "url": "file:///tmp/a.mp3", "label": "Audio"}],
        9: [{"kind": "link", "url": "https://example.org", "label": "beyond the last page"}]}
out = root / "book_enriquecido.pdf"
stats = m.write_enriched_pdf(root / "book.pdf", plan, out)
r = pypdf.PdfReader(str(out))
uris = lambda i: [str(a.get_object()["/A"]["/URI"]) for a in (r.pages[i].get("/Annots") or [])]
print(json.dumps({"stats": stats, "pages": len(r.pages), "p1": uris(1), "p3": uris(3), "others": [uris(0), uris(2), uris(4)],
                  "untouched": (root / "book.pdf").read_bytes() == original, "mark": b"AudioCoverEnriched" in out.read_bytes(),
                  "partial": list(root.glob("*.partial"))}, default=str))
''')
        data = json.loads(out.strip().splitlines()[-1])
        self.assertEqual(data['stats'], {'pages': 2, 'links': 3, 'skipped': [9]})
        self.assertEqual(data['pages'], 5)
        self.assertEqual(data['p1'], ['https://youtu.be/ID?t=125', 'https://open.spotify.com/track/x'])
        self.assertEqual(data['p3'], ['file:///tmp/a.mp3'])
        self.assertEqual(data['others'], [[], [], []])
        self.assertTrue(data['untouched'] and data['mark'])
        self.assertEqual(data['partial'], [])

    def test_labels_go_in_a_new_strip_on_the_right_and_never_cover_the_content(self):
        out = self.run_py('''
import pypdfium2 as pdfium
from PIL import ImageChops
plan = {1: [{"kind": "local", "url": "file:///x.mp3", "label": "Audio label"}, {"kind": "youtube", "url": "https://youtu.be/x", "label": "Second"}]}
out = root / "e.pdf"; m.write_enriched_pdf(root / "book.pdf", plan, out)
def render(path, n):
    pdf = pdfium.PdfDocument(str(path)); page = pdf[n]; size = page.get_size(); image = page.render(scale=1).to_pil().convert("L"); pdf.close(); return image, size
before, size_before = render(root / "book.pdf", 0)
after, size_after = render(out, 0)
other_before, _ = render(root / "book.pdf", 1); other_after, other_size = render(out, 1)
w, h = before.size
content_diff = ImageChops.difference(before, after.crop((0, 0, w, h))).getbbox()
strip_ink = after.crop((w, 0, after.size[0], h)).convert("L").point(lambda v: 255 if v < 200 else 0).getbbox()
print(json.dumps({"content_changed": content_diff, "wider_by": round(size_after[0] - size_before[0], 1), "strip_has_ink": strip_ink is not None,
                  "same_height": size_after[1] == size_before[1], "page_without_links_same": other_after.size == other_before.size}))
''')
        data = json.loads(out.strip().splitlines()[-1])
        self.assertIsNone(data['content_changed'])              # the page content is exactly as before
        self.assertEqual(data['wider_by'], 2 * 11 + 6)          # one strip per link (+ padding)
        self.assertTrue(data['strip_has_ink'] and data['same_height'] and data['page_without_links_same'])

    def test_rotated_pages_and_many_labels_do_not_break_and_cancel_leaves_nothing(self):
        out = self.run_py('''
reader = pypdf.PdfReader(str(root / "book.pdf")); writer = pypdf.PdfWriter(clone_from=reader)
writer.pages[0].rotate(90); (root / "rot.pdf").write_bytes(b""); writer.write(str(root / "rot.pdf"))
many = [{"kind": "local", "url": f"file:///t{i}.mp3", "label": "A very long audio name " * 10} for i in range(12)]
stats = m.write_enriched_pdf(root / "rot.pdf", {1: many}, root / "rot_e.pdf")
class Stop(Exception): pass
def check(): raise Stop()
cancelled = False
try: m.write_enriched_pdf(root / "book.pdf", {2: many}, root / "cancel.pdf", check)
except Stop: cancelled = True
print(json.dumps({"links": stats["links"], "cancelled": cancelled, "exists": (root / "cancel.pdf").exists(), "partial": [p.name for p in root.glob("*.partial")]}))
''')
        data = json.loads(out.strip().splitlines()[-1])
        self.assertEqual(data, {'links': 12, 'cancelled': True, 'exists': False, 'partial': []})


class EnrichTaskTests(Base):
    def make_app(self, writer):
        tr = SimpleNamespace(model='small', language=None, backend=None)
        app = self.app.App(self.root, 'final.mp4', str(SCRIPT), tr, 10)
        self.app.write_enriched_pdf = writer
        return app

    def test_requires_a_chosen_pdf_and_numbered_tracks(self):
        app = self.make_app(lambda *a, **k: self.fail('must not write'))
        with self.assertRaises(ValueError) as caught:
            app.task_enrich_pdf(self.app.Job())
        self.assertIn('Choose a PDF', str(caught.exception))
        self.choose_pdf()
        (self.root / 'plain.mp3').write_bytes(b'x')
        with self.assertRaises(ValueError) as caught:
            app.task_enrich_pdf(self.app.Job())
        self.assertIn('page number', str(caught.exception))

    def test_writes_next_to_the_pdf_with_youtube_links_when_an_id_is_set(self):
        (self.root / '010_a.mp3').write_bytes(b'x')
        self.choose_pdf(offset=2)
        (self.root / '.mp3cover' / 'youtube-url.txt').write_text('https://www.youtube.com/watch?v=k9EYjn5f_nE\\n')
        calls = []
        def writer(src, plan, out, check, progress):
            calls.append((src.name, out.name, {p: [i['url'] for i in v] for p, v in plan.items()}))
            progress(0.5, 'half')
            return {'pages': 1, 'links': 1, 'skipped': []}
        app = self.make_app(writer)
        job = self.app.Job()
        app.task_enrich_pdf(job)
        self.assertEqual(calls, [('book.pdf', 'book_enriquecido.pdf', {12: ['https://youtu.be/k9EYjn5f_nE?t=0']})])
        self.assertTrue(job.line.startswith('OK: book_enriquecido.pdf (1 links on 1 pages, YouTube links'), job.line)

    def test_local_mode_when_no_youtube_id_and_a_stop_request_aborts(self):
        (self.root / '010_a.mp3').write_bytes(b'x')
        self.choose_pdf()
        seen = []
        def writer(src, plan, out, check, progress):
            seen.append(plan[10][0]['kind'])
            check()
            self.fail('should have been cancelled before finishing')
        app = self.make_app(writer)
        job = self.app.Job(); job.cancel_event.set()
        with self.assertRaises(self.app.JobCancelled):
            app.task_enrich_pdf(job)
        self.assertEqual(seen, ['local'])

    def test_state_lists_enriched_pdfs_and_the_youtube_id(self):
        (self.root / '010_a.mp3').write_bytes(b'x')
        self.choose_pdf()
        (self.root / 'book_enriquecido.pdf').write_bytes(b'%PDF')
        state = self.app.build_state(self.root, 'final.mp4')
        self.assertEqual(state['pdf']['enriched'], ['book_enriquecido.pdf'])
        self.assertEqual(state['pdf']['yt_id'], '')
        (self.root / '.mp3cover' / 'youtube-url.txt').write_text('https://youtu.be/abcDEF12345\\n')
        self.assertEqual(self.app.build_state(self.root, 'final.mp4')['pdf']['yt_id'], 'abcDEF12345')


class EnrichViewerTests(unittest.TestCase):
    def test_viewer_has_the_button_info_links_and_route(self):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        for ident in ('pdfEnrich', 'pdfEnrichRow', 'pdfEnrichInfo', 'pdfEnrichedLinks'):
            self.assertIn(f'id="{ident}"', html)
        self.assertIn("'/api/pdf/enrich': 'pdfEnrich'", html)                 # spinner on the pressed button
        self.assertIn("$('#pdfEnrich').onclick = () => startJob('/api/pdf/enrich'", html)
        self.assertIn('pdfEnrichYt', html); self.assertIn('pdfEnrichLocal', html)
        self.assertIn('"/api/pdf/enrich"', SOURCE)
        self.assertIn('app.task_enrich_pdf', SOURCE)


if __name__ == '__main__':
    unittest.main()
