"""Guards against losing features by accident (bad merge, careless edit, bulk replace).

1. FEATURES: every user-facing feature names the code and UI it needs. If one disappears the
   failure names the feature.
2. The manifest: every function / element id / API route that existed when it was last generated
   must still exist. After a deliberate removal run `python3 tests/update_manifest.py`.
3. A few behaviours that broke before are exercised directly.
"""
import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from inventory import MANIFEST, SCRIPT, extract

SOURCE = SCRIPT.read_text()
NAMES = extract(SOURCE)

# feature -> {kind: [names]}   (kinds: python, javascript, bash, html_ids, api_routes)
FEATURES = {
    'track list: play, regenerate CC, rename, retitle per track': {
        'javascript': ['renderList', 'editTitle', 'retitle', 'playTrack'], 'html_ids': ['list', 'trackFilter']},
    'chapter controls per chapter': {'javascript': ['chapterAction', 'playChapter'],
                                     'python': ['chapter_record', 'task_chapter', 'save_chapter_titles'],
                                     'api_routes': ['/api/chapter/action']},
    'chapter files: parsing, Audible durations, backups': {
        'python': ['parse_chapter_text', 'save_chapters', 'cmd_chapters', 'chapter_stamp', 'chapter_seconds']},
    'detect / correct chapters from the transcript (Capitulo/Chapter/Kapitel, 50 chars)': {
        'python': ['align_chapters', 'chapter_line', 'chapter_marker', 'chapter_words', 'retime_unmatched_chapters',
                   'task_chapters'], 'html_ids': ['fixChapters'], 'api_routes': ['/api/index/chapters']},
    'file editors (subtitles, VTT, chapters, index) with backups': {
        'python': ['read_editor_document', 'save_editor_document', 'strict_subtitle_segments', 'strict_chapter_document',
                   'backup_editor_file', 'safe_editor_path'],
        'javascript': ['openFileEditor', 'saveFileEditor', 'closeFileEditor', 'refreshEditedViews'],
        'html_ids': ['fileEditor', 'editorText', 'editSubs', 'editIndex', 'editChapters'],
        'api_routes': ['/api/editor/read', '/api/editor/save']},
    'readable transcript export (text and Markdown)': {
        'javascript': ['transcriptDocument', 'downloadTranscript', 'documentChapterHeading', 'transcriptChapters'],
        'html_ids': ['exportTxt', 'exportMd']},
    'Whisper progress reporting': {'python': ['mlx_transcribe_progress', 'transcribe_segments', 'task_subs']},
    'button spinners and job banner': {'javascript': ['withTaskSpinner', 'syncTaskSpinners', 'taskKeyForRequest',
                                                      'updateJobTaskSpinner', 'handleJob', 'startJob'],
                                       'html_ids': ['job', 'bar', 'jobLine']},
    'scroll to the progress bar when a task starts': {'javascript': ['showProgressTop', 'rebuildCoversIfDirty']},
    'stop button for every background task': {'python': ['JobCancelled', 'Job'], 'html_ids': ['jobStop'],
                                              'api_routes': ['/api/job/cancel']},
    'AppleDouble (._*) files are ignored': {'python': ['source_stems']},
    '.mov and external videos (re-encode, probe, upload)': {
        'bash': ['video_source', 'probe_video', 'convert_video'], 'python': ['source_media', 'is_video'],
        'html_ids': ['welcomeFiles', 'npFiles'],
        'text': ['accept=".mp3,.mp4,.mov', r"/\.(mp3|mp4|mov)$/i", 'VIDEO_EXTS = (".mp4", ".mov")']},
    'link files (.txt holding only a URL)': {'python': ['link_files', 'index_with_links', 'is_link_text'],
                                             'bash': ['is_link_file']},
    'projects (folders) and project switching': {'python': ['list_projects', 'switch_project'],
                                                 'javascript': ['renderFolders'], 'api_routes': ['/api/projects', '/api/project/switch']},
    'playback speed': {'javascript': ['applySpeed'], 'html_ids': ['speed']},
    'previous / next track and segment navigation': {'javascript': ['gotoSeg', 'segList', 'segIndex', 'updateSegButtons'],
                                                     'html_ids': ['prevTrack', 'nextTrack']},
    'session save / restore': {'javascript': ['saveSession', 'restoreSession']},
    'YouTube index with options (title, file name, duration)': {
        'python': ['chapter_index_lines', 'chapter_index_text', 'load_index_opts', 'full_title'],
        'html_ids': ['idxTitle', 'idxName', 'idxDur', 'indexText', 'regenIndex']},
    'cover without titles option': {'python': ['load_cover_opts'], 'bash': ['cover_titles', 'make_cover', 'track_stamp'],
                                    'html_ids': ['coverTitles']},
    'rebuild only what changed (stamps) and the final video': {'bash': ['convert_file', 'track_stamp'],
                                                               'api_routes': ['/api/rebuild']},
    'word-timed subtitles and karaoke overlay in the viewer': {
        'javascript': ['updateKaraoke', 'karaokeLoop', 'startKaraoke'], 'html_ids': ['subOverlay', 'karaoke']},
    'karaoke .ass file and burned-in karaoke video': {
        'python': ['cue_words', 'karaoke_cues', 'compose_ass', 'burn_karaoke', 'render_karaoke_state', 'karaoke_files'],
        'html_ids': ['burnGen', 'karaokeLinks'], 'api_routes': ['/api/karaoke/burn']},
    'subtitle translation (Argos and local LLM)': {
        'python': ['argos_translate', 'translate_with_llm', 'llm_translate', 'parse_numbered', 'ensure_ca_bundle',
                   'translation_langs', 'tr_subs_path', 'reset_argos_caches', 'srt_name', 'translated_srt_files'],
        'javascript': ['triggerDownload'],
        'html_ids': ['trLang', 'trEngine', 'trGen', 'trSrtLinks'], 'api_routes': ['/api/subs/translate']},
    'PDF pages in sync with media named after book pages': {
        'python': ['media_page', 'pdf_files', 'load_pdf_opts', 'update_pdf_opts'],
        'javascript': ['pdfPageFor', 'pdfShowPage', 'syncPdf', 'renderPdfCard', 'savePdf'],
        'html_ids': ['pdfFile', 'pdfShow', 'pdfOffset', 'pdfOffsetMinus', 'pdfOffsetPlus', 'pdfSyncHere', 'pdfCanvas',
                     'pdfPrev', 'pdfNext']},
    'PDF page drawn into each track cover of the final video': {
        'python': ['pdf_page_for_track', 'render_pdf_page', 'cmd_pdf_cover', 'cmd_pdf_stamp'], 'bash': ['pdf_stamp_for'],
        'text': ['pdf-cover', 'pdf-stamp', 'Portada: página del PDF']},
    'enriched PDF: audio labels in the right margin with YouTube / local / text-file links': {
        'python': ['label_from_stem', 'link_service', 'enrich_plan', 'enriched_pdf_path', 'enriched_pdf_files',
                   'write_enriched_pdf'],
        'html_ids': ['pdfEnrich', 'pdfEnrichRow', 'pdfEnrichInfo', 'pdfEnrichedLinks'], 'api_routes': ['/api/pdf/enrich'],
        'text': ['app.task_enrich_pdf', 'App.task_enrich_pdf = _enrich_pdf_task', 'ENRICHED_SUFFIX = "_enriquecido"']},
    'YouTube: download, subtitles, split by chapters': {
        'python': ['yt_check', 'task_download', 'task_split', 'fetch_media'],
        'api_routes': ['/api/yt/check', '/api/yt/split', '/api/yt/fetch']},
}


class FeatureInventoryTests(unittest.TestCase):
    def test_every_feature_is_still_present(self):
        for feature, needs in FEATURES.items():
            with self.subTest(feature=feature):
                missing = {kind: [n for n in names if (n not in SOURCE if kind == 'text' else n not in NAMES[kind])]
                           for kind, names in needs.items()}
                missing = {kind: names for kind, names in missing.items() if names}
                self.assertEqual(missing, {}, f'FEATURE LOST: "{feature}" is missing {missing}')

    def test_nothing_recorded_in_the_manifest_has_disappeared(self):
        recorded = json.loads(MANIFEST.read_text())
        gone = {kind: sorted(set(names) - set(NAMES.get(kind, []))) for kind, names in recorded.items()}
        gone = {kind: names for kind, names in gone.items() if names}
        self.assertEqual(gone, {}, 'Names that existed before are gone (a feature may have been lost). If the removal '
                                   'is deliberate run: python3 tests/update_manifest.py\n' + json.dumps(gone, indent=1))

    def test_every_feature_check_uses_real_name_kinds(self):
        for needs in FEATURES.values():
            self.assertTrue(set(needs) <= set(NAMES) | {'text'}, needs)


class BrokenBeforeBehaviourTests(unittest.TestCase):
    """Things that really broke once; kept as behaviour checks, not just name checks."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mp3cover-inventory-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        helper = self.root / 'helper.py'
        helper.write_text(SOURCE.split("cat <<'PYEOF'\n", 1)[1].split('\nPYEOF', 1)[0])
        spec = importlib.util.spec_from_file_location('inventory_helper', helper)
        self.app = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.app)

    def test_project_listing_works_with_videos_and_never_raises_name_error(self):
        """Regression: list_projects used VIDEO_EXTS, which a merge had deleted (NameError in /api/state)."""
        (self.root / 'bookA').mkdir(); (self.root / 'bookA' / 'x.mp3').write_bytes(b'x')
        (self.root / 'clips').mkdir(); (self.root / 'clips' / 'v.MOV').write_bytes(b'x')
        (self.root / 'empty').mkdir()
        self.app.ROOT = self.root
        names = {p['name'] for p in self.app.list_projects(self.root)}
        self.assertTrue({'bookA', 'clips'} <= names)
        self.assertNotIn('empty', names)

    def test_tracks_include_mov_and_skip_appledouble_and_karaoke_outputs(self):
        for name in ('a.mp3', 'b.mp4', 'c.mov', 'd.MOV', '._a.mp3', '._b.mp4', 'folder (karaoke).mp4'):
            (self.root / name).write_bytes(b'x')
        self.assertEqual(self.app.source_stems(self.root), ['a', 'b', 'c', 'd'])

    def test_video_formats_are_declared_once(self):
        self.assertEqual(self.app.VIDEO_EXTS, ('.mp4', '.mov'))

    def test_bash_can_find_an_original_mov(self):
        (self.root / 'clip.mov').write_bytes(b'x')
        lib = SOURCE.rsplit('\nmain "$@"', 1)[0]
        (self.root / 'lib.sh').write_text(lib)
        result = subprocess.run(['bash', '-c', 'source "$1"; video_source clip', 'x', str(self.root / 'lib.sh')],
                                cwd=self.root, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, 'clip.mov'))


if __name__ == '__main__':
    unittest.main()
