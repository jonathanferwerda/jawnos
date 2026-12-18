# tests-for: lib/JawnOS/Domain/JawncodeVm.pm lib/JawnOS/Domain/JawncodeTick.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm scripts/jawncode_tick.pl
# covers:    The scheduler entry point: a fixed local clock makes a daily item
#            due once, the claim in __president/jawncode_last_run is written
#            before execution and skips the next tick, a not-due item is
#            skipped, a write runs with resume, a compute item needs the
#            fingerprint, a failed write stops the list, a required slot with no
#            argument is reported, a malformed schedule is never fired, a
#            program's schedule is read from the program record, and a failed
#            read leaves a partial item fired with its claim retained.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);
use Mojo::JSON qw(decode_json);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part29.pm';

# Load the collaborators before the block below localizes them: a module that
# loads after the `local *...` would install its own sub over the mock.
subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_definition_validate
	capability_lang_compile capability_lang_hash
	setting_grabber setting_setter controller_builder
	private_reachable_now private_revealed compute_eval rightNow
	clock_zone_house clock_zone_adopt clothesline_current_place
);

package FakeController;
sub new { return bless {}, shift }

package main;

# America/New_York in December is UTC-5. A daily 09:00 is 14:00 UTC; 08:30
# local is 13:30 UTC. If the tick used the UTC reading, the 09:00 item would
# already be due at 13:30 UTC, which is what the local-time test pins.
my $LOCAL_0830 = timegm(0, 30, 13, 7, 11, 126) * 1000;
my $LOCAL_0930 = timegm(0, 30, 14, 7, 11, 126) * 1000;

my (@DEFS, @calls, @setter, @writes);
my $store = '';
my $reachable = 0;
my $revealed  = 0;
my %setting_values;
my $PLACE_HOME = 0;
my $place_reads = 0;

{
	local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
	local *subs::controller_builder = sub { return FakeController->new };
	local *subs::private_reachable_now = sub { return $reachable ? 1 : 0 };
	local *subs::private_revealed = sub { return $revealed ? 1 : 0 };
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		my $key = ($s->{'app'} // '') . '/' . ($s->{'setting'} // '');
		return 'America/New_York' if $key eq 'misc/clock_timezone';
		return $store if $key eq '__president/jawncode_last_run';
		return 'on' if $key eq '__president/guide_confirm';
		return $setting_values{$key} if exists $setting_values{$key};
		return undef;
	};
	local *subs::clothesline_current_place = sub {
		$place_reads++;
		return { lat => 40, lon => -74, home => ($PLACE_HOME ? 1 : 0) };
	};
	local *subs::setting_setter = sub {
		my ($s) = @_;
		my %copy = %{ $s || {} };
		push @setter, \%copy;
		my $key = ($copy{'app'} // '') . '/' . ($copy{'setting'} // '');
		if ($key eq '__president/jawncode_last_run') {
			$store = $copy{'value'} // '';
			push @writes, $store;
			return 1;
		}
		return 1;
	};
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { %{ $action || {} } };
		return { ok => 0, error => 'nope' }
			if $action && ((($action->{'do'} // '') eq 'now')
				|| (ref $action->{'params'} eq 'HASH'
					&& ($action->{'params'}{'volume'} // '') eq 'fail'));
		return { ok => 1, speech => 'did ' . (($action && $action->{'do'}) // 'it') };
	};
	local *Manager::app_action_pending_store = sub { return 'a' x 24 };
	local *Manager::media_unlock_device = sub { return 'dev-12345678' };
	local *Manager::guide_duration_ms = sub { return undef };
	local *Manager::guide_when_ms = sub { return 123456 };

	my $c = FakeController->new;

	sub make_def {
		my ($source, %opts) = @_;
		my $v = subs::agent_tool_definition_validate($source, %opts);
		die 'validate failed: ' . join(', ', @{ $v->{'errors'} || [] }) unless $v->{'ok'};
		return {
			name => $v->{'name'}, source => $v->{'source'},
			compiled => $v->{'compiled'}, spec_hash => $v->{'hash'},
		};
	}

	my $say = make_def('(define-capability (tick_say)'
		. ' (words "say the tick") (desc "say the tick") (surfaces :guide)'
		. ' (every (day "09:00")) (does (say "tick")))');

	my $later = make_def('(define-capability (tick_later)'
		. ' (words "say later") (desc "say later") (surfaces :guide)'
		. ' (every (day "10:00")) (does (say "later")))');

	my $write = make_def('(define-capability (tick_write)'
		. ' (words "set the volume") (desc "set the volume") (surfaces :guide)'
		. ' (every (day "09:00"))'
		. ' (does (say "okay") (app "sound" "set_target" (volume "low"))))');

	my $compute = make_def('(define-capability (tick_compute)'
		. ' (words "do math") (desc "do math") (surfaces :guide)'
		. ' (every (day "09:00")) (does (compute "1+1")))', fingerprint => 1);

	my $fail = make_def('(define-capability (tick_fail)'
		. ' (words "fail the tick") (desc "fail the tick") (surfaces :guide)'
		. ' (every (day "09:00"))'
		. ' (does (app "sound" "set_target" (volume "fail"))'
		. ' (app "sound" "set_target" (volume "low"))))',
		fingerprint => 1);

	my $read_fail = make_def('(define-capability (tick_readfail)'
		. ' (words "read then write") (desc "read then write") (surfaces :guide)'
		. ' (every (day "09:00"))'
		. ' (does (app "weather" "now")'
		. ' (app "sound" "set_target" (volume "low"))))');

	my $slot = make_def('(define-capability (tick_slot)'
		. ' (words "count a folder") (desc "count a folder") (surfaces :guide)'
		. ' (slots (folder string required))'
		. ' (every (day "09:00"))'
		. ' (does (app "email" "count" (folder $folder))))');

	my $place = make_def('(define-capability (tick_place)'
		. ' (words "say at home") (desc "say at home") (surfaces :guide)'
		. ' (when (place :home)) (every (day "09:00")) (does (say "home")))');

	my $setting = make_def('(define-capability (tick_setting)'
		. ' (words "say the switch") (desc "say the switch") (surfaces :guide)'
		. ' (when (setting "music" "play" :on)) (every (day "09:00")) (does (say "on")))');

	my $program = make_def('(define-capability (tick_one)'
		. ' (words "one") (desc "one") (surfaces :guide) (does (say "one")))'
		. '(program tick_program (every (day "09:00")) (call "tick_one"))');

	# A hand-built record the compiler would have refused. The tick must not
	# reach the executor for it; no schedule the VM cannot read is fired.
	my $bad = { %{$say} };
	my %bad_compiled = %{ $say->{'compiled'} };
	my %bad_cap = %{ $bad_compiled{'capability'} };
	$bad_cap{'schedule'} = { kind => 'fortnight', n => 2 };
	$bad_compiled{'capability'} = \%bad_cap;
	$bad->{'compiled'} = \%bad_compiled;
	$bad->{'name'} = 'tick_bad';

	# ---- the local clock, not UTC ----------------------------------------
	# 08:30 local has not reached 09:00 local; a UTC reading would have.
	@DEFS = ($say);
	$store = '';
	my $early = subs::jawncode_vm_tick(now => $LOCAL_0830, c => $c);
	ok($early->{'ok'}, 'the early tick is clean');
	is(scalar @{ $early->{'fired'} }, 0, 'a 09:00 local item is not due at 08:30 local');
	my ($early_skip) = grep { $_->{'name'} eq 'tick_say' } @{ $early->{'skipped'} };
	is($early_skip->{'reason'}, 'not_due', 'and says it is not due');

	# ---- due once, then the claim skips it -------------------------------
	@DEFS = ($say);
	$store = '';
	@writes = ();
	my $ran = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok($ran->{'ok'}, 'the tick at 09:30 local is clean');
	is(scalar @{ $ran->{'fired'} }, 1, 'the due item fired once');
	is($ran->{'fired'}[0]{'name'}, 'tick_say', 'and it is the scheduled item');
	ok($ran->{'fired'}[0]{'ok'}, 'and it ran');
	like($ran->{'fired'}[0]{'speech'} // '', qr/tick/, 'and its speech came back');
	my $saved = eval { decode_json($store) } || {};
	ok(($saved->{'tick_say'} // 0) > 0, 'the claim was written to jawncode_last_run');
	my $again = subs::jawncode_vm_tick(now => $LOCAL_0930 + 60000, c => $c);
	is(scalar @{ $again->{'fired'} }, 0, 'the next tick does not re-fire it');
	my ($again_skip) = grep { $_->{'name'} eq 'tick_say' } @{ $again->{'skipped'} };
	is($again_skip->{'reason'}, 'not_due', 'and reports it as not due');

	# ---- a not-due item is skipped ---------------------------------------
	@DEFS = ($later);
	$store = '';
	my $not_due = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	is(scalar @{ $not_due->{'fired'} }, 0, 'a 10:00 item is not due at 09:30');
	my ($later_skip) = grep { $_->{'name'} eq 'tick_later' } @{ $not_due->{'skipped'} };
	is($later_skip->{'reason'}, 'not_due', 'the not-due item is skipped');

	# ---- a write runs with resume ----------------------------------------
	@DEFS = ($write);
	$store = '';
	@calls = ();
	my $wrote = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok($wrote->{'ok'}, 'the write tick is clean');
	ok($wrote->{'fired'}[0]{'ok'}, 'the write definition ran without a confirmation');
	is(scalar @calls, 1, 'its app step ran once');
	is($calls[0]{'do'}, 'set_target', 'and named the declared action');
	is($calls[0]{'params'}{'volume'}, 'low', 'with the bound literal');
	my $wrote_saved = eval { decode_json($store) } || {};
	ok(($wrote_saved->{'tick_write'} // 0) > 0, 'the write item was claimed');

	# ---- compute needs the fingerprint -----------------------------------
	@DEFS = ($compute);
	$store = '';
	$reachable = 0;
	$revealed  = 0;
	my $locked = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	is(scalar @{ $locked->{'fired'} }, 1, 'the compute item was attempted');
	ok(!$locked->{'fired'}[0]{'ok'}, 'and refused without the unlock');
	like($locked->{'fired'}[0]{'error'} // '', qr/fingerprint/, 'the refusal names the fingerprint');
	my $locked_saved = eval { decode_json($store) } || {};
	ok(!exists $locked_saved->{'tick_compute'}, 'nothing was claimed for a pre-execution refusal');

	$reachable = 1;
	$revealed  = 1;
	my $unlocked = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok($unlocked->{'ok'}, 'the unlocked tick is clean');
	ok($unlocked->{'fired'}[0]{'ok'}, 'the compute item runs with the fingerprint');
	is($unlocked->{'fired'}[0]{'speech'}, '2', 'and its value is spoken');

	# ---- a failed write stops the list -----------------------------------
	@DEFS = ($fail);
	$store = '';
	@calls = ();
	$reachable = 1;
	$revealed  = 1;
	my $failed = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok(!$failed->{'ok'}, 'the failed tick reports an error');
	ok(!$failed->{'fired'}[0]{'ok'}, 'the item did not run');
	like($failed->{'fired'}[0]{'error'} // '', qr/Step 1/, 'the failure names the step');
	is(scalar @calls, 1, 'the later step never ran (only the failed write did)');
	my $failed_saved = eval { decode_json($store) } || {};
	ok(!exists $failed_saved->{'tick_fail'}, 'a first-step failure releases the claim');

	# ---- a failed read keeps the item and its claim ----------------------
	@DEFS = ($read_fail);
	$store = '';
	@calls = ();
	$reachable = 1;
	$revealed  = 1;
	my $partial = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok($partial->{'ok'}, 'a failed read leaves the tick clean');
	ok($partial->{'fired'}[0]{'ok'}, 'the item is reported fired ok');
	like($partial->{'fired'}[0]{'speech'} // '', qr/I could not/,
		'its speech names the failed read');
	like($partial->{'fired'}[0]{'speech'} // '', qr/did set_target/,
		'and carries the later step\'s answer');
	is(scalar @calls, 2, 'the later write step still ran');
	my $partial_saved = eval { decode_json($store) } || {};
	ok(($partial_saved->{'tick_readfail'} // 0) > 0, 'the partial run keeps its claim');

	# ---- a required slot with no argument is reported --------------------
	@DEFS = ($slot);
	$store = '';
	@calls = ();
	my $missing = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	is(scalar @{ $missing->{'fired'} }, 0, 'a required-slot item is not fired');
	my ($missing_skip) = grep { $_->{'name'} eq 'tick_slot' } @{ $missing->{'skipped'} };
	like($missing_skip->{'reason'} // '', qr/^missing_slot:folder/, 'the skip names the unbound slot');
	my ($missing_error) = grep { $_->{'name'} eq 'tick_slot' } @{ $missing->{'errors'} };
	like($missing_error->{'error'} // '', qr/folder/, 'the error names the slot');
	is(scalar @calls, 0, 'and nothing ran');
	ok(!$missing->{'ok'}, 'the tick reports the slot problem');

	# ---- a malformed schedule is not fired -------------------------------
	@DEFS = ($bad);
	$store = '';
	my $malformed = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	is(scalar @{ $malformed->{'fired'} }, 0, 'a malformed schedule is never fired');
	my ($bad_skip) = grep { $_->{'name'} eq 'tick_bad' } @{ $malformed->{'skipped'} };
	is($bad_skip->{'reason'}, 'bad_schedule', 'and is reported as a bad schedule');
	ok(!$malformed->{'ok'}, 'the tick reports the malformed record');

	# ---- conditions get the caller's context -----------------------------
	@DEFS = ($place);
	$store = '';
	my $away = subs::jawncode_vm_tick(now => $LOCAL_0930, place => 'away', c => $c);
	is(scalar @{ $away->{'fired'} }, 0, 'a place:home item is not due away from home');
	my $home = subs::jawncode_vm_tick(now => $LOCAL_0930, place => 'home', c => $c);
	is(scalar @{ $home->{'fired'} }, 1, 'and is due at home');

	# ---- the cadence gathers the place and only the settings named -------
	# A place-gated definition fires at home and not away when the context comes
	# from the same reader the cadence uses, not from an argument.
	@DEFS = ($place);
	$store = '';
	$PLACE_HOME = 0;
	$place_reads = 0;
	my $ctx_away = subs::jawncode_tick_context($LOCAL_0930, \@DEFS);
	is($ctx_away->{'place'}, 'away', 'the cadence context reads away from home');
	is($place_reads, 1, 'the place reader runs for a place condition');
	my $gathered_away = subs::jawncode_vm_tick(now => $LOCAL_0930, %{$ctx_away}, c => $c);
	is(scalar @{ $gathered_away->{'fired'} }, 0, 'a place:home item gathered away does not fire');

	$store = '';
	$PLACE_HOME = 1;
	my $ctx_home = subs::jawncode_tick_context($LOCAL_0930, \@DEFS);
	is($ctx_home->{'place'}, 'home', 'the cadence context reads home at the house plate');
	my $gathered_home = subs::jawncode_vm_tick(now => $LOCAL_0930, %{$ctx_home}, c => $c);
	is(scalar @{ $gathered_home->{'fired'} }, 1, 'and the gathered context fires it at home');

	# A setting-gated definition asks for exactly its named setting, and fires
	# only while that setting is on.
	@DEFS = ($setting);
	$store = '';
	$place_reads = 0;
	$setting_values{'music/play'} = 'off';
	my $ctx_off = subs::jawncode_tick_context($LOCAL_0930, \@DEFS);
	is_deeply([ sort keys %{ $ctx_off->{'app_state'} } ], ['music/play'],
		'the context fetches only the setting a condition names');
	is($ctx_off->{'app_state'}{'music/play'}, 'off', 'and keeps the fetched value');
	is($place_reads, 0, 'no place read when no definition names place');
	my $setting_off = subs::jawncode_vm_tick(now => $LOCAL_0930, %{$ctx_off}, c => $c);
	is(scalar @{ $setting_off->{'fired'} }, 0, 'a setting-gated item does not fire while it is off');

	$store = '';
	$setting_values{'music/play'} = 'on';
	my $ctx_on = subs::jawncode_tick_context($LOCAL_0930, \@DEFS);
	my $setting_on = subs::jawncode_vm_tick(now => $LOCAL_0930, %{$ctx_on}, c => $c);
	is(scalar @{ $setting_on->{'fired'} }, 1, 'and fires once its setting is on');
	is($setting_on->{'fired'}[0]{'name'}, 'tick_setting', 'the setting-gated item is the one that fired');

	# ---- a program's schedule is read from the program record ------------
	@DEFS = ($program);
	$store = '';
	my $prog = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok($prog->{'ok'}, 'the program tick is clean');
	is($prog->{'fired'}[0]{'name'}, 'tick_program', 'the program fired by its own name');
	like($prog->{'fired'}[0]{'speech'} // '', qr/one/, 'and ran its supporting capability');

	# ---- loader registration and the result shape ------------------------
	ok(subs::provides('jawncode_vm_tick'), 'the tick is registered in the domain loader');
	ok(subs::provides('jawncode_vm_due'), 'the VM due function is still registered');
	my $shape = subs::jawncode_vm_tick(now => $LOCAL_0930, c => $c);
	ok(exists $shape->{'ok'} && exists $shape->{'now'}
		&& ref $shape->{'fired'} eq 'ARRAY'
		&& ref $shape->{'skipped'} eq 'ARRAY'
		&& ref $shape->{'errors'} eq 'ARRAY',
		'the tick returns ok, now, fired, skipped and errors');
	is($shape->{'now'}, $LOCAL_0930, 'now is the instant the caller supplied');
}

# ---- the script is the cron entry point -------------------------------
sub run_script {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, root() . '/scripts/jawncode_tick.pl', @args);
	close $in;
	my $stdout = do { local $/; <$out> };
	my $stderr = do { local $/; <$err> };
	waitpid($pid, 0);
	my $rc = $? >> 8;
	return ($rc, (defined $stdout ? $stdout : '') . (defined $stderr ? $stderr : ''));
}

my ($help_rc, $help_out) = run_script('--help');
is($help_rc, 0, 'jawncode_tick.pl --help exits 0');
like($help_out, qr/usage: jawncode_tick/, 'and prints its usage');

my ($bad_rc) = run_script('--now', 'not-a-time');
is($bad_rc, 2, 'a bad --now is a usage error');

done_testing();
