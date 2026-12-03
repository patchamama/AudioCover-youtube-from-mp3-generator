"""Regression coverage for macOS metadata files in media folders."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'


class AppleDoubleTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mp3cover-test-')
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name)
        source = SCRIPT.read_text(encoding='utf-8')
        helper = source.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0]
        self.helper = self.folder / 'mp3cover.py'
        self.helper.write_text(helper, encoding='utf-8')

    def run_cli(self, *args):
        env = dict(os.environ, FINAL_NAME='final.mp4')
        return subprocess.run([sys.executable, str(self.helper), *args],
                              cwd=self.folder, env=env, capture_output=True, text=True)

    def media(self, name):
        (self.folder / name).write_bytes(b'fixture')

    def test_order_ignores_appledouble_audio_and_video(self):
        for name in ('track.mp3', 'track.mp4', 'clip.mp4', 'final.mp4',
                     '._track.mp3', '._track.mp4', '._clip.mp4'):
            self.media(name)
        (self.folder / 'order.txt').write_text('._track\ntrack\nclip\n', encoding='utf-8')
        result = self.run_cli('order', '.')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'track\tmp3\nclip\tvideo\n')
        self.assertEqual(result.stderr, '')

    def test_titles_skip_binary_appledouble_sidecar(self):
        self.media('track.mp3')
        self.media('._track.mp3')
        (self.folder / 'track.title.txt').write_text('Técnica de salida\n', encoding='utf-8')
        binary = b'\x00\x05\x16\x07' + b'\x00' * 33 + b'\xb0'
        (self.folder / '._track.title.txt').write_bytes(binary)
        result = self.run_cli('titles', '--dir', '.')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('Traceback', result.stderr)
        self.assertEqual((self.folder / 'track.title.txt').read_text(), 'Técnica de salida\n')
        self.assertEqual((self.folder / '._track.title.txt').read_bytes(), binary)

    def test_order_preserves_regular_media_and_legacy_final_rules(self):
        for name in ('audio.mp3', 'audio.mp4', 'external.mp4', 'final.mp4'):
            self.media(name)
        result = self.run_cli('order', '.')
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (0, 'audio\tmp3\nexternal\tvideo\n', ''))


if __name__ == '__main__':
    unittest.main()
