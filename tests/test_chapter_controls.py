"""Chapter actions are scoped to the indexed interval through the public API."""
from test_media_editors import SCRIPT
import test_media_editors as fixtures
import unittest
import json
from pathlib import Path


class ChapterControlTests(unittest.TestCase):
    setUp=fixtures.MediaEditorTests.setUp
    post=fixtures.MediaEditorTests.post
    read=fixtures.MediaEditorTests.read
    hashes=fixtures.MediaEditorTests.hashes
    def action(self,action,**updates):
        doc=self.read('chapters')
        payload={**doc,'action':action,'chapter_start':20,**updates}
        def start(kind,fn):
            if self.app.job.running:return False
            job=self.app.job;job.running=True;job.kind=kind;job.returncode=None
            try:fn(job);job.returncode=0
            except Exception as exc:job.line=str(exc);job.returncode=1
            finally:job.running=False
            return True
        self.app.start=start
        return self.post('/api/chapter/action',payload)

    def test_chapter_rename_changes_only_its_title(self):
        code,result=self.action('rename',title='New chapter name')
        self.assertEqual(code,200,result)
        self.assertEqual(self.mod.parse_chapter_text(self.chapter.read_text())[1],[(0,'Intro'),(20,'New chapter name')])
        self.assertFalse((self.root/'book.title.txt').exists())

    def test_chapter_title_transcription_is_clipped_and_preserves_other_titles(self):
        self.chapter.write_text('0:00 Intro\n0:20 Chapter 1\n0:25 Chapter 2\n')
        calls=[];self.app.tr.backend='fake'
        self.app.tr.transcribe_intro=lambda media,seconds,start=0:calls.append((media.name,seconds,start)) or 'Detected title'
        code,result=self.action('retitle');self.assertEqual(code,200,result)
        self.assertEqual(self.app.job.returncode,0,self.app.job.line)
        self.assertEqual(calls,[('book.mp3',5,20)])
        self.assertEqual(self.mod.parse_chapter_text(self.chapter.read_text())[1],[(0,'Intro'),(20,'Detected title'),(25,'Chapter 2')])

    def test_partial_subtitle_regeneration_preserves_other_regions_and_metadata(self):
        self.chapter.write_text('0:00 Intro\n0:20 Chapter 1\n0:30 Chapter 2\n')
        old=[[0,5,'before'],[18,22,'cross left'],[23,25,'inside'],[28,35,'cross right'],[40,45,'after']]
        self.cache.write_text(json.dumps({'model':'old','lang':'es','custom':42,'segments':old}))
        calls=[];self.app.tr.backend='fake'
        def transcribe(media,progress=None,start=0,duration=None):
            calls.append((start,duration));progress(0.5)
            return [[0,4,'new subtitle'],[9,12,'clipped']], 'es'
        self.app.tr.transcribe_segments=transcribe
        code,result=self.action('subs');self.assertEqual(code,200,result)
        self.assertEqual(self.app.job.returncode,0,self.app.job.line)
        data=json.loads(self.cache.read_text())
        self.assertEqual(calls,[(20,10)])
        self.assertEqual(data['segments'],[[0,5,'before'],[18,20,'cross left'],[20,24,'new subtitle'],[29,30,'clipped'],[30,35,'cross right'],[40,45,'after']])
        self.assertEqual((data['model'],data['lang'],data['custom']),('old','es',42))
        self.assertIn('new subtitle',(self.root/'final.srt').read_text())

    def test_stale_or_failed_chapter_actions_preserve_files(self):
        doc=self.read('chapters');before=self.hashes()
        code,_=self.post('/api/chapter/action',{**doc,'action':'rename','chapter_start':20,'title':'Bad','revision':'stale'})
        self.assertEqual(code,409);self.assertEqual(self.hashes(),before)
        self.app.tr.backend='fake'
        def failed(*args,**kwargs):raise RuntimeError('transcriber failed')
        self.app.tr.transcribe_segments=failed
        code,result=self.action('subs');self.assertEqual(code,200,result)
        self.assertEqual(self.app.job.returncode,1)
        self.assertEqual(self.hashes(),before)

    def test_every_track_and_index_chapter_has_four_independent_controls(self):
        import subprocess
        source=SCRIPT.read_text()
        render='function renderList() {'+source.split('function renderList() {',1)[1].split('// ---- track filter',1)[0]
        harness=r'''
const assert=require('node:assert/strict');
class Element{
 constructor(tag){this.tagName=tag;this.children=[];this.dataset={};this._text='';this.attrs={};}
 setAttribute(k,v){this.attrs[k]=v;}getAttribute(k){return this.attrs[k];}
 get textContent(){return this._text+this.children.map(child=>child.textContent||'').join('');}
 set textContent(value){this._text=value;this.children=[];}
 append(...items){this.children.push(...items);}appendChild(item){this.append(item);}
}
const list=new Element('ol'),$=()=>list,document={createElement:tag=>new Element(tag),createTextNode:text=>({textContent:text})};
const api=true,filterActive=()=>false,applyFilter=()=>{},syncTaskSpinners=()=>{},norm=s=>s.toLowerCase(),t=s=>s,fmt=String;
const S={backend:'fake',tracks:[{name:'book',title:'Book',start:0,duration:100,subs:true,chapter_revision:'hash',chapters:[{start:0,title:'Intro'},{start:20,title:'Chapter 1'}]}]};
const calls=[],playTrack=()=>{},playChapter=()=>{},startJob=()=>{},editTitle=()=>{},retitle=()=>{};
const chapterAction=(tr,ch,action)=>calls.push([ch.start,action]);
'''+render+r'''
renderList();
assert.equal(list.children.length,1);
const trackActs=list.children[0].children[3].children;
assert.equal(trackActs.length,4);
assert.deepEqual(trackActs.map(b=>b.textContent),['▶','↻','✎','🎙']);
for(const b of trackActs){assert.ok(b.title&&b.title===b.getAttribute('aria-label'));}
const rows=list.children[0].children[4].children;
assert.equal(rows.length,2);
for(const row of rows){assert.equal(row.className,'chapter-row');assert.equal(row.children[1].children.length,4);}
rows[1].children[1].children[1].onclick({stopPropagation(){}});
rows[1].children[1].children[2].onclick({stopPropagation(){}});
rows[1].children[1].children[3].onclick({stopPropagation(){}});
assert.deepEqual(calls,[[20,'subs'],[20,'rename'],[20,'retitle']]);
'''
        result=subprocess.run(['node','-e',harness],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
