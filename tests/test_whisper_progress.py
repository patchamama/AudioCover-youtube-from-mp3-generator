"""Deterministic transcription progress tests without real models or downloads."""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace, ModuleType
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'


class WhisperProgressTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='whisper-progress-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        source = SCRIPT.read_text().split("cat <<'PYEOF'\n",1)[1].split('\nPYEOF',1)[0]
        helper = self.root/'helper.py'; helper.write_text(source)
        spec=importlib.util.spec_from_file_location('progress_helper',helper)
        self.app=importlib.util.module_from_spec(spec);spec.loader.exec_module(self.app)

    def test_mlx_frame_progress_is_local_and_preserves_arguments_and_defaults(self):
        updates=[]; calls=[]
        class OriginalCounter:
            def __init__(self, **kwargs): pass
            def __enter__(self): return self
            def __exit__(self,*args): pass
            def update(self, n): pass
        namespace={'tqdm':SimpleNamespace(tqdm=OriginalCounter),'calls':calls}
        exec('''def transcribe(audio, *, verbose=None, option='unchanged', **kwargs):
    calls.append((audio, verbose, option, kwargs))
    with tqdm.tqdm(total=100, disable=True) as counter:
        counter.update(25)
        counter.update(75)
    return {'segments':[{'start':0,'end':10,'text':' text.'}], 'text':' text.', 'language':'en'}
''', namespace)
        fake=SimpleNamespace(transcribe=namespace['transcribe'])
        with patch.dict(sys.modules, {'mlx_whisper':fake}), patch.object(self.app,'detect_backend',return_value='mlx'):
            tr=self.app.Transcriber()
            result=tr._run('audio.wav',segments=True,progress=updates.append)
            self.assertEqual(result, ([(0,10,' text.')],'en'))
            self.assertEqual(updates,[0,0.25,1])
            self.assertIs(namespace['tqdm'].tqdm,OriginalCounter)
            self.assertEqual(calls[0],('audio.wav',None,'unchanged',
                {'path_or_hf_repo':'mlx-community/whisper-small-mlx','language':None,'condition_on_previous_text':False}))
            self.assertEqual(tr._run('intro.wav'),' text.')
            self.assertEqual(tr.busy,0)

    def test_mlx_counter_does_not_change_globals_during_nested_plain_call(self):
        plain=[];updates=[]
        class OriginalCounter:
            def __init__(self,**kwargs): plain.append('original')
            def __enter__(self): return self
            def __exit__(self,*args): pass
            def update(self,n): pass
        namespace={'tqdm':SimpleNamespace(tqdm=OriginalCounter)}
        exec("def transcribe(audio, *, setting='kept'):\n with tqdm.tqdm(total=10,disable=True) as counter:\n  counter.update(10)\n return setting",namespace)
        def report(fraction):
            updates.append(fraction)
            if fraction==0:
                self.assertEqual(namespace['transcribe']('other.wav'),'kept')
        result=self.app.mlx_transcribe_progress(namespace['transcribe'],'audio.wav',report)
        self.assertEqual(result,'kept')
        self.assertEqual(updates,[0,1])
        self.assertEqual(plain,['original'])

    def test_transcribe_segments_forwards_progress_and_preserves_cleaned_result(self):
        with patch.object(self.app,'detect_backend',return_value='mlx'):
            tr=self.app.Transcriber()
        updates=[]
        def convert(command,**kwargs):
            Path(command[-1]).write_bytes(b'fixture'*300)
            return SimpleNamespace(returncode=0)
        def run(audio,segments=False,progress=None):
            self.assertTrue(segments)
            progress(0.5)
            return [(0.123,1.456,' plain   text. ')], 'en'
        with patch.object(self.app.subprocess,'run',side_effect=convert), patch.object(tr,'_run',side_effect=run):
            result=tr.transcribe_segments(self.root/'audio.mp3',progress=updates.append)
        self.assertEqual(updates,[0.5])
        self.assertEqual(result, ([[0.12,1.46,'plain text.']],'en'))


    def test_faster_whisper_reports_while_generator_is_consumed(self):
        updates=[]
        def segments():
            yield SimpleNamespace(start=0,end=25,text=' first')
            self.assertEqual(updates[-1],0.25)
            yield SimpleNamespace(start=25,end=75,text=' second')
        model=SimpleNamespace(transcribe=lambda *args,**kwargs:(segments(),SimpleNamespace(language='en',duration=100)))
        with patch.object(self.app,'detect_backend',return_value='faster-whisper'):
            tr=self.app.Transcriber();tr._fw=model
            result=tr._run('audio.wav',segments=True,progress=updates.append)
        self.assertEqual(updates,[0,0.25,0.75,1])
        self.assertEqual(result, ([(0,25,' first'),(25,75,' second')],'en'))

    def test_first_task_and_multiple_tracks_report_real_partial_progress(self):
        snapshots=[]
        class FakeTranscriber:
            model='small';language='en';backend='fake'
            def transcribe_segments(self,media,progress=None):
                for fraction in [0,0.25,0.5,1]:
                    progress(fraction)
                    snapshots.append(job.snapshot()['percent'])
                return [[0,1,'plain text.']], 'en'
        (self.root/'one.mp3').write_bytes(b'fixture');(self.root/'two.mp3').write_bytes(b'fixture')
        app=self.app.App(self.root,'final.mp4',str(SCRIPT),FakeTranscriber(),10)
        job=self.app.Job();job.running=True
        with patch.object(self.app,'duration_of',return_value=100):
            app.task_subs(job,['one','two'],False)
        self.assertEqual(snapshots[:3],[0,12.5,25])
        self.assertEqual(snapshots[4:7],[50,62.5,75])
        self.assertLess(snapshots[-1],100)
        job.running=False;job.returncode=0
        self.assertEqual(job.snapshot()['percent'],100)
        self.assertTrue((self.root/'.mp3cover/subs/one.json').exists())

    def test_snapshot_honors_explicit_progress_and_failure_never_forces_completion(self):
        job=self.app.Job();job.running=True;job.total=1;job.percent=37.5
        self.assertEqual(job.snapshot()['percent'],37.5)
        job.running=False;job.returncode=1
        self.assertEqual(job.snapshot()['percent'],37.5)
        job.percent=None;job.running=True;job.done=0
        self.assertEqual(job.snapshot()['percent'],0)

    def test_transcription_failure_keeps_progress_and_existing_subtitles(self):
        class FakeTranscriber:
            model='small';language='en';backend='fake'
            def transcribe_segments(self,media,progress=None):
                progress(0.4)
                raise RuntimeError('backend failed')
        state=self.root/'.mp3cover/subs';state.mkdir(parents=True)
        saved=state/'one.json';saved.write_text('{"segments": [[0,1,"original"]]}')
        original=saved.read_bytes()
        app=self.app.App(self.root,'final.mp4',str(SCRIPT),FakeTranscriber(),10)
        job=self.app.Job();job.running=True
        with patch.object(self.app,'duration_of',return_value=100), self.assertRaisesRegex(RuntimeError,'backend failed'):
            app.task_subs(job,['one'],True)
        job.running=False;job.returncode=1
        self.assertEqual(job.snapshot()['percent'],40)
        self.assertEqual(saved.read_bytes(),original)

    def test_cached_generation_reports_no_work_but_explicit_regeneration_runs(self):
        calls=[]
        (self.root/'one.mp3').write_bytes(b'fixture')
        class FakeTranscriber:
            model='small';language='en';backend='fake'
            def transcribe_segments(self,media,progress=None):
                calls.append(media.name);progress(0.5)
                return [[0,1,'regenerated text.']], 'en'
        state=self.root/'.mp3cover/subs';state.mkdir(parents=True)
        (state/'one.json').write_text('{"segments":[[0,1,"old text."]]}')
        app=self.app.App(self.root,'final.mp4',str(SCRIPT),FakeTranscriber(),10)
        job=self.app.Job()
        app.task_subs(job,['one'],False)
        self.assertEqual(calls,[])
        self.assertEqual(job.snapshot()['total'],0)
        self.assertIn('No missing subtitles',job.line)
        with patch.object(self.app,'duration_of',return_value=100):
            app.task_subs(job,['one'],True)
        self.assertEqual(calls,['one.mp3'])
        self.assertEqual(json.loads((state/'one.json').read_text())['segments'],[[0,1,'regenerated text.']])


if __name__=='__main__':
    unittest.main()
