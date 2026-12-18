# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/CapabilityLang.pm lib/JawnOS/Manager/Part29.pm perl/gb/macros.jawncode
# covers:    The definition kind: a jawncode source compiles to a closed
#            capability bundle, is stored with its canonical hash, and is
#            approved, merged into its own setting and disabled as data.
#            request_tool classifies a request: a declared app action stays a
#            binding, a compilable request becomes a definition, and one that
#            needs a new primitive falls back to the patch path. Nothing claims
#            the ability exists, and a merged definition is not executable yet.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part29.pm';

# Load every module before a local stub replaces its sub: a later `require` would
# recompile the definition over the stub.
subs::preload($_) for qw(
	agent_tool_create agent_tool_kinds agent_tool_hash
	agent_tool_definition_source agent_tool_definition_validate
	agent_tool_active_definitions agent_tool_active_bindings
	agent_tool_get agent_tool_list agent_tool_transition
	agent_tool_merge agent_tool_disable
	capability_lang_compile capability_lang_hash
	db_select db_insert db_update
	setting_grabber setting_setter
	machine_hostname signatorial_designer device_setter
	jawn_version rightNow random_string_creator
);

# ---- an in-memory stand-in for the database and settings ---------------------

package FakeResult;

sub new { return bless { rows => $_[1] }, $_[0] }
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
		push @out, { %{$row} } if $match;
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
		my %row = %{ $data || {} };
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
			for my $key ( sort keys %{ $params || {} } ) {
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
			$row->{$_} = $data->{$_} for sort keys %{ $data || {} };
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

	# ---- candidate sources ------------------------------------------------
	my $app_source = '(define-capability (sound_nudge)'
		. ' (words "nudge the volume")'
		. ' (desc "lower the volume a little")'
		. ' (surfaces :voice :guide :associate :script)'
		. ' (does (app "sound" "set_target" (target "self") (delta "-10"))))';
	my $tool_source = '(define-capability (find_thing)'
		. ' (words "find a thing") (surfaces :guide)'
		. ' (does (tool "find" (query "keys"))))';
	my $compute_source = '(define-capability (do_math)'
		. ' (words "do math") (surfaces :guide) (does (compute "1+1")))';
	my $run_source = '(define-capability (run_it)'
		. ' (words "run it") (surfaces :guide) (does (run-command "ls")))';
	my $unknown_app = '(define-capability (bad_app)'
		. ' (words "bad app") (surfaces :guide) (does (app "sound" "does_not_exist")))';
	my $unknown_tool = '(define-capability (bad_tool)'
		. ' (words "bad tool") (surfaces :guide) (does (tool "no_such_tool")))';
	my $voice_set = '(define-capability (voice_set)'
		. ' (words "voice set") (surfaces :voice) (does (set-setting "app" "key" "value")))';
	my $multi = '(define-capability (one) (words "one") (surfaces :guide) (does (say "one")))'
		. '(define-capability (two) (words "two") (surfaces :guide) (does (say "two")))';

	# ---- the validator ----------------------------------------------------
	my $ok = subs::agent_tool_definition_validate($app_source);
	ok($ok->{'ok'}, 'a declared app capability validates') or diag explain $ok->{'errors'};
	is($ok->{'name'}, 'sound_nudge', 'the name comes from the compiled record');
	like($ok->{'hash'}, qr/^[0-9a-f]{64}$/, 'the compiled hash is lowercase hex SHA-256');
	is($ok->{'effect'}, 'write', 'the app action effect is inferred');
	is($ok->{'app'}, 'sound', 'the app is carried beside the bundle');

	my $tool = subs::agent_tool_definition_validate($tool_source);
	ok($tool->{'ok'}, 'a live Guide tool validates') or diag explain $tool->{'errors'};
	is($tool->{'effect'}, 'read', 'the read tool infers a read effect');

	for my $case (
		[ $unknown_app,  'unknown_action' ],
		[ $unknown_tool, 'unknown_tool' ],
		[ $multi,        'definition_not_single' ],
		[ $voice_set,    'primitive_not_on_surface' ],
	) {
		my ($source, $reason) = @{$case};
		my $bad = subs::agent_tool_definition_validate($source);
		ok(!$bad->{'ok'}, "refused: $reason");
		my $hit = grep { index($_, $reason) == 0 } @{ $bad->{'errors'} || [] };
		ok($hit, "the reason is $reason");
	}

	for my $case (
		[ $compute_source, 'compute' ],
		[ $run_source,     'run_command' ],
	) {
		my ($source, $prim) = @{$case};
		my $bad = subs::agent_tool_definition_validate($source);
		ok(!$bad->{'ok'}, "$prim is refused without the fingerprint path");
		ok(scalar(grep { $_ eq 'fingerprint_required' } @{ $bad->{'errors'} || [] }),
			"the $prim refusal names fingerprint_required");
		my $allowed = subs::agent_tool_definition_validate($source, fingerprint => 1);
		ok($allowed->{'ok'}, "$prim is allowed when the fingerprint path is chosen");
	}

	# ---- the source builder ----------------------------------------------
	my $built = subs::agent_tool_definition_source({
		name => 'find_keys', app => 'find', params => { query => 'keys' },
		words => 'find my keys',
	});
	like($built, qr/\(tool "find"/, 'a lone built-in tool becomes a tool term');
	like($built, qr/\(query "keys"\)/, 'its params ride as term args');
	is(subs::agent_tool_definition_source({ name => 'x', app => 'sound' }), '',
		'an app with no declared do and no live tool emits nothing');

	# ---- create, list, approve, merge into the definition setting ---------
	my $made = subs::agent_tool_create({
		requested_by => 'guide', kind => 'definition',
		name => 'sound_nudge', source => $app_source,
	});
	ok($made->{'ok'}, 'a definition is created') or diag explain $made;
	my $uuid = $made->{'uuid'};
	my $row = subs::agent_tool_get($uuid);
	is($row->{'kind'}, 'definition', 'the row is a definition');
	is($row->{'status'}, 'proposed', 'it starts proposed');
	ok(ref $row->{'spec'} eq 'HASH', 'the spec is decoded JSON');
	is($row->{'spec'}{'source'}, $app_source, 'the jawncode source is stored');
	ok(ref $row->{'spec'}{'compiled'} eq 'HASH', 'the compiled bundle is stored');
	is($row->{'spec_hash'}, subs::capability_lang_hash($row->{'spec'}{'compiled'}),
		'the pin is the canonical compiled hash');
	is($row->{'app'}, 'sound', 'the app is recorded on the row');

	my $mismatch = subs::agent_tool_create({
		requested_by => 'guide', kind => 'definition',
		name => 'something_else', source => $app_source,
	});
	is($mismatch->{'error'}, 'name_mismatch', 'a name beside the source must match it');

	my $dupe = subs::agent_tool_create({
		requested_by => 'guide', kind => 'definition', source => $app_source,
	});
	is($dupe->{'error'}, 'name_taken', 'a duplicate compiled name is refused');

	my $coding = subs::agent_tool_transition($uuid, 'approved', 'coding');
	is($coding->{'error'}, 'actor_not_allowed', 'only a person approves a definition');
	my $approve = subs::agent_tool_transition($uuid, 'approved', 'person');
	ok($approve->{'ok'}, 'a person approves the definition from proposed');

	my $merge = subs::agent_tool_merge($uuid);
	ok($merge->{'ok'}, 'a person merges the approved definition') or diag explain $merge;
	is($merge->{'device'}, 'all', 'a definition syncs to the house');
	my $marker = decode_json($SETTINGS{"__president\0agent_definitions\0all"} // '{}');
	is($marker->{'schema'}, 2, 'the definition setting is a schema-2 marker');
	is(scalar @{ ref $marker->{'rows'} eq 'ARRAY' ? $marker->{'rows'} : [] }, 0,
		'the marker names no rows; the merged table row is the source');
	ok(!(($SETTINGS{"__president\0agent_bindings\0all"} // '') =~ /sound_nudge/),
		'it is never written as a binding');

	my $active = subs::agent_tool_active_definitions();
	ok(scalar(grep { ($_->{'name'} // '') eq 'sound_nudge' } @{$active}),
		'the active definitions carry it');
	my ($active_def) = grep { ($_->{'name'} // '') eq 'sound_nudge' } @{$active};
	is($active_def->{'words'}, 'nudge the volume',
		'the active definition carries the approved words');
	is($active_def->{'desc'}, 'lower the volume a little',
		'and the approved one-line desc');
	# An entry written before those fields existed still gets them from the
	# merged row, so an older install does not lose its prompt line. The old
	# setting shape was an array of full bundles; build one from the stored row.
	my $def_key = "__president\0agent_definitions\0all";
	my $stored = subs::agent_tool_get($uuid);
	my $old_list = [ {
		name      => 'sound_nudge',
		source    => $stored->{'spec'}{'source'},
		compiled  => $stored->{'spec'}{'compiled'},
		spec_hash => $stored->{'spec_hash'},
	} ];
	$SETTINGS{$def_key} = encode_json($old_list);
	my ($rehydrated) = grep { ($_->{'name'} // '') eq 'sound_nudge' }
		@{ subs::agent_tool_active_definitions() };
	is($rehydrated->{'words'}, 'nudge the volume',
		'the reader fills words from the merged row');
	is($rehydrated->{'desc'}, 'lower the volume a little',
		'and the desc');
	my $bindings = subs::agent_tool_active_bindings();
	ok(!scalar(grep { ($_->{'name'} // '') eq 'sound_nudge' } @{$bindings}),
		'the active bindings do not carry it');

	my $listed = subs::agent_tool_list({ kind => 'definition' });
	my ($listed_def) = grep { ($_->{'name'} // '') eq 'sound_nudge' } @{$listed};
	ok($listed_def && ref $listed_def->{'spec'} eq 'HASH'
		&& length($listed_def->{'spec'}{'source'}), 'the list carries the decoded source');

	# A definition still takes two presses: it cannot merge from proposed.
	my $second = subs::agent_tool_create({
		requested_by => 'guide', kind => 'definition', source => $tool_source,
	});
	ok($second->{'ok'}, 'a second definition is created');
	my $early = subs::agent_tool_merge($second->{'uuid'});
	is($early->{'error'}, 'bad_status', 'a definition waits for approval before it merges');

	my $disable = subs::agent_tool_disable($uuid);
	ok($disable->{'ok'}, 'a person disables the merged definition');
	$active = subs::agent_tool_active_definitions();
	ok(!scalar(grep { ($_->{'name'} // '') eq 'sound_nudge' } @{$active}),
		'a disabled definition leaves the active list');
	like(subs::agent_tool_get($uuid)->{'note'}, qr/disabled/, 'the row keeps a disabled note');

	# ---- request_tool classifies the request ------------------------------
	package FakeGuideController;
	sub new { return bless {}, shift }

	package main;

	my $source2 = '(define-capability (sound_nudge2)'
		. ' (words "nudge it more") (surfaces :guide)'
		. ' (does (app "sound" "set_target" (delta "-5"))))';
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', words => 'nudge it more',
		effect => 'lower the volume', source => $source2,
	});
	my ($defrow) = grep { ($_->{'name'} // '') eq 'sound_nudge2' } @{ $TABLES{'agent_tools'} || [] };
	ok($defrow, 'a compilable source is stored as a definition');
	is($defrow->{'kind'}, 'definition', 'the row kind is definition');
	is($defrow->{'status'}, 'merged', 'a Guide no-code definition is activated automatically');
	like($out, qr/jawncode capability definition/i, 'the answer names a jawncode definition');
	like($out, qr/active now/i, 'and says it is active');
	my ($active_def) = grep { ($_->{'name'} // '') eq 'sound_nudge2' }
		@{ subs::agent_tool_active_definitions() };
	ok($active_def, 'and the active definitions carry it');

	my $out2 = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', words => 'do a new thing',
		effect => 'a new thing', app => 'sound', do => 'not_declared',
	});
	my ($patchrow) = grep {
		($_->{'kind'} // '') eq 'patch' && ($_->{'name'} // '') eq 'a_new_thing'
	} @{ $TABLES{'agent_tools'} || [] };
	ok($patchrow, 'a request needing a new action falls back to the patch path');
	like($out2, qr/Coding agent/i, 'and the answer says the Coding agent will build it');

	my $out3 = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', words => 'set the volume to 25',
		effect => 'set the volume to 25', app => 'sound', do => 'set_target',
		params => { do => 'set_target', volume => '25' },
	});
	my ($bindrow) = grep { ($_->{'name'} // '') eq 'sound_set_target' } @{ $TABLES{'agent_tools'} || [] };
	ok($bindrow, 'a declared app action stays on the binding path');
	is($bindrow->{'kind'}, 'binding', 'and its kind is binding');
	is($bindrow->{'status'}, 'merged', 'a Guide binding is activated automatically');
	like($out3, qr/active now/i, 'and the answer says it is active');

	my $out4 = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', words => 'find my keys',
		effect => 'find my keys', app => 'find', params => { query => 'keys' },
	});
	my ($findrow) = grep { ($_->{'name'} // '') eq 'find_my_keys' } @{ $TABLES{'agent_tools'} || [] };
	ok($findrow, 'a request naming a live tool becomes a definition');
	is($findrow->{'kind'}, 'definition', 'without the Guide writing a source');
	is($findrow->{'status'}, 'merged', 'and a no-code definition activates automatically');
	like($out4, qr/definition/i, 'the answer names the definition');

	# ---- macro instantiation and the new-macro gate ----------------------
	my $macro_source = '(define-capability (mute_now)'
		. ' (words "mute it now") (surfaces :guide) (does (mute-here)))';
	my $instantiated = subs::agent_tool_definition_validate($macro_source);
	ok($instantiated->{'ok'}, 'a definition instantiates a house macro')
		or diag explain $instantiated->{'errors'};
	is($instantiated->{'compiled'}{'capability'}{'body'}[0]{'app'}, 'sound',
		'the macro expanded to the app action');
	is($instantiated->{'compiled'}{'capability'}{'body'}[0]{'params'}{'muted'}, '1',
		'and carried its parameter');

	my $author_source = '(defmacro (dim x) `(nudge-volume ,x))'
		. '(define-capability (dim_room) (words "dim the room") (surfaces :guide) (does (dim -5)))';
	my $gate = subs::agent_tool_definition_validate($author_source);
	ok(!$gate->{'ok'}, 'a source declaring a new macro is not a plain definition');
	ok(scalar(grep { $_ eq 'macro_authoring_requires_fingerprint' } @{ $gate->{'errors'} || [] }),
		'and the refusal names the fingerprint gate');
	my $unlocked = subs::agent_tool_definition_validate($author_source, fingerprint => 1);
	ok($unlocked->{'ok'}, 'the fingerprint path admits new-macro authoring')
		or diag explain $unlocked->{'errors'};
	ok($unlocked->{'compiled'}{'capability'}{'macro_authoring'},
		'and the compiled record carries the authoring marker');

	my $out5 = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', words => 'mute it now',
		effect => 'mute the sound', source => $macro_source,
	});
	my ($macrow) = grep { ($_->{'name'} // '') eq 'mute_now' } @{ $TABLES{'agent_tools'} || [] };
	ok($macrow, 'request_tool stores an instantiation as a definition');
	is($macrow->{'kind'}, 'definition', 'and its kind is definition');
	is($macrow->{'status'}, 'merged', 'and the compiled macro definition is active');
	like($out5, qr/jawncode capability definition/i, 'the answer names the definition');
}

done_testing();
