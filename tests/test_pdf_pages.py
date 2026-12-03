"""PDF pages synced with media whose names start with digits (book page numbers)."""
import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'
SOURCE = SCRIPT.read_text()


class PdfOptionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mp3cover-pdf-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        helper = self.root / 'helper.py'
        helper.write_text(SOURCE.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0])
        spec = importlib.util.spec_from_file_location('pdf_helper', helper)
        self.app = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.app)
        (self.root / '.mp3cover').mkdir()

    def test_leading_digits_are_the_book_page(self):
        page = self.app.media_page
        self.assertEqual(page('010_Audio_2.8_LB_Kap._6_Mod._1_Aufg.2a,b'), 10)
        self.assertEqual(page('003_Transkript'), 3)
        self.assertEqual(page('12 intro'), 12)
        self.assertIsNone(page('Audio_010'))
        self.assertIsNone(page('Consejos'))

    def test_pdfs_are_listed_sorted_and_hidden_ones_ignored(self):
        for name in ('b.pdf', 'A.PDF', '._junk.pdf', 'notes.txt', 'c.mp3'):
            (self.root / name).write_bytes(b'x')
        self.assertEqual(self.app.pdf_files(self.root), ['A.PDF', 'b.pdf'])

    def test_options_validate_persist_and_never_show_without_a_file(self):
        (self.root / 'book.pdf').write_bytes(b'%PDF')
        opts, error = self.app.update_pdf_opts(self.root, {'pdf_show': True})
        self.assertEqual((opts['file'], opts['show']), ('', False))        # nothing chosen: cannot show
        opts, error = self.app.update_pdf_opts(self.root, {'pdf_file': 'book.pdf', 'pdf_show': True, 'pdf_offset': '-3'})
        self.assertIsNone(error)
        self.assertEqual(self.app.load_pdf_opts(self.root), {'file': 'book.pdf', 'show': True, 'offset': -3})
        _, error = self.app.update_pdf_opts(self.root, {'pdf_file': '../etc/passwd'})
        self.assertEqual(error, 'unknown PDF')
        _, error = self.app.update_pdf_opts(self.root, {'pdf_offset': 'abc'})
        self.assertEqual(error, 'invalid page offset')
        self.assertEqual(self.app.load_pdf_opts(self.root)['offset'], -3)    # rejected edits change nothing
        opts, _ = self.app.update_pdf_opts(self.root, {'pdf_offset': 10 ** 9})
        self.assertEqual(opts['offset'], 9999)
        (self.root / 'book.pdf').unlink()                                    # deleted PDF is forgotten
        self.assertEqual(self.app.load_pdf_opts(self.root)['file'], '')

    def test_state_exposes_track_pages_and_pdf_options(self):
        (self.root / '010_Audio.mp3').write_bytes(b'x')
        (self.root / 'plain.mp3').write_bytes(b'x')
        (self.root / 'book.pdf').write_bytes(b'%PDF')
        self.app.update_pdf_opts(self.root, {'pdf_file': 'book.pdf', 'pdf_offset': 2})
        state = self.app.build_state(self.root, 'final.mp4')
        pages = {t['name']: t['page'] for t in state['tracks']}
        self.assertEqual(pages, {'010_Audio': 10, 'plain': None})
        self.assertEqual(state['pdf'], {'file': 'book.pdf', 'show': False, 'offset': 2, 'files': ['book.pdf']})


class PdfViewerLogicTests(unittest.TestCase):
    def run_js(self, body):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        fn = 'function pdfPageFor' + html.split('function pdfPageFor', 1)[1].split('async function pdfEnsure', 1)[0]
        result = subprocess.run(['node', '-e', "const assert = require('node:assert/strict');\n" + fn + body], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_page_mapping_with_offset_and_bounds(self):
        self.run_js(r'''
assert.deepEqual(pdfPageFor({ page: 10 }, 2, 300), { media: 10, real: 12, out: false });
assert.deepEqual(pdfPageFor({ page: 10 }, -3, 300), { media: 10, real: 7, out: false });
assert.equal(pdfPageFor({ page: 10 }, -10, 300).out, true);       // page 0 does not exist
assert.equal(pdfPageFor({ page: 299 }, 5, 300).out, true);         // beyond the last page
assert.equal(pdfPageFor({ page: 299 }, 5, 0).out, false);          // page count not known yet
assert.equal(pdfPageFor({ page: null }, 2, 300), null);            // name without digits
assert.equal(pdfPageFor(null, 0, 300), null);
''')

    def test_html_has_listbox_toggle_offset_and_sync_controls(self):
        html = SOURCE.split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        for ident in ('pdfFile', 'pdfShow', 'pdfOffset', 'pdfOffsetMinus', 'pdfOffsetPlus', 'pdfSyncHere', 'pdfCanvas', 'pdfPrev', 'pdfNext'):
            self.assertIn(f'id="{ident}"', html)
        self.assertIn('<select id="pdfFile" size="3"', html)          # a real listbox
        self.assertIn('hidden>\n      <h2 data-i18n="pdfTitle"', html)   # hidden until a PDF exists


if __name__ == '__main__':
    unittest.main()
