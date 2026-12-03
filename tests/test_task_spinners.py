"""Task-button lifecycle tests through the embedded viewer's real JavaScript."""
from pathlib import Path
import subprocess
import unittest

SCRIPT=Path(__file__).resolve().parents[1]/'audiocover.sh'


class TaskSpinnerTests(unittest.TestCase):
    def run_js(self, assertions):
        html=SCRIPT.read_text().split("cat <<'HTMLEOF'\n",1)[1].split('\nHTMLEOF',1)[0]
        self.assertTrue('// ---- task button spinners' in html, 'Spinner lifecycle not implemented')
        code=html.split('// ---- task button spinners\n',1)[1].split('// ---- task button spinners end',1)[0]
        harness=r'''
const assert=require('node:assert/strict');
const button=(id,key='')=>({id,dataset:{taskKey:key},textContent:'Original label',attrs:{},classes:new Set(),
 classList:{toggle(name,on){on?this.owner.classes.add(name):this.owner.classes.delete(name);}},
 setAttribute(name,value){this.attrs[name]=value;}});
let buttons=[button('rebuild'),button('genAll'),button('fixChapters'),button('','subs-track:book')];
buttons.forEach(b=>b.classList.owner=b);
const document={querySelectorAll:()=>buttons};
const busy=id=>buttons.find(b=>(b.dataset.taskKey||b.id)===id).classes.has('task-running');
'''+code+'\n(async()=>{\n'+assertions+'\n})().catch(error=>{console.error(error);process.exitCode=1;});'
        result=subprocess.run(['node','-e',harness],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)

    def test_spinner_starts_immediately_and_clears_on_request_error(self):
        self.run_js(r'''
let reject;
const request=withTaskSpinner('rebuild',()=>new Promise((_,r)=>{reject=r;}),true);
assert.equal(busy('rebuild'),true);
assert.equal(buttons[0].attrs['aria-busy'],'true');
assert.equal(buttons[0].textContent,'Original label');
reject(new Error('request failed'));
await assert.rejects(request,/request failed/);
assert.equal(busy('rebuild'),false);
assert.equal(buttons[0].attrs['aria-busy'],'false');
''')

    def test_background_spinner_tracks_completion_and_failure_not_just_post(self):
        self.run_js(r'''
await withTaskSpinner('genAll',async()=>({running:true,kind:'subs-all'}),true);
assert.equal(busy('genAll'),true);
updateJobTaskSpinner({running:true},taskSpinnerEpoch);
assert.equal(busy('genAll'),true);
updateJobTaskSpinner({running:false,returncode:1},taskSpinnerEpoch);
assert.equal(busy('genAll'),false);
await withTaskSpinner('fixChapters',async()=>({state:{},job:{running:true,kind:'chapters'}}),true);
assert.equal(busy('fixChapters'),true);
updateJobTaskSpinner({running:false,returncode:0},taskSpinnerEpoch);
assert.equal(busy('fixChapters'),false);
await withTaskSpinner('fixChapters',async()=>({state:{},job:null}),true);
assert.equal(busy('fixChapters'),false);
''')

    def test_dynamic_track_button_survives_rerender_and_stale_poll_does_not_stop_it(self):
        self.run_js(r'''
const oldEpoch=taskSpinnerEpoch;
await withTaskSpinner('subs-track:book',async()=>({running:true}),true);
buttons[3]=button('','subs-track:book');buttons[3].classList.owner=buttons[3];
syncTaskSpinners();
assert.equal(busy('subs-track:book'),true);
updateJobTaskSpinner({running:false},oldEpoch);
assert.equal(busy('subs-track:book'),true);
updateJobTaskSpinner({running:false},taskSpinnerEpoch);
assert.equal(busy('subs-track:book'),false);
''')

    def test_duplicate_clicks_do_not_submit_twice_and_other_failure_keeps_active_spinner(self):
        self.run_js(r'''
let resolve,calls=0;
const first=withTaskSpinner('rebuild',()=>new Promise(r=>{calls++;resolve=r;}),true);
assert.equal(await withTaskSpinner('rebuild',()=>{calls++;},true),null);
resolve({running:true});await first;
assert.equal(await withTaskSpinner('rebuild',()=>{calls++;},true),null);
assert.equal(calls,1);
await assert.rejects(withTaskSpinner('fixChapters',async()=>{throw new Error('busy');},true));
assert.equal(busy('rebuild'),true);
assert.equal(busy('fixChapters'),false);
''')

    def test_overlapping_request_spinners_use_counts_and_preserve_labels(self):
        self.run_js(r'''
let finishA,finishB;
const a=withTaskSpinner('genAll',()=>new Promise(r=>{finishA=r;}));
const b=withTaskSpinner('genAll',()=>new Promise(r=>{finishB=r;}));
finishA({});await a;assert.equal(busy('genAll'),true);
finishB({});await b;assert.equal(busy('genAll'),false);
assert.equal(buttons[1].textContent,'Original label');
assert.equal(taskKeyForRequest('/api/subs/track',{name:'book'}),'subs-track:book');
assert.equal(taskKeyForRequest('/api/yt/split',{kind:'mp4'}),'splitMp4');
assert.equal(taskKeyForRequest('/api/index/chapters',{}),'fixChapters');
''')

    def test_background_routes_and_dynamic_buttons_are_wired_to_the_lifecycle(self):
        source=SCRIPT.read_text()
        checks=["withTaskSpinner(buttonKey",
                "updateJobTaskSpinner(r.job, spinnerEpoch)",
                "await startJob('/api/index/chapters', {})",
                "await startJob('/api/index/regenerate'",
                "ccButton.dataset.taskKey = `subs-track:${tr.name}`",
                "return withTaskSpinner('npCreate'",
                "return withTaskSpinner('subDl'",
                "return withTaskSpinner('subDetect'",
                "return withTaskSpinner('retitleAll'",
                'button.task-running::before', '@keyframes task-spin']
        for check in checks:
            self.assertTrue(check in source,check)

    def test_regenerate_is_explicit_and_normal_generate_remains_cache_preserving(self):
        source=SCRIPT.read_text()
        for expected in ['id="regenSubs"', "{ force: true }, 'regenSubs'", "force: e.shiftKey", "job.total === 0", "cuesKey = '';"]:
            self.assertTrue(expected in source,expected)


if __name__=='__main__': unittest.main()
