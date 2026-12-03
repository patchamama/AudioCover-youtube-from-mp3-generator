"""The bundled example (web/sample) must stay consistent: audio, cover, chapters and word-timed subtitles."""
import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

SAMPLE = Path(__file__).resolve().parents[1] / 'web' / 'sample'


class WebSampleTests(unittest.TestCase):
    def test_files_exist_and_are_small(self):
        for name, limit in (('sample.mp3', 400_000), ('cover.jpg', 300_000), ('sample.json', 50_000), ('sample.pdf', 800_000)):
            path = SAMPLE / name
            self.assertTrue(path.is_file(), name)
            self.assertLess(path.stat().st_size, limit, name)
        self.assertEqual((SAMPLE / 'cover.jpg').read_bytes()[:3], b'\xff\xd8\xff')
        self.assertEqual((SAMPLE / 'sample.pdf').read_bytes()[:5], b'%PDF-')

    def test_subtitles_chapters_and_words_are_consistent(self):
        data = json.loads((SAMPLE / 'sample.json').read_text(encoding='utf-8'))
        cues = data['cues']
        self.assertTrue(data['title'] and data['lang'] and cues)
        starts = [c['start'] for c in cues]
        self.assertEqual(starts, sorted(starts))
        squash = lambda s: re.sub(r'\s+', '', s)
        for cue in cues:
            self.assertLess(cue['start'], cue['end'])
            self.assertEqual(squash(''.join(w['text'] for w in cue['words'])), squash(cue['text']))
            self.assertTrue(all(cue['start'] <= w['start'] < w['end'] <= cue['end'] + 0.01 for w in cue['words']), cue['text'])
        chapters = [line for line in data['chapters'].splitlines() if line.strip()]
        # tracks carry the page they belong to; with the global offset they must land inside the sample PDF
        pages = [int(re.match(r'^\d{2}:\d{2}:\d{2} (\d+)', line)[1]) for line in chapters]
        self.assertEqual(pages, [1, 2])
        pdf = (SAMPLE / 'sample.pdf').read_bytes()
        count = len(re.findall(rb'/Type\s*/Page[^s]', pdf))
        self.assertEqual(data['pdf'], {'file': 'sample/sample.pdf', 'offset': 1})
        self.assertTrue(all(1 <= page + data['pdf']['offset'] <= count for page in pages), (pages, count))
        self.assertGreaterEqual(len(chapters), 2)
        self.assertTrue(all(re.match(r'^\d{2}:\d{2}:\d{2} \S', line) for line in chapters))

    @unittest.skipUnless(shutil.which('ffprobe'), 'ffprobe missing')
    def test_cues_fit_inside_the_audio(self):
        out = subprocess.run(['ffprobe', '-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', str(SAMPLE / 'sample.mp3')],
                             capture_output=True, text=True).stdout.strip()
        duration = float(out)
        cues = json.loads((SAMPLE / 'sample.json').read_text(encoding='utf-8'))['cues']
        self.assertLessEqual(cues[-1]['end'], duration + 0.2)


if __name__ == '__main__':
    unittest.main()
