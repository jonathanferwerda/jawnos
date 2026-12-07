# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/DataPlanRegistry.pm
# covers:    The plan kind on the agent_tools holding table: create a validated
#            rule, approve then merge it into __president/data_plan_rules, hash
#            and drift, disable, the active list, and a binding smoke.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require JawnOS::Domain::Loader;

# Load every module before a local stub replaces its sub: a later `require` would
# recompile the definition over the stub.
subs::preload($_) for qw(
	agent_tool_kinds agent_tool_create agent_tool_transition agent_tool_merge
	agent_tool_disable agent_tool_get agent_tool_list agent_tool_hash
	agent_tool_binding_validate agent_tool_active_bindings agent_tool_active_plans
	data_plan_rule_validate data_plan_rule_hash data_plan_rules_active
	db_select db_insert db_update
	setting_grabber setting_setter
	machine_hostname signatorial_designer device_setter
	jawn_version rightNow random_string_creator
);

# ---- an in-memory stand-in for the database and settings ---------------------
# Nothing here opens the live database, builds SQL or calls a model.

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

	# The real catalog asks SQLite; the plan validator is exercised elsewhere. A
	# known table and a build that only refuses a named bad column keep this test
	# on the AgentTools seam.
	my %known_table = map { $_ => 1 } qw(appointments people);
	local *subs::data_catalog_table = sub {
		my ($table) = @_;
		return undef unless defined $table && !ref $table && $known_table{$table};
		return {
			name => $table,
			columns => [ { name => 'timestamp' }, { name => 'app' }, { name => 'uuid' } ],
			indexes => [],
			foreign_keys => [],
		};
	};
	local *subs::data_query_sql = sub {
		my ($plan) = @_;
		my $json = JSON::PP->new->canonical->encode($plan // {});
		return { ok => 0, error => "unknown column 'nope'" } if $json =~ /"nope"/;
		return { ok => 0, error => 'unknown table' } if $json =~ /"not_a_table"/;
		return { ok => 1, sql => 'select 1', bind => [] };
	};

	# ---- the kind and a valid rule ---------------------------------------
	ok( scalar( grep { $_ eq 'plan' } subs::agent_tool_kinds() ), 'plan is a kind' );

	my $action_plan = {
		name    => 'spend_trailing_year',
		words   => [ 'in the last year', 'over the past year' ],
		pattern => {
			all  => ['spend'],
			any  => [ 'last year', 'past year' ],
			none => ['last calendar year'],
		},
		kind       => 'action',
		action     => { action => 'money', mode => 'spend', period => 'trailing_year' },
		format     => 'money_speech',
		examples   => [ {
			question => 'how much did I spend on cigarettes in the last year',
			expect   => { action => 'money', period => 'trailing_year', vendor => 'cigarettes' },
		} ],
		read_only  => 1,
		source     => 'guide',
		notes      => 'the user corrected last year to in the last year',
	};

	my $made = subs::agent_tool_create({
		requested_by  => 'guide',
		kind          => 'plan',
		requested_turn => 'turn-42',
		spec          => $action_plan,
	});
	ok( $made->{'ok'}, 'a guide creates a proposed plan' );
	my $uuid = $made->{'uuid'};

	my $row = subs::agent_tool_get($uuid);
	is( $row->{'kind'}, 'plan', 'the row is a plan' );
	is( $row->{'status'}, 'proposed', 'the plan starts proposed' );
	is( $row->{'name'}, 'spend_trailing_year', 'the rule name is the row name' );
	is( $row->{'words'}, 'in the last year over the past year', 'the rule phrases are stored as words' );
	is( $row->{'scope'}, 'house', 'a plan is house data' );
	is( $row->{'device'}, 'all', 'a plan syncs to the house' );
	is( $row->{'spec'}->{'kind'}, 'action', 'the canonical spec is stored and decoded' );
	is( $row->{'spec_hash'}, subs::data_plan_rule_hash($row->{'spec'}), 'the stored hash pins the spec' );

	# Top-level fields build the same rule when there is no spec document. The
	# tool kind is 'plan'; the rule kind comes from rule_kind.
	my $built = subs::agent_tool_create({
		requested_by => 'person',
		kind         => 'plan',
		name         => 'count_cigarettes_year',
		words        => 'how many cigarettes this year',
		pattern      => { all => ['cigarettes'], any => ['this year'] },
		rule_kind    => 'action',
		action       => { action => 'money', mode => 'spend', period => 'this_year' },
		format       => 'money_speech',
		examples     => [ {
			question => 'how many cigarettes this year',
			expect   => { action => 'money', period => 'this_year' },
		} ],
		read_only    => 1,
	});
	ok( $built->{'ok'}, 'a plan is built from the top-level request fields' );
	my $built_row = subs::agent_tool_get($built->{'uuid'});
	is( $built_row->{'words'}, 'how many cigarettes this year', 'a scalar phrase becomes one rule phrase' );
	is( $built_row->{'spec'}->{'kind'}, 'action', 'rule_kind names the plan kind' );

	# ---- refusals --------------------------------------------------------
	my $taken = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan', spec => $action_plan,
	});
	ok( !$taken->{'ok'}, 'a second plan may not reuse a name' );
	is( $taken->{'error'}, 'name_taken', 'the duplicate reason is name_taken' );

	my %data_base = (
		words      => ['rows'],
		pattern    => { any => ['rows'] },
		kind       => 'data',
		format     => 'count',
		examples   => [ { question => 'how many rows', expect => { table => 'appointments' } } ],
		read_only  => 1,
	);
	my $bad_table = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => { %data_base, name => 'bad_table', data => { table => 'not_a_table', metric => 'count' } },
	});
	ok( !$bad_table->{'ok'}, 'an unknown table is refused' );
	like( $bad_table->{'error'}, qr/^unknown_table:/, 'the unknown table is named' );

	my $bad_column = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => {
			%data_base, name => 'bad_column',
			data => {
				table   => 'appointments',
				metric  => 'count',
				filters => [ { column => 'nope', op => '=', value => 1 } ],
			},
		},
	});
	ok( !$bad_column->{'ok'}, 'an unknown column is refused' );
	like( $bad_column->{'error'}, qr/^data_build_failed/, 'the bad column is named by the builder' );

	my $writing = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => {
			%$action_plan, name => 'writing_plan',
			action => { action => 'write', mode => 'spend', period => 'this_year' },
		},
	});
	ok( !$writing->{'ok'}, 'a writing action is refused' );
	is( $writing->{'error'}, 'bad_action', 'the write is refused as a bad action' );

	my $extra = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => {
			%$action_plan, name => 'command_plan',
			action => {
				action => 'money', mode => 'spend', period => 'this_year',
				command => 'rm -rf /',
			},
		},
	});
	ok( !$extra->{'ok'}, 'an action outside the closed vocabulary is refused' );
	is( $extra->{'error'}, 'unknown_action_key:command', 'the extra action key is named' );

	my %no_examples = %$action_plan;
	delete $no_examples{'examples'};
	my $missing = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => { %no_examples, name => 'no_examples' },
	});
	ok( !$missing->{'ok'}, 'a plan without examples is refused' );
	is( $missing->{'error'}, 'bad_examples', 'the examples are required' );

	my $bad_pattern = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => { %$action_plan, name => 'bad_pattern', pattern => { all => [] } },
	});
	ok( !$bad_pattern->{'ok'}, 'an empty pattern is refused' );
	is( $bad_pattern->{'error'}, 'empty_pattern', 'the pattern needs one match' );

	# ---- two presses: approve then merge --------------------------------
	my $early = subs::agent_tool_merge($uuid);
	is( $early->{'error'}, 'bad_status', 'a plan waits for approval before it merges' );
	my $guide_approve = subs::agent_tool_transition($uuid, 'approved', 'guide');
	is( $guide_approve->{'error'}, 'actor_not_allowed', 'the guide may not approve a plan' );
	my $approved = subs::agent_tool_transition($uuid, 'approved', 'person');
	ok( $approved->{'ok'}, 'a person approves the plan from proposed' );

	my $merged = subs::agent_tool_merge($uuid);
	ok( $merged->{'ok'}, 'a person merges the approved plan' );
	is( $merged->{'device'}, 'all', 'a plan syncs to the house' );
	is( $merged->{'version'}, '9.9.9', 'the merge records the version' );

	$row = subs::agent_tool_get($uuid);
	is( $row->{'status'}, 'merged', 'the plan row is merged' );
	is( $row->{'merged_device'}, 'all', 'the merged device is the house' );
	is( $row->{'merged_version'}, '9.9.9', 'the merged version is kept' );

	my $setting_key = "__president\0data_plan_rules\0all";
	my $live = decode_json($SETTINGS{$setting_key} // '[]');
	is( scalar(@{$live}), 1, 'the merge appends one rule to the live list' );
	is( $live->[0]->{'name'}, 'spend_trailing_year', 'the live rule is the merged one' );
	is( $live->[0]->{'spec_hash'}, $row->{'spec_hash'}, 'the live rule carries the pinned hash' );

	# ---- drift -----------------------------------------------------------
	my $drift = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => { %$action_plan, name => 'drift_plan', words => ['drift'] },
	});
	ok( $drift->{'ok'}, 'a second plan is created' );
	subs::agent_tool_transition($drift->{'uuid'}, 'approved', 'person');
	for my $stored ( @{ $TABLES{'agent_tools'} } ) {
		$stored->{'spec_hash'} = 'deadbeef' if $stored->{'uuid'} eq $drift->{'uuid'};
	}
	my $drifted = subs::agent_tool_merge($drift->{'uuid'});
	ok( !$drifted->{'ok'}, 'a changed spec is not merged' );
	is( $drifted->{'error'}, 'spec_drift', 'the drift is refused' );

	# ---- the active list -------------------------------------------------
	my $active = subs::agent_tool_active_plans();
	is( ref $active, 'ARRAY', 'agent_tool_active_plans returns an arrayref' );
	ok( scalar( grep { ($_->{'name'} // '') eq 'spend_trailing_year' } @{$active} ),
		'an approved and merged plan is active' );

	# A second merged plan proves that disabling one leaves the others untouched,
	# including their pinned hashes.
	my $keep = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => { %$action_plan, name => 'keep_plan', words => ['keep this rule'] },
	});
	ok( $keep->{'ok'}, 'a second plan is created' );
	subs::agent_tool_transition($keep->{'uuid'}, 'approved', 'person');
	ok( subs::agent_tool_merge($keep->{'uuid'})->{'ok'}, 'the second plan merges' );
	my $keep_row = subs::agent_tool_get($keep->{'uuid'});
	is( scalar( @{ decode_json($SETTINGS{$setting_key} // '[]') } ), 2, 'both plans are in the live list' );

	# ---- disable ---------------------------------------------------------
	my $disabled = subs::agent_tool_disable($uuid);
	ok( $disabled->{'ok'}, 'a person disables a merged plan' );
	like( subs::agent_tool_get($uuid)->{'note'}, qr/disabled \d/, 'the row keeps a disabled note' );
	$live = decode_json($SETTINGS{$setting_key} // '[]');
	is( scalar(@{$live}), 1, 'only the disabled plan leaves the live list' );
	is( $live->[0]->{'name'}, 'keep_plan', 'the other plan stays live' );
	is( $live->[0]->{'spec_hash'}, $keep_row->{'spec_hash'}, 'the other plan keeps its pinned hash' );
	$active = subs::agent_tool_active_plans();
	ok( !scalar( grep { ($_->{'name'} // '') eq 'spend_trailing_year' } @{$active} ),
		'the disabled plan is absent from the active list' );
	ok( scalar( grep { ($_->{'name'} // '') eq 'keep_plan' } @{$active} ),
		'the other plan is still active' );

	# ---- the existing kinds still behave --------------------------------
	my $binding = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding',
		spec => {
			name => 'say_hi', words => 'say hi', primitive => 'say',
			params => { text => 'hi' },
		},
	});
	ok( $binding->{'ok'}, 'a binding is still created' );
	ok( subs::agent_tool_transition($binding->{'uuid'}, 'approved', 'person')->{'ok'},
		'a binding still approves from proposed' );
	ok( subs::agent_tool_merge($binding->{'uuid'})->{'ok'}, 'a binding still merges' );
	ok( scalar( grep { ($_->{'name'} // '') eq 'say_hi' } @{ subs::agent_tool_active_bindings() } ),
		'the binding is active' );
	my $patch_disable = subs::agent_tool_disable($binding->{'uuid'});
	ok( $patch_disable->{'ok'}, 'a binding is still disabled' );

	# ---- the 200-rule cap ------------------------------------------------
	# The reader caps the live list at 200; a merge that would add the 201st
	# distinct rule is refused by name rather than silently dropped on read.
	my $cap = subs::agent_tool_create({
		requested_by => 'guide', kind => 'plan',
		spec => { %$action_plan, name => 'cap_plan', words => ['cap this list'] },
	});
	ok( $cap->{'ok'}, 'a plan is created for the cap check' );
	subs::agent_tool_transition($cap->{'uuid'}, 'approved', 'person');
	my $saved = $SETTINGS{$setting_key};
	$SETTINGS{$setting_key} = encode_json(
		[ map { { name => 'rule_' . $_, spec_hash => 'x' } } 1 .. 200 ]
	);
	my $capped = subs::agent_tool_merge($cap->{'uuid'});
	ok( !$capped->{'ok'}, 'a merge past the 200-rule cap is refused' );
	is( $capped->{'error'}, 'rule_cap', 'the refusal names the cap' );
	$SETTINGS{$setting_key} = $saved;
}

done_testing();
