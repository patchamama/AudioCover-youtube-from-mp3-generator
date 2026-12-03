"""Modal lifecycle tests: errors retain drafts and every close refreshes cues."""
from pathlib import Path
import subprocess
import unittest

SCRIPT=Path(__file__).resolve().parents[1]/'audiocover.sh'


class EditorUITests(unittest.TestCase):
    def run_js(self,assertions):
        source=SCRIPT.read_text()
        self.assertTrue('// ---- file editor modal' in source,'Editor modal not implemented')
        code=source.split('// ---- file editor modal\n',1)[1].split('// ---- file editor modal end',1)[0]
        setup=r'''
const assert=require('node:assert/strict');
const elements={};
const $=id=>elements[id]||(elements[id]={value:'',textContent:'',disabled:false,hidden:false,
 options:[],add(o){this.options.push(o);if(!this.value)this.value=o.value;},
 showModal(){this.open=true;},close(value){this.open=false;this.returnValue=value;}});
class Option{constructor(text,value){this.text=text;this.value=value;}}
let api=true,S={project:{current:''},tracks:[{name:'book',subs:true}],subs:{abcdefghijk:['es']}};
let view='full',cur=null,ytId='abcdefghijk',cuesKey='old',events=[];
const subSource={value:'whisper'};$('#subLang').value='es';
const t=key=>key,confirm=()=>true;
const withTaskSpinner=(key,fn)=>fn();
let response={kind:'whisper',name:'book',project:'',revision:'r1',file:'book.json',format:'srt',text:'original'};
let call=async(path,body)=>{events.push([path,body]);if(path.endsWith('/save'))return {ok:true};if(path==='/api/state')return S;return response;};
const loadWhisperSubs=async()=>events.push(['whisper']);
const loadYtCues=async lang=>events.push(['youtube',lang]);
const render=()=>events.push(['render']),rebuildCues=()=>events.push(['rebuild']);
'''
        result=subprocess.run(['node','-e',setup+code+'\n(async()=>{'+assertions+'})().catch(e=>{console.error(e);process.exitCode=1;});'],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)

    def test_save_uses_opening_document_and_closes_only_after_success(self):
        self.run_js(r'''
await openFileEditor('whisper','book');
assert.equal($('#fileEditor').open,true);
$('#editorText').value='corrected';
S.project.current='changed-in-other-tab';
await saveFileEditor();
const saved=events.find(event=>event[0]==='/api/editor/save')[1];
assert.equal(saved.project,'');assert.equal(saved.revision,'r1');assert.equal(saved.text,'corrected');
assert.equal($('#fileEditor').open,false);
''')

    def test_failed_save_keeps_modal_and_unsaved_draft_open(self):
        self.run_js(r'''
await openFileEditor('whisper','book');
$('#editorText').value='unsaved draft';
call=async()=>{throw new Error('stale revision');};
await saveFileEditor();
assert.equal($('#fileEditor').open,true);
assert.equal($('#editorText').value,'unsaved draft');
assert.equal($('#editorError').textContent,'stale revision');
assert.equal($('#editorSave').disabled,false);
''')

    def test_refresh_forces_rebuild_even_when_cue_counts_do_not_change(self):
        self.run_js(r'''
await refreshEditedViews();
assert.equal(cuesKey,'');
assert.deepEqual(events.map(event=>event[0]),['/api/state','whisper','youtube','render','rebuild']);
''')

    def test_close_and_escape_share_the_refresh_handler(self):
        source=SCRIPT.read_text()
        for text in ['id="fileEditor"', 'id="editorSave"', "addEventListener('close', refreshEditedViews)",
                     "$('#fileEditor').addEventListener('cancel'", "openFileEditor('index')", "openFileEditor('chapters')"]:
            self.assertTrue(text in source,text)
