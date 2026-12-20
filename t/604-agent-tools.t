# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Records2.pm database/schema.sql
# covers:    The agent_tools holding table: status matrix, binding validator,
#            canonical hashes, path guard, create/list, binding activation,
#            and a patch build/merge against a stubbed apply.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require JawnOS::Domain::Loader;

my $root = JawnOSTest::root();

# Load every module before a local stub replaces its sub: a later `require` would
# recompile the definition over the stub. These are the callers the domain touches.
subs::preload($_) for qw(
	agent_tool_kinds agent_tool_hash
	db_select db_insert db_update
	setting_grabber setting_setter
	machine_hostname signatorial_designer device_setter
	jawn_version rightNow random_string_creator
	coding_verify_text coding_propose_fix coding_propose_brief staged_fix_apply
	error_watch_path error_watch_rel
);

# ---- an in-memory stand-in for the database, settings and the model ----------
# Nothing here opens the live database or calls a model; every row lives in these
# hashes for the length of the block.

package FakeResult;

sub new {
	my ($class, $rows) = @_;
	return bless { rows => $rows }, $class;
}

sub hashes { return [ @{ $_[0]->{'rows'} } ] }
sub hash   { return $_[0]->{'rows'}->[0] }

package main;

my (%TABLES, %SETTINGS);
my $uuid_seq = 0;
my $clock = 1000;
my $verify_problem = '';
my $apply_result;

sub fake_rows {
	my ($table, $params) = @_;
	$params ||= {};
	my @out;
	for my $row ( @{ $TABLES{$table} || [] } ) {
		my $match = 1;
		for my $key ( sort keys %{$params} ) {
			my $want = $params->{$key};
			if (defined $want) {
				$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
			}
			else {
				$match = 0 if defined $row->{$key};
			}
			last unless $match;
		}
		push @out, { %{$row} } if $match;   # callers decode in place
	}
	return FakeResult->new(\@out);
}

{
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		return fake_rows($table, $params);
	};
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		my %row = %{$data || {}};
		$row{'uuid'} = 'uuid' . (++$uuid_seq) unless defined $row{'uuid'} && length $row{'uuid'};
		$row{'ost'} = 1 unless defined $row{'ost'};
		$row{'server_time'} = 1 unless defined $row{'server_time'};
		push @{ $TABLES{$table} ||= [] }, \%row;
		return 1;
	};
	local *subs::db_update = sub {
		my ($table, $data, $params) = @_;
		my $changed = 0;
		for my $row ( @{ $TABLES{$table} || [] } ) {
			my $match = 1;
			for my $key ( sort keys %{$params || {}} ) {
				my $want = $params->{$key};
				if (defined $want) {
					$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
				}
				else {
					$match = 0 if defined $row->{$key};
				}
				last unless $match;
			}
			next unless $match;
			$row->{$_} = $data->{$_} for sort keys %{$data || {}};
			$changed++;
		}
		return $changed;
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
	local *subs::machine_hostname = sub { return 'testhost' };
	local *subs::signatorial_designer = sub { return 'testsig' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::jawn_version = sub { return '9.9.9' };
	local *subs::rightNow = sub { return ++$clock };
	local *subs::random_string_creator = sub { return 'id' . (++$uuid_seq) };
	local *subs::_agent_tool_head = sub { return 'basecommit' };
	local *subs::coding_verify_text = sub { return $verify_problem };
	local *subs::coding_propose_fix = sub {
		my ($row) = @_;
		my $files = {
			'perl/gb/13_voice_actions_media.pl' => "# a volume action\n",
			'lib/JawnOS/Domain/Sound.pm'        => "# a helper\n",
			't/604-volume-built.t'             => "# tests-for: perl/gb/13_voice_actions_media.pl\n",
		};
		&subs::db_update('staged_fixes', {
			status => 'proposed',
			files => encode_json($files),
			steps => encode_json([ { action => { action => 'write', path => 'x' }, observation => 'staged' } ]),
			summary => 'Add a volume action',
			model => 'fake-model',
		}, { uuid => $row->{'uuid'} });
		return 1;
	};
	local *subs::staged_fix_apply = sub {
		my ($staged_uuid) = @_;
		return $apply_result if $apply_result;
		return { error => 'no such caught error' };
	};

	# ---- kinds, statuses, hashes ------------------------------------------
	is_deeply( [ subs::agent_tool_kinds() ], [ 'binding', 'definition', 'gesture', 'patch', 'plan' ], 'the five kinds' );
	ok( scalar( grep { $_ eq 'quarantined' } subs::agent_tool_statuses() ), 'statuses include quarantined' );

	my $h1 = subs::agent_tool_hash({ b => 'two', a => 'one' });
	my $h2 = subs::agent_tool_hash({ a => 'one', b => 'two' });
	is( $h1, $h2, 'the hash is canonical (sorted keys)' );
	like( $h1, qr/^[0-9a-f]{64}$/, 'the hash is lowercase hex SHA-256' );

	# ---- binding validator ------------------------------------------------
	my $say = {
		name => 'say_hello', words => 'say hello', desc => 'greet someone',
		primitive => 'say', params => { text => 'hello' },
	};
	my $valid = subs::agent_tool_binding_validate($say);
	ok( $valid->{'ok'}, 'a plain say binding validates' );
	is( $valid->{'hash'}, subs::agent_tool_hash($valid->{'spec'}), 'the validator returns the canonical hash' );

	for my $case (
		[ { %{$say}, name => 'Bad Name' }, 'bad_name' ],
		[ { %{$say}, primitive => 'run_command', params => { text => 'x' } }, 'bad_primitive' ],
		[ { %{$say}, primitive => 'set_setting' }, 'bad_primitive' ],
		[ { %{$say}, primitive => 'say', params => {} }, 'say_needs_text' ],
		[ { %{$say}, primitive => 'open_app', params => {} }, 'open_app_needs_app' ],
		[ { %{$say}, primitive => 'find', params => {}, args => {} }, 'find_needs_query' ],
		[ { %{$say}, primitive => 'play_music', params => {} }, 'play_music_needs_query' ],
		[ { %{$say}, primitive => 'app', params => { app => 'clock', do => 'timers' }, args => { nope => 'x' } }, 'unknown_arg' ],
		[ { %{$say}, primitive => 'app', params => { app => 'clock', do => 'unlock' } }, 'unlock_not_allowed' ],
		[ { %{$say}, primitive => 'app', params => { app => 'clock', do => 'does_not_exist' } }, 'unknown_action' ],
		[ { %{$say}, words => ('w' x 201) }, 'bad_words' ],
		[ { %{$say}, desc => ("d\x01") }, 'bad_desc' ],
	) {
		my ($spec, $error) = @{$case};
		my $got = subs::agent_tool_binding_validate($spec);
		ok( !$got->{'ok'}, "refused: $error" );
		is( $got->{'error'}, $error, "the reason is $error" );
	}

	my $app_ok = subs::agent_tool_binding_validate({
		name => 'read_timers', words => 'what timers are running', primitive => 'app',
		params => { app => 'clock', do => 'timers' },
	});
	ok( $app_ok->{'ok'}, 'an app binding names a declared action' );

	# ---- path guard -------------------------------------------------------
	my @allowed = (
		'perl/gb/13_voice_actions_media.pl',
		'perl/gb/03_engines_and_tools.pl',
		't/604-volume.t',
		'lib/JawnOS/Domain/Sound.pm',
	);
	ok( subs::agent_tool_path_ok($_), "allowed: $_" ) for @allowed;
	my @refused = (
		'lib/JawnOS/Domain/AgentTools.pm',
		'lib/JawnOS/Controller/manager_agent_tools.pm',
		'lib/JawnOS/Routes/manager_agent_tools.pm',
		'perl/gb/01_state_and_defaults.pl',
		'scripts/verify_change.pl',
		'scripts/tests_for.pl',
		'scripts/run_tests.pl',
		'scripts/land_enqueue.pl',
		'scripts/agent_land.pl',
		'database/jawnos.db',
		'config.json',
		'.git/config',
		'.secrets/ssh.txt',
		'.president/pid',
		'releases/next.apk',
		'voices/a.wav',
		'../outside.pm',
	);
	ok( !subs::agent_tool_path_ok($_), "refused: $_" ) for @refused;

	# ---- the propose guard resolves absolute paths the same way ----------
	{
		my $tmp = tempdir(CLEANUP => 1);
		my $repo = "$tmp/repo";
		make_path("$repo/lib");
		no warnings 'redefine';
		local *subs::error_watch_repo = sub { $repo };
		is(subs::error_watch_rel("$repo/lib/Thing.pm"), 'lib/Thing.pm',
			'an absolute propose path inside the repo becomes its relative name');
		is(subs::error_watch_path("$repo/lib/Thing.pm"), "$repo/lib/Thing.pm",
			'and the propose guard resolves it inside the repo');
		ok(!defined subs::error_watch_path('/tmp/not-the-repo/file.pm'),
			'an absolute propose path outside the repo is refused');
		ok(!defined subs::error_watch_rel('/tmp/not-the-repo/file.pm'),
			'and has no relative form');
		ok(!defined subs::error_watch_path('/lib/Thing.pm'),
			'a leading slash is an absolute path, not a repo-relative one');
		is(subs::error_watch_rel("$repo/new/deep/file.pm"), 'new/deep/file.pm',
			'a missing nested propose path keeps its suffix order');
		ok(!defined subs::error_watch_path("$repo/.git/config"),
			'an absolute protected propose path is still refused');
	}

	# ---- create / get / list ---------------------------------------------
	my $made = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding', name => 'list_one',
		words => 'hello', spec => { name => 'list_one', words => 'hello', primitive => 'say', params => { text => 'hi' } },
	});
	ok( $made->{'ok'}, 'a guide creates a proposed binding' );
	my $first_uuid = $made->{'uuid'};
	my $got = subs::agent_tool_get($first_uuid);
	is( $got->{'status'}, 'proposed', 'the new row is proposed' );
	is( $got->{'spec'}->{'name'}, 'list_one', 'spec is decoded on read' );
	is( $got->{'requested_by'}, 'guide', 'the requester is recorded' );
	is( $got->{'base_version'}, '9.9.9', 'the base version is recorded' );
	is( $got->{'base_commit'}, 'basecommit', 'the base commit is recorded' );

	my $later = subs::agent_tool_create({
		requested_by => 'person', kind => 'binding',
		spec => { name => 'list_two', words => 'bye', primitive => 'say', params => { text => 'bye' } },
	});
	ok( $later->{'ok'}, 'a second binding is created' );

	my $listed = subs::agent_tool_list({ kind => 'binding' });
	is( scalar(@{$listed}), 2, 'list returns both bindings' );
	is( $listed->[0]->{'name'}, 'list_two', 'list is newest first' );
	is( scalar( @{ subs::agent_tool_list({ limit => 1 }) } ), 1, 'the list is bounded' );

	my $dupe = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => { name => 'list_one', words => 'hello', primitive => 'say', params => { text => 'hi' } },
	});
	ok( !$dupe->{'ok'}, 'a duplicate binding name is refused' );
	is( $dupe->{'error'}, 'name_taken', 'the duplicate reason is name_taken' );

	my $bad_kind = subs::agent_tool_create({ requested_by => 'guide', kind => 'sorcery' });
	ok( !$bad_kind->{'ok'}, 'an unknown kind is refused' );

	# ---- patch create guard ----------------------------------------------
	my $patch_files = {
		'perl/gb/13_voice_actions_media.pl' => "# a volume action\n",
		't/604-volume.t'                   => "# tests-for: perl/gb/13_voice_actions_media.pl\n",
	};
	my $patch = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'volume_patch',
		words => 'turn the volume down', desc => 'a Sound volume action',
		effect => 'the volume goes down', why => 'the volume is too loud',
		files => $patch_files, test_path => 't/604-volume.t',
	});
	ok( $patch->{'ok'}, 'a patch with files and a test is created' );
	my $patch_uuid = $patch->{'uuid'};

	# A Guide proposal has no files yet; the Coding agent fills them at build.
	my $proposal = subs::agent_tool_create({
		requested_by => 'guide', kind => 'patch', name => 'volume_request',
		words => 'turn the volume down', app => 'sound',
		desc => 'a Sound volume action', effect => 'the volume goes down',
		why => 'the volume is too loud',
	});
	ok( $proposal->{'ok'}, 'a guide files-less patch proposal is accepted' );
	is( subs::agent_tool_get($proposal->{'uuid'})->{'status'}, 'proposed',
		'the files-less proposal stays proposed until a person asks for the build' );

	my $no_test = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'no_test',
		files => $patch_files, test_path => 't/missing.t',
	});
	ok( !$no_test->{'ok'}, 'a test_path outside files is refused' );
	is( $no_test->{'error'}, 'bad_test_path', 'the test_path reason is named' );

	my $bad_path = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'bad_path',
		files => { 'database/jawnos.db' => 'x', 't/x.t' => 'y' }, test_path => 't/x.t',
	});
	ok( !$bad_path->{'ok'}, 'a protected path is refused' );
	like( $bad_path->{'error'}, qr/^bad_path/, 'the bad path is named' );

	my %too_many = map { ('t/file' . $_ . '.t') => 'x' } (1 .. 11);
	my $over_count = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'too_many',
		files => \%too_many, test_path => 't/file1.t',
	});
	ok( !$over_count->{'ok'}, 'more than ten files is refused' );
	is( $over_count->{'error'}, 'file_count', 'the file count is the reason' );

	my $big = 'a' x (200 * 1024 + 1);
	my $over_size = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'too_big',
		files => { 't/big.t' => $big }, test_path => 't/big.t',
	});
	ok( !$over_size->{'ok'}, 'a file over 200 KB is refused' );
	like( $over_size->{'error'}, qr/^file_too_large/, 'the size refusal is named' );

	my $bulk = 'b' x (190 * 1024);
	my $over_total = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'too_much',
		files => { 't/a.t' => $bulk, 't/b.t' => $bulk, 't/c.t' => $bulk }, test_path => 't/a.t',
	});
	ok( !$over_total->{'ok'}, 'a total over 500 KB is refused' );
	is( $over_total->{'error'}, 'total_too_large', 'the total cap is the reason' );

	# ---- the status matrix ----------------------------------------------
	my $move = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => { name => 'matrix_one', words => 'go', primitive => 'say', params => { text => 'go' } },
	});
	my $mid = $move->{'uuid'};
	my $r;

	$r = subs::agent_tool_transition($mid, 'building', 'guide');
	is( $r->{'error'}, 'actor_not_allowed', 'the guide may not move a row' );
	$r = subs::agent_tool_transition($mid, 'building', 'coding');
	ok( $r->{'ok'}, 'proposed -> building by coding' );
	$r = subs::agent_tool_transition($mid, 'approved', 'person');
	is( $r->{'error'}, 'unknown_transition', 'building -> approved is not an edge' );
	$r = subs::agent_tool_transition($mid, 'built', 'coding');
	ok( $r->{'ok'}, 'building -> built by coding' );
	$r = subs::agent_tool_transition($mid, 'tested', 'coding');
	ok( $r->{'ok'}, 'built -> tested by coding' );
	$r = subs::agent_tool_transition($mid, 'merged', 'person');
	is( $r->{'error'}, 'unknown_transition', 'tested -> merged is not an edge' );
	$r = subs::agent_tool_transition($mid, 'approved', 'coding');
	is( $r->{'error'}, 'actor_not_allowed', 'coding may not approve' );
	$r = subs::agent_tool_transition($mid, 'approved', 'person');
	ok( $r->{'ok'}, 'tested -> approved by a person' );
	$r = subs::agent_tool_transition($mid, 'merged', 'person');
	ok( $r->{'ok'}, 'approved -> merged by a person' );
	$r = subs::agent_tool_transition($mid, 'rejected', 'person');
	is( $r->{'error'}, 'terminal', 'a merged row is terminal' );

	my $second = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => { name => 'matrix_two', words => 'stop', primitive => 'say', params => { text => 'stop' } },
	});
	my $sid = $second->{'uuid'};
	$r = subs::agent_tool_transition($sid, 'tested', 'coding');
	is( $r->{'error'}, 'unknown_transition', 'proposed -> tested is not an edge' );
	$r = subs::agent_tool_transition($sid, 'rejected', 'person');
	ok( $r->{'ok'}, 'proposed -> rejected by a person' );
	$r = subs::agent_tool_transition($sid, 'building', 'coding');
	is( $r->{'error'}, 'terminal', 'a rejected row is terminal' );

	# ---- build and merge a patch ----------------------------------------
	$verify_problem = '';
	my $built = subs::agent_tool_build($patch_uuid);
	ok( $built->{'ok'}, 'the Coding agent builds the patch' );
	is( $built->{'status'}, 'built', 'the build lands built' );
	my $prow = subs::agent_tool_get($patch_uuid);
	is( $prow->{'status'}, 'built', 'the row is built' );
	is( $prow->{'test_path'}, 't/604-volume-built.t', 'the first tests/ file becomes the test path' );
	is( $prow->{'test_status'}, 'passed', 'the verifier passed' );
	ok( ref $prow->{'files'} eq 'HASH' && exists $prow->{'files'}->{'t/604-volume-built.t'}, 'the built files are stored' );
	is( $prow->{'spec_hash'}, subs::agent_tool_hash({ files => $prow->{'files'}, test_path => $prow->{'test_path'} }),
		'the pin moves to the built files' );

	$r = subs::agent_tool_transition($patch_uuid, 'tested', 'coding');
	ok( $r->{'ok'}, 'built -> tested by coding' );
	$r = subs::agent_tool_transition($patch_uuid, 'approved', 'person');
	ok( $r->{'ok'}, 'tested -> approved by a person' );

	my $elsewhere = subs::agent_tool_merge($patch_uuid, { device => 'some_other_machine' });
	ok( !$elsewhere->{'ok'}, 'a patch merge aimed at another machine is refused' );
	is( $elsewhere->{'error'}, 'merge_on_device', 'the device refusal is named' );
	is( $elsewhere->{'device'}, 'some_other_machine', 'the refusal names the device' );

	$apply_result = { applied => $patch_uuid, version => '1.0.1', commit => 'committed', push => 'pushed' };
	my $merged = subs::agent_tool_merge($patch_uuid, { device => 'testhost' });
	ok( $merged->{'ok'}, 'the patch merges on this machine' );
	is( $merged->{'version'}, '1.0.1', 'the applied version is returned' );
	is( $merged->{'device'}, 'testhost', 'the merge records the device' );
	$prow = subs::agent_tool_get($patch_uuid);
	is( $prow->{'status'}, 'merged', 'the row is merged' );
	is( $prow->{'merged_version'}, '1.0.1', 'the merged version is kept' );

	# an apply that fails must not mark the row merged
	my $fail_patch = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'fail_patch',
		words => 'fail', files => $patch_files, test_path => 't/604-volume.t',
	});
	subs::agent_tool_build($fail_patch->{'uuid'});
	subs::agent_tool_transition($fail_patch->{'uuid'}, 'tested', 'coding');
	subs::agent_tool_transition($fail_patch->{'uuid'}, 'approved', 'person');
	$apply_result = { error => 'the change did not pass verification' };
	my $failed = subs::agent_tool_merge($fail_patch->{'uuid'}, { device => 'testhost' });
	ok( !$failed->{'ok'}, 'a failed apply is not a merge' );
	is( subs::agent_tool_get($fail_patch->{'uuid'})->{'status'}, 'approved', 'the row stays approved on failure' );

	# ---- a build failure quarantines and can retry ----------------------
	$apply_result = undef;
	$verify_problem = 'syntax error';
	my $quarantine_patch = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'quarantine_patch',
		words => 'quarantine', files => $patch_files, test_path => 't/604-volume.t',
	});
	my $quarantined = subs::agent_tool_build($quarantine_patch->{'uuid'});
	ok( !$quarantined->{'ok'}, 'a failing build is not a success' );
	is( $quarantined->{'status'}, 'quarantined', 'a failing build is quarantined' );
	$verify_problem = '';
	my $retried = subs::agent_tool_build($quarantine_patch->{'uuid'});
	ok( $retried->{'ok'}, 'a quarantined patch can be retried' );
	is( $retried->{'status'}, 'built', 'the retry lands built' );

	# ---- the kill switch -------------------------------------------------
	my $switch_patch = subs::agent_tool_create({
		requested_by => 'person', kind => 'patch', name => 'switch_patch',
		words => 'switch', files => $patch_files, test_path => 't/604-volume.t',
	});
	$SETTINGS{"__president\0agent_tools_off\0"} = 'on';
	my $off_build = subs::agent_tool_build($switch_patch->{'uuid'});
	is( $off_build->{'error'}, 'disabled', 'the kill switch refuses a build' );
	$SETTINGS{"__president\0agent_tools_off\0"} = undef;

	# ---- bindings: activate, list, disable -------------------------------
	my $vol = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => {
			name => 'volume_down', words => 'turn the volume down',
			desc => 'lower the speaker volume', primitive => 'say',
			params => { text => 'turning it down' }, speech => 'Done.',
		},
	});
	ok( $vol->{'ok'}, 'a volume binding is created' );
	my $vol_uuid = $vol->{'uuid'};
	my $vol_early = subs::agent_tool_merge($vol_uuid);
	is( $vol_early->{'error'}, 'bad_status', 'a binding waits for approval before it merges' );
	my $vol_approve = subs::agent_tool_transition($vol_uuid, 'approved', 'person');
	ok( $vol_approve->{'ok'}, 'a person approves the binding before merging' );
	my $vol_merge = subs::agent_tool_merge($vol_uuid);
	ok( $vol_merge->{'ok'}, 'a person merges the binding' );
	is( $vol_merge->{'device'}, 'all', 'a binding syncs to the house' );
	is( subs::agent_tool_get($vol_uuid)->{'status'}, 'merged', 'the binding row is merged' );

	my $active = subs::agent_tool_active_bindings();
	ok( scalar( grep { ($_->{'name'} // '') eq 'volume_down' } @{$active} ), 'the active bindings carry the merged spec' );
	is( $active->[-1]->{'name'}, 'volume_down', 'the canonical spec was appended' );

	# A Guide-requested no-code binding activates automatically; a person-made
	# one still needs approval even when auto is passed.
	my $auto = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => { name => 'auto_binding', words => 'auto', primitive => 'say', params => { text => 'auto' } },
	});
	my $auto_merge = subs::agent_tool_merge($auto->{'uuid'}, { auto => 1 });
	ok( $auto_merge->{'ok'}, 'a Guide no-code binding activates automatically' );
	is( subs::agent_tool_get($auto->{'uuid'})->{'status'}, 'merged', 'and its row is merged' );
	my $person = subs::agent_tool_create({
		requested_by => 'person', kind => 'binding',
		spec => { name => 'person_binding', words => 'mine', primitive => 'say', params => { text => 'mine' } },
	});
	my $person_early = subs::agent_tool_merge($person->{'uuid'}, { auto => 1 });
	is( $person_early->{'error'}, 'bad_status', 'a person-made binding still waits for approval' );

	my $off_merge = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => { name => 'off_binding', words => 'off', primitive => 'say', params => { text => 'off' } },
	});
	$SETTINGS{"__president\0agent_tools_off\0"} = 'on';
	my $blocked = subs::agent_tool_merge($off_merge->{'uuid'});
	is( $blocked->{'error'}, 'disabled', 'the kill switch refuses a merge' );
	$SETTINGS{"__president\0agent_tools_off\0"} = undef;

	my $disabled = subs::agent_tool_disable($vol_uuid);
	ok( $disabled->{'ok'}, 'a person disables the merged binding' );
	$active = subs::agent_tool_active_bindings();
	ok( !scalar( grep { ($_->{'name'} // '') eq 'volume_down' } @{$active} ), 'the disabled binding leaves the active list' );
	like( subs::agent_tool_get($vol_uuid)->{'note'}, qr/disabled/, 'the row keeps a disabled note' );
	my $patch_disable = subs::agent_tool_disable($patch_uuid);
	is( $patch_disable->{'error'}, 'not_a_binding', 'a patch is not disabled through this path' );
}

# ---- the source carries the table, the map and the prompt branch ----------
my $schema = read_file("$root/database/schema.sql");
like( $schema, qr/CREATE TABLE IF NOT EXISTS agent_tools \(/, 'schema.sql carries the agent_tools table' );
like( $schema, qr/idx1_agent_tools ON agent_tools \(status, created_at\)/i, 'schema.sql carries the status index' );
like( $schema, qr/idx2_agent_tools ON agent_tools \(kind, status\)/i, 'schema.sql carries the kind index' );
like( $schema, qr/idx3_agent_tools ON agent_tools \(name\)/i, 'schema.sql carries the name index' );

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like( $migrations, qr/create table if not exists agent_tools/, 'the migration list creates agent_tools' );
like( $migrations, qr/create index if not exists idx3_agent_tools/, 'the migration list creates the indexes' );

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like( $loader, qr/JawnOS::Domain::AgentTools' for qw\([^)]*\bagent_tool_merge\b/, 'the loader maps the agent tools' );

# The guide-tool brief names jawncode and the emitter pipeline, so the Coding
# agent keeps the declaration as the source instead of hand-editing generated
# files. The brief is pure, so this needs no model.
my $brief = subs::coding_propose_brief('agent_tool');
like($brief, qr/jawncode/i, 'a guide-tool request names jawncode');
like($brief, qr/define-capability/i, 'and the declaration form');
like($brief, qr/# tests-for: header/, 'and still asks for a test header');
like($brief, qr/scripts\/jawncode_emit_registry\.pl/, 'and the emitter');
like($brief, qr/perl\/gb\/09\.\.13/, 'and the app-action rows the emitter reads');
like($brief, qr/perl\/gb\/03_engines_and_tools\.pl/, 'and the guide-tool rows');
like($brief, qr/never edit a generated file/i, 'and forbids editing generated files');
like(subs::coding_propose_brief('js'), qr/FATAL JAVASCRIPT/i, 'a js source keeps its brief');
like(subs::coding_propose_brief(''), qr/AN ERROR WAS CAUGHT IN THE RUNNING SYSTEM/, 'an unknown source keeps the log brief');

ok( subs::provides('agent_tool_build'), 'the loader provides agent_tool_build' );
ok( subs::provides('_agent_tool_rows'), 'the loader provides the private helpers it defines' );

done_testing();
