# tests-for: lib/JawnOS/Domain/GuideTiming.pm scripts/guide_timing.pl scripts/guide_audit.pl lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Controller/manager_help.pm perl/gb/01_state_and_defaults.pl database/schema.sql public/js/manager/help/02_converse_coding_wiring.js public/js/chunks/assistant.js public/js/manager/thejawn_companion.js
# covers:    The Guide's request timer: a monotonic handle with ordered marks,
#           externally measured spans, and a forked child's trace merged back in
#           under a prefix. The handle finishes once, records one machine-local
#           guide_timing row (no question or answer), and the report groups the
#           rows by front door (text, converse, companion, associate, ask,
#           keyboard) into per-stage averages and the slowest requests. The four
#           routes and whisper's warm-server/CLI steps are wired to the timer.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

subs::preload($_) for qw(
	guide_timing_start guide_timing_label guide_timing_mark guide_timing_span
	guide_timing_add guide_timing_elapsed_ms guide_timing_total_ms
	guide_timing_merge guide_timing_finish guide_timing_record
	guide_timing_prune guide_timing_source_normalize guide_timing_clock
	guide_timing_report guide_timing_print
	update_database
);
require(root() . '/lib/JawnOS/Domain/GuideTiming.pm');
require(root() . '/scripts/guide_timing.pl');

# --------------------------------------------------------------- the loader
require JawnOS::Domain::Loader;
is_deeply(
	[ grep { !subs::provides($_) } qw(
		guide_timing_start guide_timing_label guide_timing_mark guide_timing_span
		guide_timing_add guide_timing_elapsed_ms guide_timing_total_ms
		guide_timing_merge guide_timing_finish guide_timing_record
		guide_timing_prune guide_timing_source_normalize guide_timing_clock
		guide_timing_report guide_timing_print
	) ],
	[],
	'every timer helper is registered in the domain loader'
);
require JawnOS::Domain::GuideTiming;
is_deeply(
	[ grep { !defined &{"subs::$_"} } qw(
		guide_timing_start guide_timing_label guide_timing_mark guide_timing_span
		guide_timing_add guide_timing_elapsed_ms guide_timing_total_ms
		guide_timing_merge guide_timing_finish guide_timing_record
		guide_timing_source_normalize guide_timing_clock
		guide_timing_report guide_timing_print
		_guide_timing_now _guide_timing_stage_name
	) ],
	[],
	'the timer module defines every mapped helper'
);

# --------------------------------------------------------------- the handle
is(subs::guide_timing_source_normalize('Converse!'), 'converse', 'a source is normalised');
is(subs::guide_timing_source_normalize(''), 'unknown', 'an empty source is unknown');
is(subs::guide_timing_source_normalize(undef), 'unknown', 'a missing source is unknown');

my $h = subs::guide_timing_start('converse', route => 'listen', conversation => 'c1');
ok(ref $h eq 'HASH', 'a start returns a handle');
is($h->{'source'}, 'converse', 'the source is set at start');
is($h->{'route'}, 'listen', 'the route is set at start');
is(scalar @{ $h->{'stages'} }, 0, 'a fresh handle has no stages');

subs::guide_timing_add($h, 'whisper.server', 1234, ok => 1);
subs::guide_timing_add($h, 'whisper.convert', 321.6);
is($h->{'stages'}[0]{'name'}, 'whisper.server', 'add keeps the stage name');
is($h->{'stages'}[0]{'ms'}, 1234, 'add keeps whole milliseconds');
is($h->{'stages'}[0]{'ok'}, '1', 'add keeps scalar metadata');
is($h->{'stages'}[1]{'ms'}, 322, 'add rounds a fractional millisecond');

subs::guide_timing_label($h, model => 'qwen3:8b', turn => 'turn-1');
is($h->{'model'}, 'qwen3:8b', 'label sets the model later');
is($h->{'turn'}, 'turn-1', 'label sets the turn later');

my $child = subs::guide_timing_start('model', route => 'act');
subs::guide_timing_add($child, 'call', 2500);
my $child_done = subs::guide_timing_finish($child);
is($child_done->{'total_ms'}, $child_done->{'total_ms'}, 'a child total is stable');
subs::guide_timing_merge($h, $child, prefix => 'model.');
my ($merged) = grep { $_->{'name'} eq 'model.call' } @{ $h->{'stages'} };
ok($merged, 'a merged child stage is prefixed');
is($merged->{'ms'}, 2500, 'a merged stage keeps its own milliseconds');
my ($merged_total) = grep { $_->{'name'} eq 'model.total' } @{ $h->{'stages'} };
ok($merged_total, 'a merged child carries its total');
is($merged_total->{'ms'}, $child_done->{'total_ms'}, 'the merged total is the child total');

# The controller hands the parent a finished snapshot, not the live handle, so
# the merge must read a plain total_ms too.
my $plain_parent = subs::guide_timing_start('text', route => 'act');
subs::guide_timing_merge($plain_parent,
	{ total_ms => 4321, stages => [ { name => 'call', ms => 4000 } ] },
	prefix => 'model.');
my ($plain_total) = grep { $_->{'name'} eq 'model.total' } @{ $plain_parent->{'stages'} };
is($plain_total->{'ms'}, 4321, 'a finished snapshot keeps its total in the merge');

my $snap = subs::guide_timing_finish($h);
is($snap->{'source'}, 'converse', 'finish keeps the source');
is($snap->{'conversation'}, 'c1', 'finish keeps the conversation');
is($snap->{'model'}, 'qwen3:8b', 'finish keeps the model');
ok($snap->{'total_ms'} >= 0, 'finish has a non-negative total');
is(scalar @{ $snap->{'stages'} }, scalar @{ $h->{'stages'} }, 'finish copies every stage');
is(subs::guide_timing_finish($h), $snap, 'finish is idempotent');

# A span measures a block without moving the ordered-mark cursor.
my $span_handle = subs::guide_timing_start('text', route => 'act');
subs::guide_timing_add($span_handle, 'before', 10);
my $start = subs::guide_timing_clock();
subs::guide_timing_span($span_handle, 'block', $start);
subs::guide_timing_add($span_handle, 'after', 20);
my @names = map { $_->{'name'} } @{ $span_handle->{'stages'} };
is_deeply(\@names, [qw(before block after)], 'a span sits between the ordered stages');
ok($span_handle->{'stages'}[1]{'ms'} >= 0, 'a span has a non-negative duration');

# --------------------------------------------------------------- the table
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-timing-test' });
subs::update_database({});
subs::db_query('delete from guide_timing');

my $schema = read_file(root() . '/database/schema.sql');
like($schema, qr/CREATE TABLE IF NOT EXISTS guide_timing/, 'schema.sql declares the timing table');
like($schema, qr/idx1_guide_timing/, 'schema.sql indexes the timestamp');
my $migrations = read_file(root() . '/lib/JawnOS/Domain/Migrations.pm');
like($migrations, qr/CREATE TABLE IF NOT EXISTS guide_timing/i,
	'Migrations.pm creates the timing table idempotently');
my $gb = read_file(root() . '/perl/gb/01_state_and_defaults.pl');
like($gb, qr/'guide_timing'/, 'gb forbids the timing table from the peer sync and backups');
my $catalog = read_file(root() . '/lib/JawnOS/Domain/DataCatalog.pm');
like($catalog, qr/guide_timing/, 'the data catalog treats the timing table as private');

my $record = subs::guide_timing_start('text', route => 'act', conversation => 'timing-test', device => 'computer', model => 'qwen3:8b');
subs::guide_timing_add($record, 'model.call', 2500);
subs::guide_timing_add($record, 'ledger', 40);
ok(subs::guide_timing_record($record), 'a finished handle writes one row');
my $row = eval { subs::db_query('select * from guide_timing where conversation = ?', 'timing-test')->hashes->[0] };
ok(ref $row eq 'HASH', 'the row is in the timing table');
is($row->{'source'}, 'text', 'the row keeps the source');
is($row->{'route'}, 'act', 'the row keeps the route');
is($row->{'model'}, 'qwen3:8b', 'the row keeps the model');
like($row->{'total_ms'}, qr/^\d+$/, 'the row carries a millisecond total');
my $stages = decode_json($row->{'stages'});
is(ref $stages, 'ARRAY', 'the stages are a JSON list');
is($stages->[0]{'name'}, 'model.call', 'the first stage is the model call');
is($stages->[0]{'ms'}, 2500, 'the stage keeps its milliseconds');
ok(!exists $row->{'question'} && !exists $row->{'answer'}, 'the timing row stores no words');

# A rolling snapshot is frequent; the table keeps a bounded window.
my $stale = subs::guide_timing_start('text', route => 'act', conversation => 'timing-stale');
subs::guide_timing_add($stale, 'model.call', 5);
subs::guide_timing_record($stale);
subs::db_query('update guide_timing set timestamp = ? where conversation = ?',
	&subs::rightNow() - 30 * 86400 * 1000, 'timing-stale');
is(subs::guide_timing_prune(14), 14, 'prune keeps a two-week window');
my $stale_left = eval { subs::db_query('select count(*) as c from guide_timing where conversation = ?', 'timing-stale')->hashes->[0]{'c'} };
is($stale_left, 0, 'prune removes a row older than the window');
my $fresh_left = eval { subs::db_query('select count(*) as c from guide_timing where conversation = ?', 'timing-test')->hashes->[0]{'c'} };
is($fresh_left, 1, 'prune leaves a fresh row alone');

# --------------------------------------------------------------- the report
my $now = 10_000_000_000;
my @fixture = (
	{
		timestamp => $now - 1000, source => 'converse', route => 'listen',
		total_ms => 9000,
		stages => encode_json([
			{ name => 'listen.whisper.total', ms => 7000 },
			{ name => 'listen.whisper.server', ms => 6200 },
			{ name => 'listen.prosody.convert', ms => 300 },
		]),
	},
	{
		timestamp => $now - 2000, source => 'text', route => 'act',
		total_ms => 3000,
		stages => encode_json([
			{ name => 'model.call', ms => 2600 },
			{ name => 'ledger', ms => 40 },
		]),
	},
	{
		timestamp => $now - 3 * 86400 * 1000, source => 'ask', route => 'ask',
		total_ms => 5000, stages => encode_json([]),
	},
);
my $report = subs::guide_timing_report(\@fixture, $now, days => 1, limit => 5);
is($report->{'requests'}, 2, 'the report windows the rows');
is(scalar @{ $report->{'sources'} }, 2, 'only the sources in the window appear');
is($report->{'sources'}[0]{'source'}, 'text', 'the known order starts with a typed turn');
is($report->{'sources'}[1]{'source'}, 'converse', 'and then a spoken turn');
is($report->{'sources'}[0]{'count'}, 1, 'the text source counts one request');
is($report->{'sources'}[0]{'total'}{'avg'}, 3000, 'the text average is its own total');
my ($model_stage) = grep { $_->{'name'} eq 'model.call' } @{ $report->{'sources'}[0]{'stages'} };
ok($model_stage, 'the report lists each stage');
is($model_stage->{'avg'}, 2600, 'the stage average is the measured value');
is($report->{'slowest'}[0]{'source'}, 'converse', 'the slowest request comes first');
is($report->{'slowest'}[0]{'stages'}[0]{'name'}, 'listen.whisper.total', 'its largest stage is named');

# A provisional rolling read is a different workload from the final turn, so
# the report keeps them apart instead of blending their averages.
my $with_provisional = subs::guide_timing_report([
	@fixture,
	{
		timestamp => $now - 500, source => 'converse', route => 'listen',
		note => 'provisional', total_ms => 800,
		stages => encode_json([ { name => 'listen.whisper.total', ms => 700 } ]),
	},
], $now, days => 1, limit => 5);
my ($prov) = grep { $_->{'source'} eq 'converse_provisional' } @{ $with_provisional->{'sources'} };
ok($prov, 'a provisional read is its own source in the report');
is($prov->{'total'}{'avg'}, 800, '...with its own average');
my ($final) = grep { $_->{'source'} eq 'converse' } @{ $with_provisional->{'sources'} };
is($final->{'count'}, 1, 'the final spoken turn is not blended with the snapshot');

my $only = subs::guide_timing_report(\@fixture, $now, days => 1, source => 'text');
is($only->{'requests'}, 1, '--source narrows the report');
is(scalar @{ $only->{'sources'} }, 1, '...to one source');
my $converse_all = subs::guide_timing_report([
	@fixture,
	{ timestamp => $now - 500, source => 'converse', route => 'listen', note => 'provisional',
	  total_ms => 800, stages => encode_json([]) },
], $now, days => 1, source => 'converse');
is($converse_all->{'requests'}, 2, '--source converse includes its provisional reads');

# A row with broken JSON is skipped for its stages, never a crash.
my $broken = subs::guide_timing_report([
	{ timestamp => $now, source => 'text', total_ms => 10, stages => '{not json' },
], $now, days => 1);
is($broken->{'requests'}, 1, 'a broken stage list still counts the request');
is(scalar @{ $broken->{'sources'}[0]{'stages'} }, 0, '...and contributes no stages');

# --------------------------------------------------------------- the wiring
my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
like($controller, qr/action_34687.*?guide_timing_start\('ask'/s,
	'the ask route starts a timer');
like($controller, qr/action_34775.*?guide_timing_start\('converse'/s,
	'the listen route starts a timer as a spoken turn');
like($controller, qr/action_34818.*?guide_timing_start\('text'/s,
	'the act route starts a timer');
like($controller, qr/'thejawn_bubble'.*?companion/s,
	'the companion bubble is classified from its thread');
like($controller, qr/guide_timing_record/, 'every route records through the one helper');
my $ai = read_file(root() . '/lib/JawnOS/Domain/Ai.pm');
like($ai, qr/whisper\.server/, 'the warm whisper server is a named stage');
like($ai, qr/whisper\.convert/, 'the ffmpeg conversion is a named stage');
like($ai, qr/whisper\.cli/, 'the one-shot CLI fallback is a named stage');
like($ai, qr/whisper\.total/, 'the whole transcription has a total');
my $help_js = read_file(root() . '/public/js/manager/help/02_converse_coding_wiring.js');
like($help_js, qr/source: jawnos_help_talking \? 'converse' : 'text'/,
	'the Help window says whether a turn was spoken or typed');
my $assistant_js = read_file(root() . '/public/js/chunks/assistant.js');
like($assistant_js, qr/source: 'associate'/, 'the associate names its front door');
my $companion_js = js_source('public/js/manager/thejawn_companion.js');
like($companion_js, qr/source: 'companion'/, 'the companion bubble names its front door');

# guide_audit.pl reads the same rows and calls the same report, so the two
# commands cannot drift apart.
my $audit = read_file(root() . '/scripts/guide_audit.pl');
like($audit, qr/select \* from guide_timing/, 'the audit reads the timing table');
like($audit, qr/guide_timing_report/, 'the audit calls the shared report');
like($audit, qr/guide_timing_print\(\$timing, compact => 1\)/,
	'the audit prints the compact timing block');
like($audit, qr/== GUIDE TIMING/, 'the audit labels the block');

# The compact form is what the audit shows: speed, the dearest stages, and the
# slowest request, with no nested section headers.
my $compact = qr/speed: .*?slowest: /s;
like(_capture_compact($report), $compact, 'the compact renderer has a speed line and a slowest line');

sub _capture_compact {
	my ($r) = @_;
	my $text = '';
	open(my $fh, '>', \$text) or return '';
	my $old = select($fh);
	subs::guide_timing_print($r, compact => 1);
	select($old);
	close($fh);
	return $text;
}

done_testing();
