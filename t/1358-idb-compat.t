# tests-for: public/js/manager/idb.js public/js/manager/text_history.js public/js/manager/coding/03_reload.js public/js/manager/office/12_documents.js lib/JawnOS/Manager/Core1_tables_hooks.pm docs/indexeddb.md
# covers:    the shared IndexedDB opener: a schema version independent of the
#            JawnOS VERSION, ordered migration steps with an in-transaction
#            backfill, and the compatible open (an older build meeting a newer
#            database reopens without a version and reads what it knows) - and
#            no store ever deletes its database on an upgrade.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $idb = source('public/js/manager/idb.js');
my $text = source('public/js/manager/text_history.js');
my $drafts = source('public/js/manager/coding/03_reload.js');
my $docs = source('public/js/manager/office/12_documents.js');
my $boot = source('lib/JawnOS/Manager/Core1_tables_hooks.pm');
my $doc = source('docs/indexeddb.md');

like($boot, qr{/js/manager/idb\.js}, 'the opener is in the core bundle, before the stores');
like($idb, qr/function jawnosIdbOpen\(name, version, spec, cb\)/, 'one opener for every store');
like($idb, qr/function jawnosIdbSteps\(steps, oldVersion, newVersion\)/, 'migrations are ordered steps');
like($idb, qr/function jawnosIdbBackfill\(tx, storeName, fn\)/, 'and a backfill runs inside the upgrade');
like($idb, qr/step\.up\(db, req\.transaction\)/, 'a step gets the upgrade transaction');
like($idb, qr/VersionError/, 'an older build recognises a newer database');
like($idb, qr/open\(false\)/, 'and reopens it without a version');
like($idb, qr/db\.onversionchange/, 'a version change closes this connection');
like($idb, qr/spec\.onBlocked/, 'a blocked upgrade is reported');
unlike($idb, qr/\.deleteDatabase\s*\(/, 'an upgrade never deletes the database');

for my $pair (
	[ 'text history', $text, 'jawnos_text', 'jawnos_text_schema', 'jawnos_text_steps' ],
	[ 'coding drafts', $drafts, 'jawnos_drafts', 'jawnos_drafts_schema', 'jawnos_drafts_steps' ],
	[ 'office models', $docs, 'jawnos_documents', 'jawnos_documents_schema', 'jawnos_doc_steps' ],
) {
	my ($label, $src, $db, $schema, $steps) = @$pair;
	like($src, qr/jawnosIdbOpen\('\Q$db\E', \Q$schema\E/, "$label opens through the shared opener");
	like($src, qr/\Q$schema\E = 1/, "$label has its own schema version");
	like($src, qr/steps: \Q$steps\E/, "$label has a migration list");
	unlike($src, qr/deleteDatabase/, "$label never deletes its database");
}

like($doc, qr/The JawnOS `VERSION` is not the schema\s+version/s, 'the policy names the app version boundary');
like($doc, qr/backfill/i, 'and the backfill rule');
like($doc, qr/Never.*deleteDatabase/s, 'and the never-delete rule');

# --- the step selector, run for real ----------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 2 unless $node && -x $node;
	my ($fh, $path) = tempfile(SUFFIX => '.js');
	print $fh <<'JS';
var fs = require('fs');
var vm = require('vm');
var src = fs.readFileSync(process.env.JAWNOS_IDB, 'utf8');
var ctx = { indexedDB: null };
vm.createContext(ctx);
vm.runInContext(src, ctx);
var steps = [
	{ version: 1, up: function () {} },
	{ version: 2, up: function () {} },
	{ version: 4, up: function () {} }
];
var from0 = ctx.jawnosIdbSteps(steps, 0, 2);
if (from0.length !== 2 || from0[0].version !== 1 || from0[1].version !== 2) { process.exit(3); }
var from1 = ctx.jawnosIdbSteps(steps, 1, 2);
if (from1.length !== 1 || from1[0].version !== 2) { process.exit(4); }
var none = ctx.jawnosIdbSteps(steps, 4, 4);
if (none.length !== 0) { process.exit(5); }
console.log('ok');
JS
	close $fh;
	my $out = `JAWNOS_IDB="$root/public/js/manager/idb.js" $node $path 2>&1`;
	my $code = $? >> 8;
	is($code, 0, 'the step selector runs under node');
	like($out, qr/^ok/m, 'and picks only the steps in (old, new]');
	unlink $path;
}

done_testing();
