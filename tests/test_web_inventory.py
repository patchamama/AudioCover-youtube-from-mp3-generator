"""Guards the web edition against losing features (same idea as test_feature_inventory.py)."""
import json
import re
import unittest
from pathlib import Path

WEB = Path(__file__).resolve().parents[1] / 'web'
MANIFEST = Path(__file__).resolve().parent / 'web_manifest.json'


def names():
    core, app, html = [(WEB / f).read_text(encoding='utf-8') for f in ('core.js', 'app.js', 'index.html')]
    return {
        'core_exports': sorted(set(re.findall(r'^export (?:async )?(?:function|const) (\w+)', core, re.M))),
        'app_functions': sorted(set(re.findall(r'^(?:async )?function (\w+)', app, re.M))),
        'html_ids': sorted(set(re.findall(r'id="([\w-]+)"', html))),
    }, core + app + html


NAMES, TEXT = names()

FEATURES = {
    'player that emulates the final video (cover, header, chapters, karaoke)': {
        'app_functions': ['drawCover', 'drawHeader', 'drawChapter', 'drawKaraoke', 'frame'], 'html_ids': ['screen', 'play', 'seek']},
    'fullscreen for screen recording': {'html_ids': ['fs'], 'text': ['requestFullscreen']},
    'MP4 recording (MediaRecorder, MP4 preferred)': {
        'core_exports': ['pickRecorderMime'], 'html_ids': ['record'], 'text': ['MediaRecorder', 'captureStream']},
    'Whisper in the browser with word timing': {
        'core_exports': ['wordsToCues'], 'html_ids': ['whisper', 'whisperModel', 'speechLang'], 'text': ['return_timestamps']},
    'translation in the browser (opus-mt, pivot through English)': {
        'core_exports': ['translationPlan', 'modelFor'], 'html_ids': ['translate', 'trLang']},
    'SRT / VTT import and export, ASS karaoke': {
        'core_exports': ['parseSubtitles', 'toSrt', 'toVtt', 'toAss', 'exportFileName'], 'html_ids': ['subFile', 'dlSrt', 'dlVtt', 'dlAss']},
    'chapters: text list, detection from subtitles': {
        'core_exports': ['parseChapters', 'chaptersToText', 'detectChapters', 'chapterIndexAt'],
        'html_ids': ['chapterText', 'detectChapters']},
    'PDF pages tied to numbered tracks with one global offset': {
        'core_exports': ['leadingPage', 'pageForTime', 'insertChapterLine'],
        'app_functions': ['setPdf', 'showPdfPage', 'pdfSync', 'pdfLibrary'],
        'html_ids': ['pdfFile', 'pdfShow', 'pdfOffset', 'pdfOffsetMinus', 'pdfOffsetPlus', 'pdfInfo', 'trackPage', 'trackTitle', 'trackInsert']},
    'new project and bundled example (audio, cover, PDF, subtitles)': {
        'app_functions': ['newProject', 'loadExample'], 'html_ids': ['newProject', 'loadExample'],
        'text': ['sample/sample.mp3', 'sample/cover.jpg', 'sample/sample.json']},
    'stop button and progress banner': {'app_functions': ['showJob'], 'html_ids': ['job', 'jobStop', 'jobFill'], 'text': ['const hideJob']},
    'cache busting stamp used by the deploy workflow': {'text': ["const ASSET_V = ''"]},
}


class WebInventoryTests(unittest.TestCase):
    def test_every_web_feature_is_still_present(self):
        for feature, needs in FEATURES.items():
            with self.subTest(feature=feature):
                missing = {k: [n for n in v if (n not in TEXT if k == 'text' else n not in NAMES[k])] for k, v in needs.items()}
                missing = {k: v for k, v in missing.items() if v}
                self.assertEqual(missing, {}, f'WEB FEATURE LOST: "{feature}" is missing {missing}')

    def test_nothing_recorded_in_the_web_manifest_has_disappeared(self):
        recorded = json.loads(MANIFEST.read_text())
        gone = {k: sorted(set(v) - set(NAMES.get(k, []))) for k, v in recorded.items()}
        gone = {k: v for k, v in gone.items() if v}
        self.assertEqual(gone, {}, 'Web names that existed before are gone. If deliberate, run: '
                                   'python3 tests/update_web_manifest.py\n' + json.dumps(gone, indent=1))

    def test_workflow_publishes_the_web_folder(self):
        workflow = (WEB.parent / '.github' / 'workflows' / 'pages.yml').read_text()
        self.assertIn('web/**', workflow)
        self.assertIn('cp -r web/.', workflow)


if __name__ == '__main__':
    unittest.main()
