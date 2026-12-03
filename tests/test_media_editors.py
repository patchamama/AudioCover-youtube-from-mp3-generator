"""Public editor API validation and canonical-file preservation."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

SCRIPT=Path(__file__).resolve().parents[1]/'audiocover.sh'


class MediaEditorTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix='media-editor-test-');self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name)
        helper=self.root/'helper.py';helper.write_text(SCRIPT.read_text().split("cat <<'PYEOF'\n",1)[1].split('\nPYEOF',1)[0])
        spec=importlib.util.spec_from_file_location('editor_helper',helper);self.mod=importlib.util.module_from_spec(spec);spec.loader.exec_module(self.mod)
        self.mod.ROOT=self.root;self.mod.FINAL='final.mp4';self.mod.duration_of=lambda _:100
        tr=SimpleNamespace(model='small',language='en',backend=None,warm_started=True,loaded_model='small',busy=0,error='')
        self.app=self.mod.App(self.root,'final.mp4',str(SCRIPT),tr,10)
        (self.root/'book.mp3').write_bytes(b'fixture')
        state=self.root/'.mp3cover';(state/'subs').mkdir(parents=True)
        self.cache=state/'subs/book.json';self.cache.write_text(json.dumps({'lang':'es','model':'small','custom':42,'segments':[[0,2,'Original.']]}))
        (state/'built.json').write_text(json.dumps({'tracks':[{'name':'book','title':'','start':0,'duration':100}], 'order':['book'],'total':100}))
        self.chapter=self.root/'book.txt';self.chapter.write_text('0:00 Intro\n0:20 Chapter 1\n')
        self.index=self.root/'youtube-index.txt';self.mod.write_index_file(self.root,'final.mp4')

    def post(self,path,data,host='localhost',header='mp3cover',length=None):
        handler=object.__new__(self.mod.Handler);handler.app=self.app;handler.path=path
        raw=json.dumps(data).encode();handler.rfile=io.BytesIO(raw)
        handler.headers={'Host':host,'X-Requested-By':header,'Content-Length':str(length if length is not None else len(raw))}
        result=[];handler._json=lambda value,code=200:result.append((code,value))
        handler._post()
        return result[0]

    def read(self,kind,**kwargs):
        status,doc=self.post('/api/editor/read',{'kind':kind,'name':'book','project':'',**kwargs})
        self.assertEqual(status,200,doc);return doc

    def save(self,doc,text,**kwargs):
        return self.post('/api/editor/save',{**doc,'text':text,**kwargs})

    def hashes(self):
        return {str(p.relative_to(self.root)):hashlib.sha256(p.read_bytes()).hexdigest() for p in self.root.rglob('*') if p.is_file()}

    def test_whisper_srt_save_preserves_metadata_and_updates_derived_srt(self):
        doc=self.read('whisper');original=self.cache.read_bytes()
        self.assertIn('00:00:00,000 --> 00:00:02,000',doc['text'])
        code,result=self.save(doc,'1\n00:00:00,000 --> 00:00:02,000\nEdited text.\n')
        self.assertEqual(code,200,result)
        data=json.loads(self.cache.read_text());self.assertEqual(data['segments'],[[0.0,2.0,'Edited text.']])
        self.assertEqual((data['lang'],data['model'],data['custom']),('es','small',42))
        self.assertIn('Edited text.',(self.root/'final.srt').read_text())
        self.assertEqual(Path(str(self.cache)+'.editor.bak').read_bytes(),original)
        again=self.read('whisper');self.assertEqual(self.save(again,again['text'].replace('Edited','Updated'))[0],200)
        self.assertEqual(Path(str(self.cache)+'.editor.bak').read_bytes(),original)

    def test_both_index_targets_save_and_manual_index_survives_automatic_refresh(self):
        doc=self.read('chapters');self.assertEqual(self.save(doc,'0:00 Intro\n0:25 Renamed chapter\n')[0],200)
        self.assertTrue((self.root/'.mp3cover/chapters-dirty').exists())
        self.assertEqual(self.mod.build_state(self.root,'final.mp4')['tracks'][0]['chapters'][1],{'start':25,'title':'Renamed chapter'})
        doc=self.read('index');text='0:00 Custom introduction\n0:30 Custom chapter\n'
        self.assertEqual(self.save(doc,text)[0],200)
        self.mod.write_index_file(self.root,'final.mp4')
        self.assertEqual(self.index.read_text(),text)
        self.assertEqual(self.mod.build_state(self.root,'final.mp4')['index_text'],text)
        status,result=self.post('/api/index/regenerate',{})
        self.assertEqual(status,200,result)
        self.assertIn('Renamed chapter',self.index.read_text())
        self.assertNotIn('Custom chapter',self.index.read_text())

    def test_youtube_vtt_save_preserves_format_and_can_be_reloaded(self):
        target=self.root/'yt-abcdefghijk.es.vtt';target.write_text('WEBVTT\n\n00:00.000 --> 00:02.000\nOriginal.\n')
        doc=self.read('youtube',video='abcdefghijk',lang='es')
        self.assertEqual(self.save(doc,doc['text'].replace('Original.','Texto corregido.'))[0],200)
        self.assertEqual(self.mod.parse_vtt(target.read_text()),[[0.0,2.0,'Texto corregido.']])
        self.assertIn('Original.',Path(str(target)+'.editor.bak').read_text())

    def test_invalid_stale_busy_project_and_oversized_requests_do_not_write(self):
        doc=self.read('whisper');before=self.hashes()
        for text in ['1\n00:00:02,000 --> 00:00:01,000\nBad.\n','1\nnot a time\nBad.\n',
                     '1\n00:00:00,000 --> 00:03:00,000\nToo long.\n\n2\n00:00:03,000 --> 00:00:04,000\nShort.\n']:
            self.assertEqual(self.save(doc,text)[0],400);self.assertEqual(self.hashes(),before)
        self.assertEqual(self.save(doc,doc['text'],revision='stale')[0],409)
        self.assertEqual(self.save(doc,doc['text'],project='other')[0],409)
        self.app.job.running=True
        self.assertEqual(self.save(doc,doc['text'])[0],409);self.app.job.running=False
        self.assertEqual(self.post('/api/editor/save',doc,length=9<<20)[0],413)
        self.assertEqual(self.hashes(),before)

    def test_editor_security_guards_and_symlink_targets(self):
        before=self.hashes()
        for body in [{'kind':'chapters','name':'../outside','project':''},
                     {'kind':'youtube','video':'../outside','lang':'es','project':''},
                     {'kind':'arbitrary','name':'book','project':''}]:
            self.assertGreaterEqual(self.post('/api/editor/read',body)[0],400)
        self.assertEqual(self.post('/api/editor/read',{},host='evil.example')[0],403)
        self.assertEqual(self.post('/api/editor/save',{},header='invalid')[0],403)
        self.assertEqual(self.hashes(),before)
        outside=self.root/'unrelated.txt';outside.write_text('DO NOT CHANGE')
        self.chapter.unlink();self.chapter.symlink_to(outside)
        status,_=self.post('/api/editor/read',{'kind':'chapters','name':'book','project':''})
        self.assertEqual(status,403);self.assertEqual(outside.read_text(),'DO NOT CHANGE')


if __name__=='__main__':unittest.main()
