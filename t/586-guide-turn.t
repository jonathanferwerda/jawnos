# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js database/schema.sql qa/db.checks.json
# covers:    The Guide's turn ledger replaces the write-only guide_feedback
#           setting. One row is written per ask/act turn on success and on error,
#           with the question, answer or error, topic/window, model, fallback,
#           path and latency. A thumbs verdict (and a later outcome) names the
#           row's uuid. Action args are stored with credential-shaped values and
#           page/lookup payloads redacted, and an executor's result uuid is kept.
#           Recent reads filter by topic/verdict/keywords, prune honours
#           guide_ledger_days, and the old feedback ring migrates once into
#           surface='legacy' rows. Feedback without a turn still inserts a legacy
#           row so an old client keeps working.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

# The domain layer is lazy: load the real definitions before anything stubs or
# calls them. The controller is a package Manager file like t/111's subject.
subs::preload($_) for qw(
	guide_turn_open guide_turn_verdict guide_turn_outcome
	guide_turn_recent guide_turn_prune guide_turn_migrate update_database
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The sandbox database is a snapshot, so force one schema pass: this both
# proves the new commands are idempotent and guarantees guide_turn exists.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-turn-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::setting_deleter({ app => '__president', setting => 'guide_ledger_migrated' });
subs::setting_deleter({ app => '__president', setting => 'guide_feedback' });
subs::setting_deleter({ app => '__president', setting => 'guide_ledger_days' });

# A landed turn announces its rows to the peers (forked, throttled). Stub the
# fork for this file so no turn dials the house from the sandbox; the counter
# pins the throttle below.
my $ANNOUNCE_FORKS = 0;
{
	no warnings 'redefine';
	*subs::subprocessor = sub { $ANNOUNCE_FORKS++; return 1 };
}
subs::cache_set({ app => '__president', context => 'guide_rows_announce', subcontext => 'pending' }, 0);

sub all_turns { return subs::db_query('select * from guide_turn')->hashes }
sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}
sub turns_where {
	my ($where) = @_;
	return subs::db_select('guide_turn', undef, $where)->hashes;
}

# --------------------------------------------------------------- the announce
{
	my $before = $ANNOUNCE_FORKS;
	subs::guide_turn_open({
		surface => 'act', conversation => 'announce-test',
		question => 'first?', answer => 'one',
	});
	is($ANNOUNCE_FORKS, $before + 1, 'a landed guide turn announces its rows to the peers');
	subs::guide_turn_open({
		surface => 'act', conversation => 'announce-test',
		question => 'second?', answer => 'two',
	});
	is($ANNOUNCE_FORKS, $before + 1, '...once per throttle window, however many turns land');
	subs::db_query('delete from guide_turn where conversation = ?', 'announce-test');
}

# --------------------------------------------------------------- the shape
my $schema = read_file(root() . '/database/schema.sql');
like($schema, qr/CREATE TABLE IF NOT EXISTS guide_turn/, 'schema.sql declares the turn ledger');
like($schema, qr/action_result_uuid/, 'the ledger carries an action result uuid');
like($schema, qr/\brescue\s+VARCHAR\(25\)/i, 'schema.sql declares the rescue column');
for my $index (qw(idx1_guide_turn idx2_guide_turn idx3_guide_turn idx4_guide_turn idx5_guide_turn)) {
	like($schema, qr/\Q$index\E/, "schema.sql creates $index");
}
my $checks_text = read_file(root() . '/qa/db.checks.json');
my $checks = decode_json $checks_text;
ok((grep { $_ eq 'guide_turn' } @{ $checks->{'synced'} || [] }),
	'qa/db.checks.json syncs guide_turn');
my $migrations = read_file(root() . '/lib/JawnOS/Domain/Migrations.pm');
like($migrations, qr/CREATE TABLE IF NOT EXISTS guide_turn/i,
	'Migrations.pm creates the table idempotently');
like($migrations, qr/alter\s+table\s+guide_turn\s+add\s+column\s+rescue/i,
	'Migrations.pm adds the rescue column to an older ledger');
like($migrations, qr/guide_turn_migrate/, 'Migrations.pm runs the one-time ring move');
my $loader = read_file(root() . '/lib/JawnOS/Domain/Loader.pm');
like($loader, qr/JawnOS::Domain::Guide' for qw\([^)]*\bguide_turn_open\b/,
	'the ledger helpers are reachable through the domain loader');

# --------------------------------------------------------------- a turn
my $uuid = subs::guide_turn_open({
	surface => 'ask',
	path => 'model',
	device => 'computer',
	conversation => 'conv-1',
	topic => 'music',
	window_app => 'music',
	question => 'how do I play music?',
	answer => 'Open Music and press play.',
	model => 'qwen3:8b',
	fallback => 'gpt-4o',
	latency_ms => 1234,
});
ok($uuid && length $uuid, 'a completed turn returns its uuid');
my $row = turn_by_uuid($uuid);
ok($row, 'the turn is in the ledger');
is($row->{'surface'}, 'ask', 'the surface is ask');
is($row->{'path'}, 'model', 'the path is the model');
is($row->{'topic'}, 'music', 'the topic is kept');
is($row->{'window_app'}, 'music', 'the window app is kept');
is($row->{'conversation'}, 'conv-1', 'the conversation is kept');
is($row->{'question'}, 'how do I play music?', 'the question is kept');
is($row->{'answer'}, 'Open Music and press play.', 'the answer is kept');
is($row->{'model'}, 'qwen3:8b', 'the model is kept');
is($row->{'fallback'}, 'gpt-4o', 'the fallback is kept');
is($row->{'latency_ms'}, '1234', 'the latency is kept');
is($row->{'device'}, 'computer', 'the device is kept');
ok(length($row->{'ost'} // '') && length($row->{'server_time'} // ''),
	'db_insert stamps the sync columns');

# An error is a turn too: the answer is empty and the error carries the reason.
my $error_uuid = subs::guide_turn_open({
	surface => 'act',
	path => 'model',
	question => 'add milk',
	error => 'the model timed out',
	latency_ms => 42,
});
my $error_row = turn_by_uuid($error_uuid);
ok($error_row, 'a failed turn is recorded');
is($error_row->{'error'}, 'the model timed out', 'the error is kept');
ok(!defined $error_row->{'answer'} || $error_row->{'answer'} eq '',
	'a failed turn carries no answer');
is($error_row->{'latency_ms'}, '42', 'a failed turn still carries its latency');

# A prose turn the house replayed as the pending choice records why it did.
my $rescue_uuid = subs::guide_turn_open({
	surface => 'act', path => 'model',
	question => 'the one from yesterday', answer => '',
	rescue => 'choice',
});
is(turn_by_uuid($rescue_uuid)->{'rescue'}, 'choice',
	'a rescued turn keeps its rescue reason');
my $plain_uuid = subs::guide_turn_open({ surface => 'ask', question => 'plain', answer => 'x' });
ok(!defined turn_by_uuid($plain_uuid)->{'rescue'} || turn_by_uuid($plain_uuid)->{'rescue'} eq '',
	'a turn not rescued carries no reason');

# --------------------------------------------------------------- verdict/outcome
is(subs::guide_turn_verdict($uuid, 1), 1, 'a good verdict updates the turn');
$row = turn_by_uuid($uuid);
is($row->{'verdict'}, '1', 'the verdict is stored as 1');
ok(length($row->{'verdict_at'} // ''), 'the verdict time is stored');
is(subs::guide_turn_verdict($uuid, 0), 1, 'a bad verdict updates the same turn');
is(turn_by_uuid($uuid)->{'verdict'}, '0', 'the verdict is stored as 0');
is(subs::guide_turn_verdict('no-such-turn', 1), 0, 'an unknown uuid updates nothing');

is(subs::guide_turn_outcome($uuid, 'worked'), 1, 'an outcome updates the turn');
$row = turn_by_uuid($uuid);
is($row->{'outcome'}, 'worked', 'the outcome is stored');
ok(length($row->{'outcome_at'} // ''), 'the outcome time is stored');
is(subs::guide_turn_outcome($uuid, ''), 0, 'an empty outcome is refused');

# A terminal read reports its observation back through guide_turn_result, so an
# act turn written with an empty answer learns the words the person saw.
my $read_uuid = subs::guide_turn_open({
	surface => 'act', path => 'model', question => 'how many photos', answer => '',
});
is(subs::guide_turn_result($read_uuid, 1, '', '', 'ran', 'You have 12 photos.'), 1,
	'a read result can carry its answer');
is(turn_by_uuid($read_uuid)->{'answer'}, 'You have 12 photos.',
	'the observation is stored as the answer');
is(subs::guide_turn_result($read_uuid, 1, '', '', 'ran', ''), 1,
	'an empty answer still updates the outcome');
is(turn_by_uuid($read_uuid)->{'answer'}, 'You have 12 photos.',
	'the stored answer survives an empty report');

# --------------------------------------------------------------- acting turn
my $act_uuid = subs::guide_turn_open({
	surface => 'act',
	path => 'model',
	question => 'open music',
	answer => '',
	action => 'open_app',
	action_args => { app => 'music', token => 'sekret', query => 'jazz' },
	action_ok => 1,
	action_app => 'music',
	action_result_uuid => 'result-9',
});
my $act = turn_by_uuid($act_uuid);
is($act->{'action'}, 'open_app', 'the chosen verb is kept');
is($act->{'action_ok'}, '1', 'the executor result flag is kept');
is($act->{'action_app'}, 'music', 'the acted app is kept');
is($act->{'action_result_uuid'}, 'result-9', 'the executor result uuid is kept');
my $args = decode_json $act->{'action_args'};
is($args->{'app'}, 'music', 'a plain argument is kept');
is($args->{'query'}, 'jazz', 'a plain query is kept');
is($args->{'token'}, '[redacted]', 'a credential-shaped value is redacted');
unlike($act->{'action_args'}, qr/sekret/, 'the secret never reaches the ledger');

my $page_uuid = subs::guide_turn_open({
	surface => 'act',
	action => 'page',
	action_args => { field => 'password', value => 'hunter2' },
});
my $page = turn_by_uuid($page_uuid);
unlike($page->{'action_args'}, qr/hunter2/, 'a page fill keeps keys, never values');
my $page_args = decode_json $page->{'action_args'};
ok(exists $page_args->{'field'} && exists $page_args->{'value'},
	'the page argument keys are kept');

my $lookup_uuid = subs::guide_turn_open({
	surface => 'act',
	action => 'lookup',
	action_args => { query => 'private name', kind => 'person' },
});
my $lookup = turn_by_uuid($lookup_uuid);
unlike($lookup->{'action_args'}, qr/private name/, 'a lookup keeps keys, never values');

# --------------------------------------------------------------- recent
my $recent = subs::guide_turn_recent({ topic => 'music', limit => 5 });
ok(scalar @{$recent} >= 1, 'recent turns can be filtered by topic');
ok(!(grep { ($_->{'topic'} // '') ne 'music' } @{$recent}),
	'the topic filter excludes other turns');
is(scalar @{ subs::guide_turn_recent({ limit => 1 }) }, 1, 'the limit bounds the read');
is(scalar @{ subs::guide_turn_recent({ limit => 99999 }) } <= 200, 1,
	'the limit is capped');

# --------------------------------------------------------------- prune
subs::setting_setter({ app => '__president', setting => 'guide_ledger_days', value => '30' });
my $old_uuid = subs::guide_turn_open({
	surface => 'ask', question => 'old turn',
	timestamp => (subs::rightNow() - 40 * 86400000),
});
my $fresh_uuid = subs::guide_turn_open({
	surface => 'ask', question => 'fresh turn',
	timestamp => subs::rightNow(),
});
my $pruned = subs::guide_turn_prune();
ok($pruned >= 1, 'prune removes at least the old turn');
ok(!turn_by_uuid($old_uuid), 'a turn older than the cutoff is gone');
ok(turn_by_uuid($fresh_uuid), 'a turn inside the cutoff survives');

# Keep prune quiet for the controller checks below: nothing is old enough.
subs::setting_setter({ app => '__president', setting => 'guide_ledger_days', value => '36500' });

# --------------------------------------------------------------- migration
subs::db_query('delete from guide_turn');
subs::setting_deleter({ app => '__president', setting => 'guide_ledger_migrated' });
subs::setting_deleter({ app => '__president', setting => 'guide_feedback' });
subs::setting_setter({
	app => '__president',
	setting => 'guide_feedback',
	value => encode_json([
		{ ts => 1800000000000, topic => 'music', question => 'q1', answer => 'a1', good => 1, device => 'computer' },
		{ ts => 1800000001000, topic => 'mail',  question => 'q2', answer => 'a2', good => 0, device => 'phone' },
	]),
});
is(subs::guide_turn_migrate(), 2, 'both ring rows move into the ledger');
my $legacy = turns_where({ surface => 'legacy' });
is(scalar @{$legacy}, 2, 'the moved rows are legacy turns');
my %by_topic = map { ($_->{'topic'} // '') => $_ } @{$legacy};
is($by_topic{'music'}->{'verdict'}, '1', 'good becomes verdict 1');
is($by_topic{'mail'}->{'verdict'}, '0', 'bad becomes verdict 0');
is($by_topic{'mail'}->{'device'}, 'phone', 'the ring device is kept');
is($by_topic{'music'}->{'path'}, 'legacy', 'the moved turn names its legacy path');
ok(!defined subs::setting_grabber({ app => '__president', setting => 'guide_feedback' }),
	'the old ring is deleted');
ok(subs::setting_grabber({ app => '__president', setting => 'guide_ledger_migrated' }),
	'the migration is marked done');
is(subs::guide_turn_migrate(), 0, 'a second migration is a no-op');
is(scalar @{ turns_where({ surface => 'legacy' }) }, 2, 'and adds no rows');

# A machine with no ring is safe: nothing to move, still marked done.
subs::setting_deleter({ app => '__president', setting => 'guide_ledger_migrated' });
subs::setting_deleter({ app => '__president', setting => 'guide_feedback' });
is(subs::guide_turn_migrate(), 0, 'a machine with no ring migrates nothing');
ok(subs::setting_grabber({ app => '__president', setting => 'guide_ledger_migrated' }),
	'but records that it is done');

# --------------------------------------------------------------- feedback route
# The controller shape from t/111: param reads, render keeps the JSON reply.
{
	package GuideTurnTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

subs::db_query('delete from guide_turn');
my $legacy_c = GuideTurnTestController->new(param => {
	good => 1, question => 'legacy q', answer => 'legacy a', topic => 'legacy',
});
Manager::action_34799($legacy_c);
is($legacy_c->{'rendered'}->{'ok'}, 1, 'feedback without a turn still answers ok');
my $legacy_rows = turns_where({ surface => 'legacy' });
is(scalar @{$legacy_rows}, 1, 'feedback without a turn inserts one legacy row');
is($legacy_rows->[0]->{'question'}, 'legacy q', 'the legacy question is kept');
is($legacy_rows->[0]->{'verdict'}, '1', 'the legacy verdict is kept');

my $turn_uuid = subs::guide_turn_open({ surface => 'ask', question => 'turn q', answer => 'turn a' });
my $before = scalar @{ all_turns() };
my $turn_c = GuideTurnTestController->new(param => {
	good => 0, turn => $turn_uuid, question => 'turn q', answer => 'turn a',
});
Manager::action_34799($turn_c);
is($turn_c->{'rendered'}->{'ok'}, 1, 'feedback with a turn answers ok');
is($turn_c->{'rendered'}->{'turn'}, $turn_uuid, 'and echoes the turn');
is(scalar @{ all_turns() }, $before, 'feedback with a turn adds no row');
is(turn_by_uuid($turn_uuid)->{'verdict'}, '0', 'the turn carries the verdict');

# --------------------------------------------------------------- controller/client wiring
my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
like($controller, qr/surface => 'ask'/, 'the ask route writes an ask turn');
like($controller, qr/surface => 'act'/, 'the act route writes an act turn');
like($controller, qr/guide_turn_verdict\(\$turn/, 'feedback verdicts a turn by uuid');
like($controller, qr/turn => \$turn/, 'the answer carries the turn back');
my $js = read_file(root() . '/public/js/manager/help.js');
like($js, qr/function helpGuideAnswer\(text, turn, ephemeral\)/, 'the answer bar takes the turn');
like($js, qr/data-turn/, 'the bar carries data-turn');
like($js, qr/var turn = bar\.attr\('data-turn'\)/, 'the thumbs read the turn');
like($js, qr/turn: turn/, 'the thumbs post the turn');
my $part = read_file(root() . '/public/js/manager/help/02_converse_coding_wiring.js');
like($part, qr/helpGuideAnswer\(text, r && r\.turn\)/, 'the act reply threads its turn');
like($part, qr/helpGuideAnswer\(friendly, r && r\.turn, result\.ephemeral\)/, 'the acted reply threads its turn');

done_testing();
