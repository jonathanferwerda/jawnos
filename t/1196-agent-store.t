#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/AgentStore.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm
# covers:    the durable main-DB store for coding/guide conversations and coding
#            runs: the four tables, the 200-turn cap and the 40-turn model
#            context, stable turn uuids, the one-way settings migration, the
#            registry rows, the run/step dual-write, and the settings fallback
#            when a table is missing.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);

require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return $body // '';
}

# Load every module before a local stub replaces its sub: a later `require` would
# recompile the definition over the stub.
subs::preload($_) for qw(
	agent_store_ready agent_store_available agent_store_turns agent_store_save_turns
	agent_store_registry agent_store_registry_note agent_store_registry_forget
	agent_store_run_save agent_store_run_load agent_store_migrate
	agent_store_transcript_dir agent_store_transcript_path agent_store_transcript_append
	agent_store_transcript_steps agent_store_transcript_count agent_store_transcript_truncate
	db_select db_insert db_update db_delete db_query
	setting_grabber setting_setter rightNow agent_host_for log_writer
	deletion_registration_many
	coding_step_view coding_reasoning_view
);

# ---- an in-memory stand-in for the database ---------------------------------
# Nothing here opens the live database; every row lives in these hashes for the
# length of the block.

package FakeResult;

sub new {
	my ($class, $rows) = @_;
	return bless { rows => $rows }, $class;
}

sub hashes { return [ map { { %{$_} } } @{ $_[0]->{'rows'} } ] }
sub hash   { return $_[0]->{'rows'}->[0] }

package main;

my (%TABLES, %SETTINGS);
my $uuid_seq = 0;
my $INSERTS = 0;
my $clock = 1000;
my @LOGS;
my @TOMBSTONES;

sub fake_match {
	my ($row, $params) = @_;
	for my $key ( sort keys %{ $params || {} } ) {
		my $want = $params->{$key};
		if (defined $want) {
			return 0 unless defined $row->{$key} && "$row->{$key}" eq "$want";
		}
		else {
			return 0 if defined $row->{$key};
		}
	}
	return 1;
}

sub fake_rows {
	my ($table, $params) = @_;
	my @out = grep { fake_match($_, $params) } @{ $TABLES{$table} || [] };
	return FakeResult->new(\@out);
}

{
	no warnings 'redefine';
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		return fake_rows($table, $params);
	};
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		my %row = %{ $data || {} };
		$row{'uuid'} = 'uuid' . (++$uuid_seq) unless defined $row{'uuid'} && length $row{'uuid'};
		$row{'ost'} = $clock unless defined $row{'ost'};
		$row{'server_time'} = $clock unless defined $row{'server_time'};
		push @{ $TABLES{$table} ||= [] }, \%row;
		$INSERTS++;
		return 1;
	};
	local *subs::db_update = sub {
		my ($table, $data, $params) = @_;
		my $changed = 0;
		for my $row ( @{ $TABLES{$table} || [] } ) {
			next unless fake_match($row, $params);
			$row->{$_} = $data->{$_} for sort keys %{ $data || {} };
			$changed++;
		}
		return $changed;
	};
	local *subs::db_delete = sub {
		my ($table, $params) = @_;
		my $before = scalar @{ $TABLES{$table} || [] };
		$TABLES{$table} = [ grep { !fake_match($_, $params) } @{ $TABLES{$table} || [] } ];
		return $before - scalar @{ $TABLES{$table} };
	};
	local *subs::db_query = sub {
		my ($sql) = @_;
		if ($sql =~ /pragma table_info\(agent_run\)/i) {
			return FakeResult->new([ { name => 'id' }, { name => 'uuid' } ]);
		}
		return FakeResult->new([]);
	};

	local *subs::setting_grabber = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		return $SETTINGS{$key};
	};
	local *subs::setting_setter = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		$SETTINGS{$key} = $settings->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return ++$clock };
	local *subs::agent_host_for = sub { return 'peerbox' };
	local *subs::log_writer = sub { push @LOGS, $_[0]; return 1 };
	local *subs::deletion_registration_many = sub {
		my ($rows) = @_;
		push @TOMBSTONES, map { { %{$_} } } @{ $rows || [] };
		return scalar @{ $rows || [] };
	};

	# A clean slate, then the old settings as a machine would still have them.
	$TABLES{$_} = [] for qw(agent_conversation agent_turn agent_run agent_step);
	$TABLES{'settings'} = [
		{ app => '__president', setting => 'coding_conversation_ide' },
		{ app => '__president', setting => 'guide_conversation_assistant' },
	];
	$SETTINGS{"__president\0agent_conversations\0"} = encode_json([
		{ kind => 'coding', name => 'ide', title => 'Fix the parser', preview => 'fix it', turns => 3, updated => 100, created => 10 },
		{ kind => 'guide', name => 'assistant', title => 'House helper', preview => 'hello', turns => 2, updated => 200, created => 20 },
	]);
	my @coding_turns = (
		{ role => 'user', content => 'one', created_at => 3001 },
		{ role => 'assistant', content => 'two', created_at => 3002 },
		{ role => 'user', content => 'three', created_at => 3003 },
	);
	my @guide_turns = (
		{ role => 'user', content => 'hello', created_at => 3101 },
		{ role => 'assistant', content => 'hi', created_at => 3102, warranty => 9_999_999_999_999 },
	);
	$SETTINGS{"__president\0coding_conversation_ide\0"} = encode_json(\@coding_turns);
	$SETTINGS{"__president\0guide_conversation_assistant\0"} = encode_json(\@guide_turns);

	local $subs::agent_store_ready;
	local $subs::agent_store_available;
	local $subs::agent_store_columns_checked;
	local %subs::agent_store_logged;

	# ---- migration --------------------------------------------------------
	ok(subs::agent_store_ready(), 'the store migrates on first use');
	is($SETTINGS{"__president\0agent_store_migrated\0"}, 1, 'the one-way migration marker is set');
	is(scalar @{ $TABLES{'agent_conversation'} }, 2, 'both conversation settings became registry rows');
	is(scalar @{ $TABLES{'agent_turn'} }, 5, 'every old turn became an agent_turn row');

	my @coding = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'ide' } @{ $TABLES{'agent_turn'} };
	is(scalar @coding, 3, 'the coding conversation kept its three turns');
	is($coding[0]{'content'}, 'one', 'the turns are stored in order');
	is($coding[0]{'conversation_uuid'}, ($TABLES{'agent_conversation'}[0]{'uuid'} // $coding[0]{'conversation_uuid'}),
		'a turn points at its conversation uuid');

	my $turns = subs::agent_store_turns('coding', 'ide');
	is_deeply([ map { $_->{'content'} } @{$turns} ], [ 'one', 'two', 'three' ],
		'agent_store_turns reads the ordered transcript');

	my $registry = subs::agent_store_registry();
	is(scalar @{$registry}, 2, 'the registry lists both conversations');
	my ($ide) = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'ide' } @{$registry};
	is($ide->{'title'}, 'Fix the parser', 'the old registry title is carried over');
	is($ide->{'host'}, 'peerbox', 'a coding row records its host');
	is($ide->{'turns'}, 3, 'the turn count is the stored turns');
	ok(length $ide->{'uuid'}, 'a registry row carries its uuid for host-list tombstone matching');
	my ($guide) = grep { $_->{'kind'} eq 'guide' && $_->{'name'} eq 'assistant' } @{$registry};
	is($guide->{'host'}, '', 'a guide row has no host');

	# ---- the 200-turn cap and stable uuids --------------------------------
	my @many = map {
		{ role => ($_ % 2 ? 'assistant' : 'user'), content => "save $_", created_at => 2000 + $_ }
	} 1 .. 250;
	ok(subs::agent_store_save_turns('coding', 'big', \@many), 'a 250-turn save succeeds');
	my @big = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'big' } @{ $TABLES{'agent_turn'} };
	is(scalar @big, 200, 'the store keeps only the newest 200 turns');
	my @sorted = sort { $a->{'created_at'} <=> $b->{'created_at'} } @big;
	is($sorted[0]{'content'}, 'save 51', 'the oldest 50 turns are dropped');
	my ($big_row) = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'big' } @{ $TABLES{'agent_conversation'} };
	is($big_row->{'turns'}, 200, 'the conversation row counts 200');
	is($big_row->{'host'}, 'peerbox', 'the coding host is recorded on save');
	my %before = map { $_->{'uuid'} => 1 } @big;
	is(scalar keys %before, 200, 'every turn has its own uuid');
	my $capped = subs::agent_store_registry_note('coding', 'big', \@many, 'Big');
	is($capped->{'turns'}, 200, 'a registry note counts at most 200 turns too');

	subs::agent_store_save_turns('coding', 'big', \@many);
	my @again = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'big' } @{ $TABLES{'agent_turn'} };
	is(scalar @again, 200, 'a retried save replaces rather than duplicates');
	my %after = map { $_->{'uuid'} => 1 } @again;
	is_deeply([ sort keys %before ], [ sort keys %after ], 'turn uuids are stable across a retry');

	# A rewrite that drops turns (the cap, a compaction) tombstones the removed
	# rows so a peer cannot hand them back.
	@TOMBSTONES = ();
	subs::agent_store_save_turns('coding', 'big', [ { role => 'user', content => 'save 250', created_at => 2250 } ]);
	ok(scalar(grep { ($_->{'table'} // '') eq 'agent_turn' && ($_->{'scope'} // '') eq 'single' } @TOMBSTONES),
		'a turn rewrite tombstones the turns it dropped');
	is(scalar(grep { ($_->{'table'} // '') eq 'agent_turn' && $before{ $_->{'uuid'} // '' } } @TOMBSTONES), 200,
		'one tombstone for each of the 200 dropped turn uuids');

	subs::agent_store_save_turns('guide', 'helper', [ { role => 'user', content => 'hi' } ]);
	my ($guide_row) = grep { $_->{'kind'} eq 'guide' && $_->{'name'} eq 'helper' } @{ $TABLES{'agent_conversation'} };
	is($guide_row->{'host'}, '', 'a guide save stores an empty host');

	# ---- registry note and forget ----------------------------------------
	my @thread = (
		{ role => 'user', content => 'name this thread please' },
		{ role => 'assistant', content => 'ok' },
	);
	my $noted = subs::agent_store_registry_note('coding', 'noted', \@thread, 'A Chosen Title');
	is($noted->{'title'}, 'A Chosen Title', 'the caller names the thread');
	is($noted->{'turns'}, 2, 'the note carries the turn count');
	is($noted->{'preview'}, 'name this thread please', 'the preview is the person\'s last words');
	my ($noted_row) = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'noted' } @{ $TABLES{'agent_conversation'} };
	my @noted_turn_uuids = map { $_->{'uuid'} } grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'noted' } @{ $TABLES{'agent_turn'} };
	@TOMBSTONES = ();
	ok(subs::agent_store_registry_forget('coding', 'noted'), 'forget removes the conversation');
	ok(!scalar(grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'noted' } @{ $TABLES{'agent_conversation'} }),
		'the conversation row is gone');
	ok(!scalar(grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'noted' } @{ $TABLES{'agent_turn'} }),
		'and so are its turns');
	my @gone = sort map { ($_->{'table'} // '') . ':' . ($_->{'uuid'} // '') } @TOMBSTONES;
	my @want = sort ('agent_conversation:' . ($noted_row->{'uuid'} // ''), map { 'agent_turn:' . $_ } @noted_turn_uuids);
	is_deeply(\@gone, \@want, 'forget tombstones the conversation row and its turns so a peer cannot hand them back');
	is(scalar(grep { ($_->{'scope'} // '') eq 'single' && ($_->{'app'} // '') eq '__president' } @TOMBSTONES), scalar @TOMBSTONES,
		'every tombstone is a single-row record for the sync rail');

	# A re-created thread keeps the shared deterministic uuid, so every
	# machine's copy (and the gateway's row for a remote-hosted run) matches the
	# one tombstone.
	subs::agent_store_save_turns('coding', 'noted', [ { role => 'user', content => 'start again', created_at => 5000 } ]);
	my ($fresh_row) = grep { $_->{'kind'} eq 'coding' && $_->{'name'} eq 'noted' } @{ $TABLES{'agent_conversation'} };
	is($fresh_row->{'uuid'}, $noted_row->{'uuid'}, 'a re-created thread keeps the shared conversation uuid');

	# ---- run and step dual-write -----------------------------------------
	# Raw steps now live in a per-run JSONL transcript; the DB rows are digests.
	my $transcript_dir = tempdir(CLEANUP => 1);
	local $ENV{'JAWNOS_CODING_TRANSCRIPT_DIR'} = $transcript_dir;
	my $state = {
		run          => 77,
		conversation => 'runny',
		task         => 'do it',
		state        => 'finished',
		started      => 10,
		updated      => 20,
		finished     => 21,
		final        => 'done',
		error        => '',
		version      => '9.9.9',
		model        => 'fake-model',
		steps        => [
			{
				action      => { action => 'read', path => 'a' },
				observation => ('x' x 5000),
				reasoning   => ('y' x 5000),
				subagent    => { name => 'kid' },
			},
			{ action => { action => 'done', text => 'ok' }, observation => 'short' },
		],
	};
	ok(subs::agent_store_run_save(77, $state), 'a run snapshot is stored');
	my ($run) = grep { $_->{'id'} eq '77' } @{ $TABLES{'agent_run'} };
	is($run->{'state'}, 'finished', 'the summary state is stored');
	is($run->{'name'}, 'runny', 'the conversation is the run name');
	is($run->{'version'}, '9.9.9', 'the version is stored');
	my $durable = decode_json($run->{'state_json'});
	ok(!exists $durable->{'steps'}, 'the durable snapshot does not repeat the step list');
	is($durable->{'steps_len'}, 2, 'it carries the step count');
	is($durable->{'state'}, 'finished', 'and the summary fields');
	my @steps = grep { $_->{'run_id'} eq '77' } @{ $TABLES{'agent_step'} };
	is(scalar @steps, 2, 'one agent_step per step');
	is($steps[0]{'seq'}, 0, 'steps are numbered from zero');
	ok(length($steps[0]{'observation'}) <= 240, 'the DB observation is a slim digest');
	ok(length($steps[0]{'reasoning'}) <= 240, 'the DB reasoning is a slim digest');
	is(decode_json($steps[0]{'action_json'})->{'path'}, 'a', 'the action is stored as JSON');
	is(decode_json($steps[0]{'subagent_json'})->{'name'}, 'kid', 'the subagent is stored as JSON');
	is(subs::agent_store_transcript_count(77), 2, 'the raw steps are in the JSONL transcript');
	my $rebuilt = subs::agent_store_run_load(77);
	is(scalar @{ $rebuilt->{'steps'} || [] }, 2, 'a load rebuilds the steps from the transcript');
	is($rebuilt->{'steps'}[0]{'action'}{'path'}, 'a', 'and keeps each action');
	is(length($rebuilt->{'steps'}[0]{'observation'}), 5000, 'with the full uncapped observation');
	is(length($rebuilt->{'steps'}[0]{'reasoning'}), 5000, 'and the full uncapped reasoning');

	my $writes = $INSERTS;
	subs::agent_store_run_save(77, $state);
	is($INSERTS, $writes, 'an unchanged snapshot writes nothing (a live tick is not history)');

	$state->{'steps'} = [ $state->{'steps'}[0] ];
	subs::agent_store_run_save(77, $state);
	@steps = grep { $_->{'run_id'} eq '77' } @{ $TABLES{'agent_step'} };
	is(scalar @steps, 1, 'a second save replaces the step rows when the list shrank');
	my $loaded = subs::agent_store_run_load(77);
	is(scalar @{ $loaded->{'steps'} || [] }, 1, 'the compact load has the shrunken list');
	is($loaded->{'steps_len'}, 1, 'and its new count');

	# A state another surface only read (a stop or a steer while the worker runs)
	# carries steps_loaded. Saving it back updates the run row and writes no step
	# again: re-appending the list doubled a live run's transcript and rows.
	my $read_back = subs::agent_store_run_load(77);
	$read_back->{'steps_loaded'} = 1;
	$read_back->{'state'} = 'active';
	$read_back->{'updated'} = 30;
	my $rows_before = scalar grep { $_->{'run_id'} eq '77' } @{ $TABLES{'agent_step'} };
	my $lines_before = subs::agent_store_transcript_count(77);
	ok(subs::agent_store_run_save(77, $read_back), 'a loaded state saves');
	is(scalar(grep { $_->{'run_id'} eq '77' } @{ $TABLES{'agent_step'} }), $rows_before,
		'and writes no step row again');
	is(subs::agent_store_transcript_count(77), $lines_before,
		'and appends nothing to the transcript again');
	is((grep { $_->{'id'} eq '77' } @{ $TABLES{'agent_run'} })[0]{'state'}, 'active',
		'while the run row still updates');
	is_deeply(subs::agent_store_run_load(999), {}, 'an unknown run is empty');
	is(subs::agent_store_run_save('x', {}), 0, 'a non-numeric run id is refused');

	my $store = source('lib/JawnOS/Domain/AgentStore.pm');
	like($store, qr/sub _agent_store_run_signature\b/,
		'a durable signature names what is history and what is a live tick');
	my $save = sub_body($store, 'agent_store_run_save');
	like($save, qr/return 1 if \$memo->\{'sig'\} eq \$sig/,
		'an unchanged signature skips the write');
	like($save, qr/for \(my \$seq = \$from; \$seq < \$steps_n/,
		'only the steps the table does not hold are inserted');
	like($save, qr/agent_store_transcript_append\(\$id, \$seq, \$step\)/,
		'and each new step is appended whole to the transcript');
	like($save, qr/if \(!\$loaded && \$steps_n < \$from\)/,
		'a shrunken list is the one case that starts over, and a loaded list never deletes');
	like($save, qr/my \$loaded = \$state->\{'steps_loaded'\}/,
		'a state loaded back is history, not this process\'s appends');
	like($save, qr/select count\(\*\) as n from agent_step where run_id = \?/,
		'a fresh process starts from the rows already there');
	like($save, qr/_agent_store_run_state_json\(\$state, \$steps_n\)/,
		'a direct save compacts the state it stores');
	like($store, qr/sub _agent_store_run_state_json\b/,
		'the durable copy drops the step list and keeps the count');
	my $load = sub_body($store, 'agent_store_run_load');
	like($load, qr/agent_store_transcript_steps\(\$id\)/, 'a load rebuilds the steps from the transcript first');
	like($load, qr/db_select\('agent_step'/, 'and falls back to the agent_step rows');
	like($load, qr/steps_len/, 'using the count the snapshot kept');

	# ---- a missing table falls back, it does not die ---------------------
	{
		local $subs::agent_store_ready;
		local $subs::agent_store_available;
		local %subs::agent_store_logged;
		local *subs::db_select = sub {
			my ($table, $columns, $params) = @_;
			die "no such table: $table\n" if $table eq 'agent_conversation';
			return fake_rows($table, $params);
		};
		my $saved_marker = $SETTINGS{"__president\0agent_store_migrated\0"};
		$SETTINGS{"__president\0agent_store_migrated\0"} = undef;
		@LOGS = ();
		ok(!subs::agent_store_available(), 'a missing table reports unavailable');
		ok(!subs::agent_store_ready(), 'ready refuses to migrate without the table');
		ok(!subs::agent_store_save_turns('coding', 'fallback', [ { role => 'user', content => 'x' } ]),
			'a save falls back to the caller when the table is missing');
		ok(scalar @LOGS, 'and says why in one log line');
		$SETTINGS{"__president\0agent_store_migrated\0"} = $saved_marker;
	}
}

# ---- the source carries the tables, the map and the wiring ------------------
{
	my $schema = source('database/schema.sql');
	like($schema, qr/CREATE TABLE IF NOT EXISTS agent_conversation \(/,
		'schema.sql carries agent_conversation');
	like($schema, qr/CREATE TABLE IF NOT EXISTS agent_turn \(/,
		'schema.sql carries agent_turn');
	like($schema, qr/CREATE TABLE IF NOT EXISTS agent_run \(/,
		'schema.sql carries agent_run');
	like($schema, qr/CREATE TABLE IF NOT EXISTS agent_step \(/,
		'schema.sql carries agent_step');
	like($schema, qr/idx1_agent_conversation ON agent_conversation \(kind, name\)/i,
		'the conversation index is unique on kind and name');
	like($schema, qr/idx1_agent_turn ON agent_turn \(kind, name, created_at\)/i,
		'the turn index orders a conversation by time');
	like($schema, qr/idx1_agent_step ON agent_step \(run_id, seq\)/i,
		'the step index orders a run');

	my $migrations = source('lib/JawnOS/Domain/Migrations.pm');
	like($migrations, qr/create table if not exists agent_conversation/,
		'the migration list creates agent_conversation');
	like($migrations, qr/create table if not exists agent_turn/,
		'the migration list creates agent_turn');
	like($migrations, qr/create table if not exists agent_run/,
		'the migration list creates agent_run');
	like($migrations, qr/create table if not exists agent_step/,
		'the migration list creates agent_step');
	like($migrations, qr/create unique index if not exists idx1_agent_conversation/,
		'the migration list creates the conversation index');

	my $loader = source('lib/JawnOS/Domain/Loader.pm');
	like($loader, qr/JawnOS::Domain::AgentStore' for qw\([^)]*\bagent_store_run_save\b/,
		'the loader maps the store');
	ok(subs::provides('agent_store_turns'), 'the loader provides agent_store_turns');
	ok(subs::provides('_agent_store_turns_write'), 'the loader provides the private helpers too');

	my $part29 = source('lib/JawnOS/Manager/Part29.pm');
	my $cload = sub_body($part29, 'coding_conversation_load');
	like($cload, qr/agent_store_turns\('coding'/, 'the coding load reads the store first');
	like($cload, qr/setting_grabber/, 'and keeps the setting fallback');
	my $csave = sub_body($part29, 'coding_conversation_save');
	like($csave, qr/agent_store_save_turns\('coding'/, 'the coding save writes the store');
	like($csave, qr/scalar\(\@\{\$rows\}\) - 200/, 'the settings fallback caps at 200, not 20');
	my $gload = sub_body($part29, 'guide_conversation_load');
	like($gload, qr/agent_store_turns\('guide'/, 'the guide load reads the store first');
	my $gsave = sub_body($part29, 'guide_conversation_save');
	like($gsave, qr/agent_store_save_turns\('guide'/, 'the guide save writes the store');
	like($gsave, qr/scalar\(\@\{\$rows\}\) - 200/, 'the guide fallback caps at 200, not 40');
	like(sub_body($part29, 'agent_registry'), qr/agent_store_registry\(\)/,
		'the registry reads the store');
	my $note = sub_body($part29, 'agent_registry_note');
	like($note, qr/agent_store_registry_note/, 'the note writes the store');
	like($note, qr/agent_title\(\$kind, \$first\)/, 'the naming model call stays in Part29');
	like(sub_body($part29, 'agent_registry_forget'), qr/agent_store_registry_forget/,
		'forget deletes the store row');
	unlike($part29, qr/- 20 if/, 'the 20-turn truncation is gone');
	unlike($part29, qr/- 40 if/, 'the 40-turn truncation is gone');

	my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
	like(sub_body($coding, 'coding_run_state_save'),
		qr/encode_json\(\$durable\)/,
		'the live snapshot is the slim durable copy (no step list)');
	unlike(sub_body($coding, 'coding_run_state_save'),
		qr/my \$json = encode_json\(\$state\)/,
		'and not the whole state with every step');
	like(sub_body($coding, 'coding_run_state_save'),
		qr/db_delete\('settings'/,
		'a terminal run deletes its live snapshot instead of stranding it');
	like(sub_body($coding, 'coding_run_state_save'),
		qr/agent_store_run_save\(\$id, \$state, encode_json\(\$durable\)\)/,
		'and the durable write gets the compact copy, not a second full encode');
	like(sub_body($coding, 'coding_run_state_load'), qr/agent_store_run_load\(\$id\)/,
		'a missing snapshot falls back to the store');
	like(sub_body($coding, 'coding_thread_lines'), qr/\$count > 40 \? \$count - 40/,
		'the window fallback keeps the newest 40 remembered turns');
	like(sub_body($coding, 'coding_run_job'), qr/agent_store_window_load\(\$conversation\)/,
		'and a run reads the window the previous pass carried');
}

# ---- a live run table that predates the uuid column ------------------------
{
	no warnings 'redefine';
	local $subs::agent_store_columns_checked;
	my @sql;
	local *subs::db_query = sub {
		my ($sql) = @_;
		push @sql, $sql;
		return FakeResult->new([ { name => 'id' } ]) if $sql =~ /pragma table_info\(agent_run\)/i;
		return FakeResult->new([]);
	};
	ok(subs::_agent_store_ensure_columns(), 'the column check runs');
	like(join("\n", @sql), qr/alter table agent_run add column uuid/i, 'and adds the missing run uuid');
}
{
	like(source('lib/JawnOS/Domain/AgentStore.pm'), qr/alter table agent_run add column uuid/,
		'the store migrates an old run table');
	like(source('database/schema.sql'), qr/CREATE TABLE IF NOT EXISTS agent_run \(\s*uuid/s,
		'a new run table starts with uuid');
}
{
	my $store = source('lib/JawnOS/Domain/AgentStore.pm');
	my $turns = sub_body($store, 'agent_store_turns');
	like($turns, qr/db_select\('agent_run'/, 'old coding turns are paired with their run rows');
	like($turns, qr/\$t->\{'run_id'\} = \$id/, 'so each past ask and answer can replay its steps');
	my $load = sub_body($store, 'agent_store_run_load');
	like($load, qr/\$one\{'ms'\} = \$step->\{'ms'\}/,
		'and a rebuilt step keeps the elapsed time the panel shows');
}


done_testing();
