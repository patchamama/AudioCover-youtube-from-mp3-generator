"""Readable subtitle export rules exercised through the viewer's JavaScript."""
from pathlib import Path
import subprocess
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'audiocover.sh'


class TranscriptExportTests(unittest.TestCase):
    def run_js(self, assertions, setup=''):
        html = SCRIPT.read_text().split("cat <<'HTMLEOF'\n", 1)[1].split('\nHTMLEOF', 1)[0]
        self.assertTrue('// ---- readable transcript exports' in html, 'Readable exporter not implemented')
        functions = html.split('// ---- readable transcript exports', 1)[1].split('function rebuildCues()', 1)[0]
        result = subprocess.run(['node', '-e', "const assert = require('node:assert/strict');\n" + setup + functions + assertions],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_paragraphs_join_wrapped_lines_and_remove_blank_lines(self):
        self.run_js(r'''
const cues = [[0, 1, 'Esta línea\n\ncontinúa'], [1, 2, 'sin cortes.'],
              [2, 3, '\n\nOtro párrafo\ntermina aquí.\n\n']];
assert.equal(transcriptDocument(cues, [], false),
             'Esta línea continúa sin cortes.\n\nOtro párrafo termina aquí.\n');
assert.equal(transcriptDocument([[0,1,'primer párrafo.\nsegundo párrafo.']],[],false),
             'primer párrafo.\n\nsegundo párrafo.\n');
assert.equal(transcriptDocument([], [], false), '');
assert.equal(transcriptDocument([[0, 1, ' \n\n ']], [], true), '');
''')

    def test_chapters_and_capitalized_headings_are_protected(self):
        self.run_js(r'''
const cues = [[0, 1, 'Capítulo 1'], [1, 2, 'LA BASE'], [2, 3, 'Este texto continúa'],
              [3, 4, 'aquí.'], [4, 5, 'Técnicas De Defensa'], [5, 6, 'más texto.'],
              [10, 11, 'Capítulo 2'], [11, 12, 'fin.']];
const chapters = [{start:0,title:'Capítulo 1'}, {start:10,title:'Capítulo 2'}];
const md = '# Capítulo 1\n\n### LA BASE\n\nEste texto continúa aquí.\n\n### Técnicas De Defensa\n\nmás texto.\n\n# Capítulo 2\n\nfin.\n';
assert.equal(transcriptDocument(cues, chapters, true), md);
assert.equal(transcriptDocument(cues, chapters, false), md.replace(/^#{1,3} /gm, ''));
assert.equal(transcriptDocument([[0,1,'capítulo El regreso a casa'],[1,2,'texto.'],[2,3,'KAPITEL zwei'],[3,4,'mehr.']],[],false),
             'capítulo El regreso a casa\n\ntexto.\n\nKAPITEL zwei\n\nmehr.\n');
assert.equal(transcriptDocument([[0,1,'Chapter four: The Road'],[1,2,'texto.']],[],true),
             '# Chapter four: The Road\n\ntexto.\n');
assert.equal(transcriptDocument([[0,1,'Chapters of life are long.']],[],true), 'Chapters of life are long.\n');
assert.equal(transcriptDocument([[0,1,'Chapter 3'],[1,2,'plain text.']],[],true),
             '# Chapter 3\n\nplain text.\n');
assert.equal(transcriptDocument([[0,1,'Chapter 3'],[10,11,'plain text.']], [{start:5,title:'Chapter 3'}],true),
             '# Chapter 3\n\nplain text.\n');
''')

    def test_acronyms_are_italic_but_roman_numerals_and_normal_compounds_are_not(self):
        self.run_js(r'''
const text = 'Usamos NASA y U-S-A, COVID-19 y U.S.A., pero IV y MMXXIV son romanos y e-learning no es una sigla.';
assert.equal(transcriptDocument([[0,1,text]],[],true),
 'Usamos *NASA* y *U-S-A*, *COVID-19* y *U.S.A.*, pero IV y MMXXIV son romanos y e-learning no es una sigla.\n');
assert.equal(transcriptDocument([[0,1,text]],[],false), text+'\n');
''')

    def test_markdown_escapes_literal_markup_and_does_not_italicize_headings(self):
        self.run_js(r'''
assert.equal(transcriptDocument([[0,1,'Chapter [One]'], [1,2,'NASA BASICS'],
 [2,3,'usa NASA con [notas] y *asteriscos*.']], [{start:0,title:'Chapter [One]'}], true),
 '# Chapter \\[One\\]\n\n### NASA BASICS\n\nusa *NASA* con \\[notas\\] y \\*asteriscos\\*.\n');
''')

    def test_context_heading_before_uppercase_article_with_fifty_word_limit(self):
        self.run_js(r'''
const cues = [[0,1,'Fundamentos de la técnica'], [1,2,'La práctica diaria mejora el equilibrio.']];
assert.equal(transcriptDocument(cues,[],true),
 '### Fundamentos de la técnica\n\nLa práctica diaria mejora el equilibrio.\n');
assert.equal(transcriptDocument(cues,[],false),
 'Fundamentos de la técnica\n\nLa práctica diaria mejora el equilibrio.\n');
for (const article of ['La','Los','Las','El','Lo','Un','Una','Unos','Unas']) {
 assert.ok(transcriptDocument([[0,1,'Conceptos de la práctica'],[1,2,article+' ejemplo continúa.']],[],true)
  .startsWith('### Conceptos de la práctica\n\n'));
}
const fifty='Conceptos '+Array(49).fill('de').join(' ');
const fiftyOne=fifty+' más';
assert.ok(!transcriptDocument([[0,1,Array(51).fill('TITLE').join(' ')]],[],true).startsWith('### '));
assert.ok(transcriptDocument([[0,1,fifty],[1,2,'El ejemplo sigue.']],[],true).startsWith('### '));
assert.ok(!transcriptDocument([[0,1,fiftyOne],[1,2,'El ejemplo sigue.']],[],true).startsWith('### '));
assert.equal(transcriptDocument([[0,1,'Conceptos de la práctica.'],[1,2,'La práctica sigue.']],[],true),
 'Conceptos de la práctica.\n\nLa práctica sigue.\n');
assert.equal(transcriptDocument([[0,1,'conceptos de la práctica'],[1,2,'La práctica sigue.']],[],true),
 'conceptos de la práctica La práctica sigue.\n');
assert.equal(transcriptDocument([[0,1,'Conceptos de la práctica'],[1,2,'la práctica sigue.']],[],true),
 'Conceptos de la práctica la práctica sigue.\n');
''')

    def test_chapter_offsets_follow_selected_source_and_view(self):
        self.run_js(r'''
assert.deepEqual(transcriptChapters(), [{start:100,title:'Local 1'}, {start:120,title:'Local 2'}]);
view='tracks'; cur='book';
assert.deepEqual(transcriptChapters(), [{start:0,title:'Local 1'}, {start:20,title:'Local 2'}]);
subSource.value='yt';
assert.deepEqual(transcriptChapters(), [{start:10,title:'Remote'}]);
view='full';
assert.deepEqual(transcriptChapters(), ytChapters);
''', '''
let view='full', cur=null;
const subSource={value:'whisper'};
const S={tracks:[{name:'book',start:100,duration:50,chapters:[{start:0,title:'Local 1'},{start:20,title:'Local 2'}]}]};
const trackBy = name => S.tracks.find(track=>track.name===name);
const ytChapters=[{start:110,title:'Remote'}];
''')

    def test_download_controls_are_links_with_accessible_empty_state(self):
        source = SCRIPT.read_text()
        self.assertTrue('<a id="exportTxt" href="#"' in source, "TXT must be a link")
        self.assertTrue('<a id="exportMd" href="#"' in source, "Markdown must be a link")
        self.assertNotIn('<button id="exportTxt"', source)
        self.assertNotIn('<button id="exportMd"', source)
        self.assertIn("event.preventDefault(); downloadTranscript('txt');", source)
        self.assertIn("event.preventDefault(); downloadTranscript('md');", source)
        self.run_js(r'''
updateTranscriptExportLinks([]);
for (const link of Object.values(links)) {
 assert.equal(link.attrs['aria-disabled'], 'true'); assert.equal(link.tabIndex, -1);
}
updateTranscriptExportLinks([[0,1,'plain text.']]);
for (const link of Object.values(links)) {
 assert.equal(link.attrs['aria-disabled'], 'false'); assert.equal(link.tabIndex, 0);
}
''', r'''
const links = Object.fromEntries(['#exportTxt','#exportMd'].map(id => [id,{
 attrs:{},setAttribute(name,value){this.attrs[name]=value;}
}]));
const $ = id => links[id];
''')

    def test_download_creates_utf8_file_without_modifying_cues(self):
        self.run_js(r'''
downloadTranscript('md');
assert.equal(link.download, 'book_transcript.md');
assert.equal(savedBlob.type, 'text/markdown;charset=utf-8');
assert.equal(clicked, true);
assert.equal(link.removed, true);
assert.deepEqual(cues, original);
assert.equal(savedBlob.parts.join(''), 'plain text.\n');
downloadTranscript('txt');
assert.equal(link.download, 'book_transcript.txt');
assert.equal(savedBlob.type, 'text/plain;charset=utf-8');
assert.equal(savedBlob.parts.join(''), 'plain text.\n');
''', r'''
let view='tracks', cur='book', ytTitleText='', ytId='';
const subSource={value:'whisper'}, S={folder:'project',tracks:[{name:'book',start:0,duration:1,chapters:[]}]};
const trackBy=name=>S.tracks.find(track=>track.name===name);
const ytChapters=[], cues=[[0,1,'plain text.']], original=JSON.parse(JSON.stringify(cues));
const activeCues=()=>cues;
let savedBlob, clicked=false;
const link={click(){clicked=true;},remove(){this.removed=true;}};
const document={createElement:()=>link,body:{appendChild(){}}};
class Blob { constructor(parts, options){this.parts=parts;this.type=options.type;savedBlob=this;} }
const URL={createObjectURL:()=> 'blob:fixture',revokeObjectURL(){}};
const setTimeout=fn=>fn();
''')


if __name__ == '__main__':
    unittest.main()
