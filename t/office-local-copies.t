# tests-for: public/js/manager/office/12_documents.js public/js/manager/office/06_grid.js public/js/manager/office/10_slides.js public/js/manager/office.js templates/apps/office_app.html.ep perl/help/topics_apps.pl
# covers:    virtual local copies of an Office spreadsheet and presentation in
#            the browser's document store (jawnos_documents): the model written
#            as the person edits, restored on reopen only over the same saved
#            version, a copy from an earlier version kept rather than laid over
#            the newer one, and cleared by a successful save. The deck also
#            keeps the shared text history (text_history.js) for its slide text
#            and Speaker notes: a stable key per box, a draft on input, a
#            version on blur and before a save, and History restoring words
#            through the deck's model. The pure helpers run under node.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $docs   = source('public/js/manager/office/12_documents.js');
my $grid   = source('public/js/manager/office/06_grid.js');
my $slides = source('public/js/manager/office/10_slides.js');
my $office = source('public/js/manager/office.js');
my $help   = source('perl/help/topics_apps.pl');
my $templ  = source('templates/apps/office_app.html.ep');

# --- the document-model store is its own database ----------------------------
like($docs, qr/jawnosIdbOpen\('jawnos_documents', jawnos_documents_schema/, 'the models live in jawnos_documents');
like($docs, qr/createObjectStore\('models'\)/, 'in a models store');
unlike($docs, qr/jawnosIdbOpen\('jawnos_text'/, 'the text store is left alone');
like($docs, qr/function jawnosDocPut\(key, model, base\)/, 'a put takes the model and its base');
like($docs, qr/function jawnosDocGet\(key, cb\)/, 'a get answers a callback');
like($docs, qr/function jawnosDocClear\(key\)/, 'a clear removes one copy');
like($docs, qr/function jawnosDocNote\(key, model, base\)/, 'and an edit is noted');
like($docs, qr/var jawnos_doc_delay = \d+;/, 'with a debounce delay');
like($docs, qr/jawnos_doc_timers\[key\] = setTimeout/, 'the note waits a beat');
like($docs, qr/try \{ return JSON\.stringify\(model\); \} catch \(e\) \{ return ''; \}/,
	'only a plain JSON model is stored');

# --- the spreadsheet's copy ---------------------------------------------------
like($grid, qr/'office-sheet:' \+ state\.uuid/, 'a sheet is keyed by its own uuid');
like($grid, qr/return state\.uuid \+ ':v' \+ version;/, 'and based on its saved version');
like($grid, qr/jawnosDocNote\(officeSheetDocKey\(state\), state\.model, officeSheetDocBase\(state\)\)/,
	'every edit writes the live model');
like($grid, qr/officeGridDocRestore\(loadedState, win, finishLoad\)/,
	'opening asks for a local copy after the server model loads');
like($grid, qr/if \(String\(rec\.base \|\| ''\) !== base\)/, 'the copy must be over the same saved version');
like($grid, qr/A local copy of this sheet from an earlier version is kept\./,
	'a moved server model keeps the copy and says so');
like($grid, qr/state\.model = officeGridSanitizeModel\(rec\.model\);/, 'a matching copy replaces the model');
like($grid, qr/officeGridMarkDirty\(\);/, 'as unsaved edits');
like($grid, qr/Restored the local copy of this sheet\./, 'with a short note');
like($grid, qr/if \(officeSheetEdit && officeSheetEdit\.dirty && typeof jawnosDocPut == 'function'\)/,
	'closing keeps the unsaved model');
like($grid, qr/officeGridDocAfterSave\(state, false\);/, 'a successful save clears the copy');
like($grid, qr/officeGridDocAfterSave\(state, true\);/, 'a save with newer edits keeps them');
like($grid, qr/officeLocalCopyNotice\(jawnosT\('A local copy of this sheet from an earlier version is kept\.'\), key, win\)/,
	'the kept sheet copy is reported with the notice that can drop it');
like($grid, qr/officeLocalCopyNotice\('', '', null\)/, 'a save or a close takes the notice away');

# --- the kept copy is the person's to discard --------------------------------
# The notice beside the status carries an explicit Discard, which clears the
# browser's copy (jawnosDocClear) so the newer saved document stands.
like($office, qr/function officeLocalCopyNotice\(message, key, win, clear\)/, 'one helper shows the kept-copy notice');
like($office, qr/if \(typeof clear === 'function'\) \{ clear\(\); \}/,
	'a caller may bring its own clear');
like($office, qr/else if \(key && typeof jawnosDocClear == 'function'\) \{ jawnosDocClear\(key\); \}/,
	'its Discard clears that copy');
like($office, qr/officeLocalCopyNotice\('', '', win\);/, 'and takes the notice away with it');
like($office, qr/class="office_notice_discard" hint="Discard"/, 'the notice carries an explicit Discard control');
like($templ, qr/<div id="office_local_notice" hidden><\/div>/, 'the window holds the notice beside the status');
like($templ, qr/#office #office_local_notice\[hidden\] \{ display: none; \}/, 'hidden until a copy is kept');
like($templ, qr/#office \.office_notice_discard \{/, 'the Discard control has its own look');
like($slides, qr/officeLocalCopyNotice\('', '', null\)/, 'the deck save and close take the notice away too');

# --- the presentation's copy -------------------------------------------------
like($slides, qr/'office-slides:' \+ state\.uuid/, 'a deck is keyed by its own uuid');
like($slides, qr/officeSlidesDocRestore\(state, win, finishLoad\)/,
	'opening asks for the deck copy after the server model loads');
like($slides, qr/A local copy of this presentation from an earlier version is kept\./,
	'a moved server deck keeps the copy and says so');
like($slides, qr/officeSlidesSanitize\(rec\.model\);/, 'a matching copy is sanitized like a server model');
like($slides, qr/Restored the local copy of this presentation\./, 'and noted as restored');
like($slides, qr/if \(officeSlidesEdit\.dirty && typeof jawnosDocPut == 'function'\)/,
	'closing keeps the unsaved deck');
like($slides, qr/officeSlidesDocAfterSave\(state, false\);/, 'a successful save clears it');
like($slides, qr/officeSlidesDocAfterSave\(state, true\);/, 'a save with newer edits keeps them');
like($slides, qr/officeLocalCopyNotice\(jawnosT\('A local copy of this presentation from an earlier version is kept\.'\), key, win\)/,
	'the kept deck copy is reported with the notice that can drop it');

# --- the deck's text history -------------------------------------------------
like($slides, qr/function officeSlidesHistoryKey\(state, slideIndex, shapeId, notes\)/,
	'each text box has a history key');
like($slides, qr/'office-slides:' \+ state\.uuid \+ ':s' \+ index/, 'named by deck, slide and box');
like($slides, qr/\? \(head \+ ':notes'\) : \(head \+ ':shape:' \+ String\(shapeId \|\| ''\)\)/,
	'notes and slide text have their own streams');
like($slides, qr/function officeSlidesHistoryBases\(state\)/, 'the words at open are remembered per box');
like($slides, qr/jawnosTextNote\(notesKey, slide\.notes, officeSlidesHistoryBase\(state, notesKey\)\)/,
	'typing notes keeps a draft over the opened words');
like($slides, qr/jawnosTextNote\(textKey, \$\(this\)\.val\(\), officeSlidesHistoryBase\(state, textKey\)\)/,
	'typing slide text does the same');
like($slides, qr/\$\(document\)\.on\('focusout', '#office_slides_mount textarea\.office_slides_title, #office_slides_mount textarea\.office_slides_text, #office_slides_mount textarea\.office_slides_notes_text'/,
	'leaving a text box is watched');
like($slides, qr/officeSlidesHistorySnapshotField\(state, state\.activeSlide, notes \? '' : \$\(this\)\.attr\('data-shape-id'\), notes\)/,
	'and takes that box\'s version');
like($slides, qr/officeSlidesHistorySnapshot\(state\);\n\t\$\.ajax/, 'a save takes the deck\'s versions first');
like($slides, qr/officeSlidesHistoryClearDrafts\(state\);/, 'and clears the drafts');
like($slides, qr/officeSlidesHistoryButton\('text', shape\.id\)/, 'a slide text box carries History');
like($slides, qr/officeSlidesHistoryButton\('notes'\)/, 'Speaker notes carry History too');
like($slides, qr/jawnosTextHistoryShow\(key, this, \{/, 'which opens the shared panel');
like($slides, qr/current: function \(\) \{ return officeSlidesHistoryText\(state, slideIndex, shapeId, notes\); \}/,
	'the panel reads the box through the deck');
like($slides, qr/apply: function \(text\) \{ officeSlidesHistoryApply\(state, slideIndex, shapeId, notes, text\); \}/,
	'and restores through it');
like($slides, qr/slide\.notes = String\(text === null \|\| text === undefined \? '' : text\);/, 'a notes restore rewrites the notes');
like($slides, qr/officeSlidesSetShapeText\(state\.model, slideIndex, shapeId, text\)/, 'a text restore rewrites the shape');
like($slides, qr/officeSlidesMarkDirty\(\);\n\tofficeSlidesRender\(\);/, 'then marks the deck dirty and redraws');
like($templ, qr/#office \.office_slides_notes_head \{ display: flex;/, 'the notes header holds its History control');
like($templ, qr/#office \.office_slides_shape_history \{ position: absolute;/, 'a text box\'s History sits in its corner');

# --- a grouped shape's text box has its own History --------------------------
# The deck's History reached only top-level shapes; a text box inside a group is
# edited like any other, so the lookup walks groups, the walk collects every box
# (its own words, draft and versions), and the button is drawn on the child.
like($slides, qr/function officeSlidesWalkTextShapes\(slide, visit\)/, 'one walk reaches every text box, grouped or not');
like($slides, qr/if \(shape\.type === 'group'\) \{ walk\(shape\.children\); \}/, 'and goes down through a group');
like($slides, qr/officeSlidesWalkTextShapes\(slide, function\(shape\) \{\n\t\t\tout\[officeSlidesHistoryKey/,
	'the words each box opened with include grouped boxes');
like($slides, qr/officeSlidesWalkTextShapes\(slide, function\(shape\) \{\n\t\t\tofficeSlidesHistorySnapshotField/,
	'a save takes a version of a grouped box too');
like($slides, qr/officeSlidesWalkTextShapes\(slide, function\(shape\) \{\n\t\t\tjawnosTextDraftClear/,
	'and the drafts are cleared for them');
like($slides, qr/var shape = officeSlidesFindShapeDeep\(slide, shapeId\);\n\tif \(!shape \|\| shape\.type === 'image'\)/,
	'a text box\'s words are set through the deep lookup');
like($slides, qr/var shape = officeSlidesFindShapeDeep\(slide, shapeId\);\n\treturn shape \? String\(shape\.text/,
	'and History reads a grouped box through it');
like($slides, qr/officeSlidesAppendShape\(groupHolder, fakeSlide, child, editable\);/, 'a grouped child is drawn like any other shape');
unlike($slides, qr/if \(!deep\)/, 'so its History is no longer skipped');
like($slides, qr/holder\.appendChild\(officeSlidesHistoryButton\('text', shape\.id\)\);/, 'every editable text box carries History');

# --- closing a window keeps both copies --------------------------------------
like($office, qr/12_documents\.js/, 'the document store is one of the Office parts');
like($office, qr/jawnosDocPut\(officeSheetDocKey\(slot\.officeSheetEdit\), slot\.officeSheetEdit\.model, officeSheetDocBase\(slot\.officeSheetEdit\)\)/,
	'a released window writes its unsaved sheet');
like($office, qr/officeSlidesHistorySnapshot\(slot\.officeSlidesEdit\)/, 'and takes the deck\'s text versions');
like($office, qr/jawnosDocPut\(officeSlidesDocKey\(slot\.officeSlidesEdit\), slot\.officeSlidesEdit\.model, officeSlidesDocBase\(slot\.officeSlidesEdit\)\)/,
	'and writes its unsaved deck');

# --- the help names the copies and the boundary ------------------------------
like($help, qr/keeps a copy of the sheet in this browser/, 'the help names the spreadsheet copy');
like($help, qr/keeps a copy of the deck in this browser/, 'and the presentation copy');
like($help, qr/a successful save clears the copy/, 'including when it goes away');
like($help, qr/History beside a slide\\'s text box and beside Speaker notes/, 'the deck History control');
like($help, qr/and beside a text box inside a group/, 'and a grouped text box carries History too');
like($help, qr/Discard on the notice throws the earlier copy away/, 'the help names Discard on the kept-copy notice');
like($help, qr/'Discard'/, 'and Discard is one of the Office controls');
like($help, qr/it restores words only/, 'and the text-only boundary');

# --- the pure helpers under node ---------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to run the Office local-copy helpers', 1 unless $node && -x $node;

	my ($fh, $probe) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'PROBE';
'use strict';
const fs = require('fs');
const vm = require('vm');

function extract(source, name) {
	const start = source.indexOf('function ' + name + '(');
	if (start < 0) { throw new Error('no ' + name); }
	let depth = 0;
	for (let i = source.indexOf('{', start); i < source.length; i++) {
		if (source[i] === '{') { depth++; }
		else if (source[i] === '}') {
			depth--;
			if (depth === 0) { return source.slice(start, i + 1); }
		}
	}
	throw new Error('unbalanced ' + name);
}

const docs = fs.readFileSync(process.argv[2], 'utf8');
const grid = fs.readFileSync(process.argv[3], 'utf8');
const slides = fs.readFileSync(process.argv[4], 'utf8');

const sandbox = {};
vm.createContext(sandbox);
const body = [
	extract(docs, 'jawnosDocPlain'),
	extract(docs, 'jawnosDocParse'),
	extract(docs, 'jawnosDocEqual'),
	extract(grid, 'officeSheetDocKey'),
	extract(grid, 'officeSheetDocBase'),
	extract(slides, 'officeSlidesFindShape'),
	extract(slides, 'officeSlidesFindShapeDeep'),
	extract(slides, 'officeSlidesSetShapeText'),
	extract(slides, 'officeSlidesHistoryKey'),
	extract(slides, 'officeSlidesHistoryText'),
	extract(slides, 'officeSlidesWalkTextShapes'),
	extract(slides, 'officeSlidesHistoryBases')
].join('\n');
vm.runInContext(body + '\nthis.api = { jawnosDocPlain, jawnosDocParse, jawnosDocEqual,'
	+ ' officeSheetDocKey, officeSheetDocBase, officeSlidesFindShape, officeSlidesFindShapeDeep,'
	+ ' officeSlidesSetShapeText, officeSlidesHistoryKey, officeSlidesHistoryText,'
	+ ' officeSlidesWalkTextShapes, officeSlidesHistoryBases };\n', sandbox);
const api = sandbox.api;

function eq(actual, expected, what) {
	if (JSON.stringify(actual) !== JSON.stringify(expected)) {
		throw new Error(what + ': got ' + JSON.stringify(actual) + ', wanted ' + JSON.stringify(expected));
	}
}

// Only plain data is stored: a function is dropped, a cycle is refused.
const model = { sheets: [ { name: 'Sheet 1', rows: [ [ { v: 'x' } ] ], cols: [ 120 ] } ] };
const plain = api.jawnosDocPlain({ a: 1, f: () => 1 });
eq(plain, '{"a":1}', 'a function never reaches the store');
const cyclic = {}; cyclic.self = cyclic;
eq(api.jawnosDocPlain(cyclic), '', 'a cyclic model is refused');
eq(api.jawnosDocPlain(null), '', 'nothing is not a model');
eq(api.jawnosDocParse(plain), { a: 1 }, 'a stored model parses back');
eq(api.jawnosDocParse('not json'), null, 'a broken snapshot answers nothing');

// The same model is the same copy; a changed cell is not.
const again = api.jawnosDocParse(api.jawnosDocPlain(model));
eq(again, model, 'the sheet model round-trips');
eq(api.jawnosDocEqual(model, again), true, 'an unchanged copy needs no restore');
again.sheets[0].rows[0][0].v = 'y';
eq(api.jawnosDocEqual(model, again), false, 'a changed cell does');

// The keys and bases name the document and the version it was typed on.
eq(api.officeSheetDocKey({ uuid: 'u1' }), 'office-sheet:u1', 'sheet key');
eq(api.officeSheetDocKey(null), '', 'no document, no key');
eq(api.officeSheetDocBase({ uuid: 'u1', version: 4 }), 'u1:v4', 'sheet base is the saved version');
eq(api.officeSheetDocBase({ uuid: 'u1', version: 5 }), 'u1:v5', 'a newer save is a different base');
eq(api.officeSheetDocBase({ uuid: 'u1' }), 'u1:v', 'an unsaved version still names the document');

// One stream per text box: the slide's title/text shape, and its notes.
const deck = { uuid: 'd1' };
eq(api.officeSlidesHistoryKey(deck, 1, 'x2', false), 'office-slides:d1:s1:shape:x2', 'slide text key');
eq(api.officeSlidesHistoryKey(deck, 1, '', true), 'office-slides:d1:s1:notes', 'notes key');
eq(api.officeSlidesHistoryKey(deck, 1, 'x2', false) === api.officeSlidesHistoryKey(deck, 1, 'x3', false), false,
	'two text boxes keep separate streams');
const slideModel = { uuid: 'd1', model: { slides: [
	{ notes: 'say this', shapes: [ { id: 'x1', type: 'title', text: 'Hello' } ] }
] } };
eq(api.officeSlidesHistoryText(slideModel, 0, 'x1', false), 'Hello', 'the title words');
eq(api.officeSlidesHistoryText(slideModel, 0, '', true), 'say this', 'the notes words');
eq(api.officeSlidesHistoryText(slideModel, 3, 'x1', false), '', 'a slide that is not there has no words');

// A text box inside a group is a box of its own: its words are read and written
// through the group, and it keeps the stream named by its own id.
const grouped = { uuid: 'g1', model: { slides: [
	{ notes: '', shapes: [
		{ id: 'x1', type: 'title', text: 'Top' },
		{ id: 'x2', type: 'group', children: [
			{ id: 'x3', type: 'text', text: 'Inside' },
			{ id: 'x4', type: 'group', children: [ { id: 'x5', type: 'text', text: 'Deeper' } ] }
		] }
	] }
] } };
eq(api.officeSlidesHistoryText(grouped, 0, 'x3', false), 'Inside', 'a grouped box reads its words');
eq(api.officeSlidesHistoryText(grouped, 0, 'x5', false), 'Deeper', 'a box inside a nested group too');
eq(api.officeSlidesSetShapeText(grouped.model, 0, 'x3', 'Changed'), true, 'a grouped box takes new words');
eq(grouped.model.slides[0].shapes[1].children[0].text, 'Changed', 'through its own place in the model');
eq(api.officeSlidesSetShapeText(grouped.model, 0, 'x5', 'Bottom'), true, 'so does a nested one');
eq(grouped.model.slides[0].shapes[1].children[1].children[0].text, 'Bottom', 'without touching its group');
eq(grouped.model.slides[0].shapes[1].children[0].id, 'x3', 'and the group keeps its children');
const bases = api.officeSlidesHistoryBases(grouped);
eq(Object.keys(bases).sort(), [
	'office-slides:g1:s0:notes',
	'office-slides:g1:s0:shape:x1',
	'office-slides:g1:s0:shape:x3',
	'office-slides:g1:s0:shape:x5'
], 'every text box has its own base, grouped or not');
eq(bases['office-slides:g1:s0:shape:x3'], 'Changed', 'a grouped box\'s base is its own words');
eq(bases['office-slides:g1:s0:shape:x5'], 'Bottom', 'and the nested box\'s is too');
const walked = [];
api.officeSlidesWalkTextShapes(grouped.model.slides[0], (shape) => { walked.push(shape.id); });
eq(walked, ['x1', 'x3', 'x5'], 'the walk visits the top box and the grouped boxes in order');

console.log('ok');
PROBE
	close $fh;

	my $out = `$node "$probe" "$root/public/js/manager/office/12_documents.js" "$root/public/js/manager/office/06_grid.js" "$root/public/js/manager/office/10_slides.js" 2>&1`;
	my $status = $? >> 8;
	is($status, 0, 'the Office local-copy helpers hold under node') or diag($out);
}

done_testing();
