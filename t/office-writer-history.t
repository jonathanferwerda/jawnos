# tests-for: public/js/manager/office/08_writer.js public/js/manager/office.js perl/help/topics_apps.pl
# covers:    the Office Writer body keeps an unsent draft and versions in the
#            shared text store (text_history.js): a draft as it is typed, a
#            version on blur and before a save or close, a draft restored only
#            over the same body text, and the History button putting a version
#            back through the document model. The pure text functions are run
#            under node: words round-trip, a paragraph keeps its style and
#            inline runs when the body's shape holds, and a list, table or
#            picture is never dropped by a restore.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $writer = source('public/js/manager/office/08_writer.js');
my $office = source('public/js/manager/office.js');
my $help   = source('perl/help/topics_apps.pl');

# --- the document names its history ------------------------------------------
like($writer, qr/function officeWriterHistoryKey\(state\)/, 'the Writer names a document history');
like($writer, qr/'office:' \+ state\.uuid/, 'by its saved uuid');
like($writer, qr/officeWriterEdit\.historyBase = officeWriterHistoryText\(officeWriterEdit\.model\)/,
	'the body text at open is the draft base');

# --- a draft as it is typed --------------------------------------------------
like($writer, qr/\$\(document\)\.on\('input', '#office_writer_mount \[contenteditable="true"\]'/,
	'typing in the page is watched');
like($writer, qr/jawnosTextNote\(key, officeWriterHistoryText\(state\.model, active\), state\.historyBase/,
	'an unsent draft is noted with its base');
like($writer, qr/text: officeWriterRunsText\(officeWriterRunsFromElement\(this\)\)/,
	'the block being typed in rides along before it is committed');

# --- a version on blur, before a save, before a close -----------------------
like($writer, qr/\$\(document\)\.on\('focusout', '#office_writer_mount \[contenteditable="true"\]'/,
	'a blur commits the block');
like($writer, qr/officeWriterHistorySnapshot\(\);/, 'and takes a version');
like($writer, qr/officeWriterHistorySnapshot\(state\);/, 'a save takes one too');
like($writer, qr/if \(officeWriterEditing\) \{ officeWriterCommitActive\(\); \}\n\tofficeWriterHistorySnapshot\(\);/,
	'a close commits and takes a version');
like($office, qr/officeWriterHistorySnapshot\(slot\.officeWriterEdit\)/, 'closing the window does as well');
like($writer, qr/function officeWriterHistorySnapshot\(state\)/, 'one snapshot helper');
like($writer, qr/jawnosTextSnapshot\(key, text, true\)/, 'forced, so a pause snapshot never hides a leave');

# --- opening restores only over the same text --------------------------------
like($writer, qr/function officeWriterDraftRestore\(state, win\)/, 'opening asks for a draft');
like($writer, qr/jawnosTextDraftGet\(key, function\(rec\)/, 'through the shared store');
like($writer, qr/String\(rec\.base \|\| ''\) !== base/, 'the draft base must match the opened text');
like($writer, qr/kept in History/, 'a changed page keeps its saved text and says where the draft waits');
like($writer, qr/officeWriterDraftRestore\(officeWriterEdit, win\)/, 'and the load calls it');

# --- a successful save clears the draft --------------------------------------
like($writer, qr/jawnosTextDraftClear\(officeWriterHistoryKey\(state\)\)/, 'a save clears the draft');
like($writer, qr/state\.historyBase = officeWriterHistoryText\(state\.model\);/, 'and the base moves to the saved words');

# --- the History control -----------------------------------------------------
like($writer, qr/officeWriterToolbarButton\('office_writer_history', jawnosT\('History'\)\)/,
	'the Writer toolbar carries a History control');
like($writer, qr/\.office_writer_history', function\(\) \{/, 'with its own press');
like($writer, qr/jawnosTextHistoryShow\(key, this, \{/, 'which opens the shared panel');
like($writer, qr/current: function \(\) \{ return officeWriterHistoryText\(state\.model\); \}/,
	'the panel reads the model');
like($writer, qr/apply: function \(text\) \{ officeWriterHistoryApply\(text\); \}/,
	'and restores through the model');
like($writer, qr/state\.model\.blocks = officeWriterHistoryBlocks\(state\.model, text\);/, 'the apply rewrites the blocks');
like($writer, qr/officeWriterMarkDirty\(\);\n\tofficeWriterRender\(\);/, 'then re-renders and marks the page dirty');

# --- the help names the control and the limit --------------------------------
like($help, qr/'Save', 'History'/, 'the Office controls list History');
like($help, qr/History beside Save lists earlier versions of the page/, 'and the topic explains it');
like($help, qr/a list, table, picture or page break stays as it is/, 'including what a restore leaves alone');

# --- the pure text functions under node --------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to run the Writer text functions', 1 unless $node && -x $node;

	my ($fh, $probe) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'PROBE';
'use strict';
const fs = require('fs');
const vm = require('vm');

const source = fs.readFileSync(process.argv[2], 'utf8');

function extract(name) {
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

const names = ['officeWriterRunsText', 'officeWriterTextBlock', 'officeWriterBlockText',
	'officeWriterHistoryText', 'officeWriterHistoryBlocks'];
const sandbox = {};
vm.createContext(sandbox);
vm.runInContext(names.map(extract).join('\n') + '\nthis.api = {' + names.join(',') + '};\n', sandbox);
const api = sandbox.api;

function eq(actual, expected, what) {
	if (JSON.stringify(actual) !== JSON.stringify(expected)) {
		throw new Error(what + ': got ' + JSON.stringify(actual) + ', wanted ' + JSON.stringify(expected));
	}
}

// The body's words, one line a block; structure has no words.
const model = { blocks: [
	{ id: 'b1', type: 'p', runs: [ { t: 'Hello ' }, { t: 'world', b: true } ] },
	{ id: 'b2', type: 'h1', runs: [ { t: 'Title' } ] },
	{ id: 'b3', type: 'image', asset: 'asset-1' },
	{ id: 'b4', type: 'p', runs: [] }
] };
eq(api.officeWriterHistoryText(model), 'Hello world\nTitle\n', 'words, structure omitted');
eq(api.officeWriterHistoryText(model, { blockId: 'b1', text: 'Typing now' }),
	'Typing now\nTitle\n', 'the block being typed in is read from the DOM');

// The same shape keeps each block: type, inline runs, structural position.
const same = api.officeWriterHistoryBlocks(model, 'Hello world\nTitle\n');
eq(same.map(b => b.type), ['p', 'h1', 'image', 'p'], 'the shape holds');
eq(same[0].runs, [ { t: 'Hello ' }, { t: 'world', b: true } ], 'an unchanged line keeps its inline runs');
eq(same[2].asset, 'asset-1', 'the picture stays where it was');
eq(new Set(same.map(b => b.id)).size, 4, 'every block has its own id');

// A changed line keeps its block and style, but is one plain run.
const edited = api.officeWriterHistoryBlocks(model, 'Hello there\nTitle\n');
eq(edited[0].type, 'p', 'the paragraph stays a paragraph');
eq(edited[0].runs, [ { t: 'Hello there' } ], 'its new words are one run');
eq(edited[1].type, 'h1', 'the heading beside it keeps its style');

// A new line becomes a paragraph; the picture is not displaced or dropped.
const grown = api.officeWriterHistoryBlocks(model, 'Hello world\nTitle\n\nAnother line');
eq(grown[grown.length - 1].runs, [ { t: 'Another line' } ], 'a new line is a paragraph');
eq(grown.filter(b => b.type === 'image').length, 1, 'the picture survives a longer body');
eq(new Set(grown.map(b => b.id)).size, grown.length, 'the new block gets a fresh id');

// A list and a table are structure: left alone, never in the words.
const rich = { blocks: [
	{ id: 'b1', type: 'p', runs: [ { t: 'Before' } ] },
	{ id: 'b2', type: 'list', items: [ { level: 0, runs: [ { t: 'one' } ] } ] },
	{ id: 'b3', type: 'table', rows: [ [ { runs: [ { t: 'cell' } ] } ] ] },
	{ id: 'b4', type: 'p', runs: [ { t: 'After' } ] }
] };
eq(api.officeWriterHistoryText(rich), 'Before\nAfter', 'a list and a table have no words of their own');
const restored = api.officeWriterHistoryBlocks(rich, 'Before\nAfter');
eq(restored.map(b => b.type), ['p', 'list', 'table', 'p'], 'a restore keeps the list and the table');

console.log('ok');
PROBE
	close $fh;

	my $out = `$node "$probe" "$root/public/js/manager/office/08_writer.js" 2>&1`;
	my $status = $? >> 8;
	is($status, 0, 'the Writer text round-trip holds under node') or diag($out);
}

done_testing();
