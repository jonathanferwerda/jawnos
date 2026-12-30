#!/usr/bin/perl
# tests-for: perl/utility_jobs.pl docs/rust-utility-controller.md
# covers:    Slice F2 — the opt-in cutover seam that lets utility_runner
#            consult the Rust core (jawn-utility) behind misc/utility_rust_core
#            or JAWNOS_UTILITY_RUST. Flag off keeps the Perl path; flag on with
#            a stub binary selects the same due jobs and copies apply-run
#            stamps; a missing or failing binary falls back to Perl.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Cwd qw(getcwd);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);
use JawnOSTest;

{
	package T2314Log;
	sub info  { push @{$_[0]{'store'}}, $_[1]; return 1 }
	sub error { push @{$_[0]{'store'}}, $_[1]; return 1 }
}

my $root = root();
require "$root/perl/utility_jobs.pl";
my $src = read_file("$root/perl/utility_jobs.pl");
my ($pkg) = $src =~ /^package\s+([A-Za-z_]\w*);/m;
ok($pkg, "found the utility package ($pkg)");

sub enabled_call { no strict 'refs'; return &{"${pkg}::utility_rust_enabled"}(); }
sub bin_call     { no strict 'refs'; return &{"${pkg}::utility_rust_bin"}(); }
sub call_call    { no strict 'refs'; return &{"${pkg}::utility_rust_call"}(@_); }
sub plan_call    { no strict 'refs'; return &{"${pkg}::utility_rust_plan"}(@_); }
sub apply_call   { no strict 'refs'; return &{"${pkg}::utility_rust_apply_run"}(@_); }
sub runner_call  { no strict 'refs'; return &{"${pkg}::utility_runner"}(); }

# --- the flag: setting misc/utility_rust_core (with a database) or env ------
{
	local $ENV{'JAWNOS_UTILITY_RUST'};
	delete $ENV{'JAWNOS_UTILITY_RUST'};
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	is(enabled_call(), 0, 'flag off: no env and no database is disabled');

	local *subs::database_grabber = sub { return (1, 'db', 'sql') };
	my $seen;
	local *subs::setting_grabber = sub { $seen = $_[0]; return '' };
	is(enabled_call(), 0, 'flag off: an empty setting is disabled');
	is($seen->{'app'}, 'misc', 'the setting is read from misc');
	is($seen->{'setting'}, 'utility_rust_core', 'and pins misc/utility_rust_core');

	for my $val ('on', '1', 'yes', 'true', 'ON') {
		local *subs::setting_grabber = sub { return $val };
		is(enabled_call(), 1, "setting '$val' is truthy");
	}
	for my $val ('', '0', 'off', 'no', 'false') {
		local *subs::setting_grabber = sub { return $val };
		is(enabled_call(), 0, "setting '$val' is not truthy");
	}

	local *subs::database_grabber = sub { return (undef, undef, undef) };
	for my $val ('1', 'on', 'yes', 'ON') {
		local $ENV{'JAWNOS_UTILITY_RUST'} = $val;
		is(enabled_call(), 1, "env JAWNOS_UTILITY_RUST=$val enables without a database");
	}
	for my $val ('0', 'no', '') {
		local $ENV{'JAWNOS_UTILITY_RUST'} = $val;
		is(enabled_call(), 0, "env JAWNOS_UTILITY_RUST='$val' does not enable");
	}
}

# --- binary resolution ------------------------------------------------------
{
	local $ENV{'JAWNOS_UTILITY_BIN'} = '/no/such/jawn-utility';
	is(bin_call(), '/no/such/jawn-utility', 'JAWNOS_UTILITY_BIN wins when set');

	local $ENV{'JAWNOS_UTILITY_BIN'};
	delete $ENV{'JAWNOS_UTILITY_BIN'};
	my $orig = getcwd();
	my $tmp = tempdir(CLEANUP => 1);
	chdir $tmp or die "chdir $tmp: $!";
	is(bin_call(), undef, 'no default binary resolves to undef');
	make_path("$tmp/engine/target/debug");
	write_file("$tmp/engine/target/debug/jawn-utility", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$tmp/engine/target/debug/jawn-utility";
	is(bin_call(), 'engine/target/debug/jawn-utility', 'the debug engine binary resolves');
	make_path("$tmp/engine/target/release");
	write_file("$tmp/engine/target/release/jawn-utility", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$tmp/engine/target/release/jawn-utility";
	is(bin_call(), 'engine/target/release/jawn-utility', 'the release binary is preferred to debug');
	make_path("$tmp/perl/jawn-utility");
	write_file("$tmp/perl/jawn-utility/jawn-utility", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$tmp/perl/jawn-utility/jawn-utility";
	is(bin_call(), 'perl/jawn-utility/jawn-utility', 'the staged perl binary is preferred');
	chdir $orig or die "chdir $orig: $!";
}

# --- helpers ----------------------------------------------------------------
sub make_row {
	my ($ran) = @_;
	my $bump = sub {
		my ($name) = @_;
		return sub { $ran->{$name}++; return "$name did work" };
	};
	return {
		alpha   => { toggle => 'on',  interval => 60, last_run => 0, subroutine => $bump->('alpha') },
		beta    => { toggle => 'on',  interval => 30, last_run => 0, subroutine => $bump->('beta') },
		gamma   => { toggle => 'off', interval => 30, last_run => 0, subroutine => $bump->('gamma') },
		delta   => { toggle => 'on',  interval => 0,  last_run => 0, subroutine => $bump->('delta') },
		epsilon => { toggle => 'on',  interval => 45, last_run => 0, subroutine => $bump->('epsilon') },
	};
}

sub reference_plan {
	my ($row, $now, $cap) = @_;
	my (@jobs, @selected, @pending);
	foreach my $t (sort keys %{$row}) {
		next if $t =~ /^__/;
		my $u = $row->{$t};
		next unless ref $u eq 'HASH';
		my $eff = subs::batch_interval($row, $t);
		$eff = ($u->{'interval'} || 0) unless defined $eff;
		my $period = $eff * 1000;
		my $anchor = $u->{'last_run'} || 0;
		$anchor = $u->{'last_attempt'} if ($u->{'last_attempt'} || 0) > $anchor;
		my $due_ms = $eff > 0 ? ($anchor ? (int($anchor / $period) + 1) * $period : $now) : $now;
		my $due = $eff > 0 && $now >= $due_ms;
		push @jobs, {
			name => $t, effective_seconds => $eff, due_ms => $due_ms,
			due => $due ? JSON::PP::true : JSON::PP::false,
		};
		next unless $due && ($u->{'toggle'} // '') eq 'on' && $u->{'subroutine'};
		if (@selected < $cap) { push @selected, $t } else { push @pending, $t }
	}
	return { jobs => \@jobs, selected => \@selected, pending => \@pending };
}

# --- a stub jawn-utility: emits fixture plan JSON, stamps apply-run --------
my $stub_dir = tempdir(CLEANUP => 1);
my $stub = "$stub_dir/jawn-utility";
my $stub_src = <<'STUB';
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP qw(decode_json encode_json);
local $/;
my $in = <STDIN>;
my $req = (defined $in && length $in) ? decode_json($in) : {};
my $mode = $ARGV[0] // 'plan';
if (my $calls = $ENV{'JAWNOS_TEST_CALLS'}) {
	open my $c, '>>', $calls or die $!;
	print {$c} $mode, "\n";
	close $c;
}
if ($mode eq 'plan') {
	open my $f, '<', $ENV{'JAWNOS_TEST_PLAN'} or exit 3;
	local $/;
	my $txt = <$f>;
	print $txt;
	exit 0;
}
if ($mode eq 'apply-run') {
	my $job = ref $req->{'job'} eq 'HASH' ? $req->{'job'} : {};
	my $run = ref $req->{'run'} eq 'HASH' ? $req->{'run'} : {};
	my %stamp = (
		last_attempt  => 11111,
		last_runtime  => 333,
		last_cpu      => 444,
		last_runtimes => [333],
		last_cpus     => [444],
		runtime_avg   => 424242,
		cpu_avg       => 555,
	);
	if ($run->{'success'}) {
		$stamp{'last_run'} = 22222;
		$stamp{'last_effect'} = 'rust stamped';
	}
	$job->{$_} = $stamp{$_} for keys %stamp;
	print encode_json($job);
	exit 0;
}
exit 2;
STUB
write_file($stub, $stub_src);
chmod 0755, $stub;

my $bad = "$stub_dir/jawn-utility-bad";
write_file($bad, "#!/bin/sh\nif [ -n \"\$JAWNOS_TEST_CALLS\" ]; then echo plan >> \"\$JAWNOS_TEST_CALLS\"; fi\nexit 2\n");
chmod 0755, $bad;

# --- run utility_runner with the whole tick's subs stubbed ------------------
my $fakehome = tempdir(CLEANUP => 1);
make_path("$fakehome/.president");
my $logs = [];
my $logger = bless { store => $logs }, 'T2314Log';

{
	no strict 'refs';
	my $NOW = 1_800_000_000_000;

	local *subs::rightNow = sub { return $NOW };
	local *subs::power_phone_saver_active = sub { return 0 };
	local *subs::home = sub { my ($p) = @_; $p =~ s{^~}{$fakehome}; return $p };
	local *subs::sync_update_interval_get = sub { return 0 };
	local *subs::navigation_pace = sub { return 0 };
	local *subs::cache_get = sub { return 0 };
	local *subs::cache_set = sub { return 1 };
	local *subs::subprocessor_heartbeat = sub { return 1 };
	local *subs::utility_cost_note = sub { return '' };
	local *subs::subprocessor = sub { return 1 };
	local *subs::sync_digest_map = sub { return {} };
	local *subs::wake_hold_touch = sub { return 1 };
	local *subs::remote_available_announce = sub { return 1 };
	local *subs::utility_bare_jobs = sub { return [] };
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	local *subs::setting_grabber = sub { return '' };

	${"${pkg}::log"} = $logger;
	${"${pkg}::utility_pass_cap"} = 2;
	$gb::utility_functions_watcher = 1;
	$gb::utility_bare_checked = 1;
	$gb::announced_beat = 0;

	my $reset = sub {
		${"${pkg}::utility_boot_at"} = undef;
		${"${pkg}::utility_rust_noted"} = 0;
		%{"${pkg}::utility_slots"} = ();
		$gb::utility_tick_n = 0;
		@{$logs} = ();
	};

	# Flag off: the Perl path runs, and the binary is never invoked.
	my $off_calls = "$stub_dir/off-calls.log";
	unlink $off_calls;
	local $ENV{'JAWNOS_UTILITY_RUST'};
	delete $ENV{'JAWNOS_UTILITY_RUST'};
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	local $ENV{'JAWNOS_TEST_CALLS'} = $off_calls;
	local $ENV{'JAWNOS_TEST_PLAN'} = "$stub_dir/plan-off.json";
	$reset->();
	my $ran_off = {};
	$gb::timeouts = make_row($ran_off);
	runner_call();
	is_deeply([ sort keys %{$ran_off} ], ['alpha', 'beta'],
		'flag off: the Perl path runs the due jobs alpha and beta');
	ok(!-e $off_calls, 'flag off never invokes the Rust binary');
	ok(!exists $gb::timeouts->{'gamma'}{'last_attempt'}, 'a switched-off job is not attempted');
	isnt(($gb::timeouts->{'alpha'}{'runtime_avg'} // 0), 424242, 'flag off keeps the Perl run stamps');

	# Flag on with the stub: the same due jobs, with the Rust run stamps.
	my $plan_path = "$stub_dir/plan.json";
	my $ref = reference_plan(make_row({}), $NOW, 2);
	write_file($plan_path, encode_json($ref));
	is_deeply($ref->{'selected'}, ['alpha', 'beta'], 'the fixture selects alpha and beta');
	is_deeply($ref->{'pending'}, ['epsilon'], 'and leaves epsilon pending');

	my $on_calls = "$stub_dir/on-calls.log";
	unlink $on_calls;
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	local $ENV{'JAWNOS_TEST_CALLS'} = $on_calls;
	local $ENV{'JAWNOS_TEST_PLAN'} = $plan_path;
	$reset->();
	my $ran_on = {};
	my $row_on = make_row($ran_on);
	$gb::timeouts = $row_on;
	runner_call();
	is_deeply([ sort keys %{$ran_on} ], ['alpha', 'beta'],
		'flag on with the stub selects the same due jobs as the Perl path');
	ok(!$ran_on->{'epsilon'}, 'a pending job is not started past the cap');
	my $alpha = $row_on->{'alpha'};
	is($alpha->{'last_attempt'}, 11111, 'apply-run last_attempt copied back');
	is($alpha->{'last_run'}, 22222, 'apply-run last_run copied back');
	is($alpha->{'last_runtime'}, 333, 'apply-run last_runtime copied back');
	is($alpha->{'last_cpu'}, 444, 'apply-run last_cpu copied back');
	is_deeply($alpha->{'last_runtimes'}, [333], 'apply-run last_runtimes copied back');
	is_deeply($alpha->{'last_cpus'}, [444], 'apply-run last_cpus copied back');
	is($alpha->{'runtime_avg'}, 424242, 'apply-run runtime_avg copied back');
	is($alpha->{'cpu_avg'}, 555, 'apply-run cpu_avg copied back');
	is($alpha->{'last_effect'}, 'rust stamped', 'apply-run last_effect copied back');
	my $calls = (-e $on_calls) ? read_file($on_calls) : '';
	like($calls, qr/^plan$/m, 'the runner asked the Rust core to plan');
	like($calls, qr/^apply-run$/m, 'and to stamp each finished run');

	# A missing binary falls back to the Perl loop, logging once.
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = '/no/such/jawn-utility';
	local $ENV{'JAWNOS_TEST_CALLS'} = "$stub_dir/missing-calls.log";
	$reset->();
	my $ran_missing = {};
	my $row_missing = make_row($ran_missing);
	$gb::timeouts = $row_missing;
	runner_call();
	is_deeply([ sort keys %{$ran_missing} ], ['alpha', 'beta'],
		'a missing binary falls back to the Perl loop and still runs the due jobs');
	isnt(($row_missing->{'alpha'}{'runtime_avg'} // 0), 424242, 'the fallback keeps the Perl run stamps');
	like(join("\n", @{$logs}),
		qr/utility rust core: plan failed or is missing; using the Perl schedule/,
		'the fallback is logged once');

	# A failing binary falls back too and never stops a job.
	my $bad_calls = "$stub_dir/bad-calls.log";
	unlink $bad_calls;
	local $ENV{'JAWNOS_UTILITY_BIN'} = $bad;
	local $ENV{'JAWNOS_TEST_CALLS'} = $bad_calls;
	$reset->();
	my $ran_bad = {};
	my $row_bad = make_row($ran_bad);
	$gb::timeouts = $row_bad;
	runner_call();
	is_deeply([ sort keys %{$ran_bad} ], ['alpha', 'beta'],
		'a failing binary falls back to the Perl loop without stopping a job');
	isnt(($row_bad->{'alpha'}{'runtime_avg'} // 0), 424242, 'the failing core leaves the Perl run stamps');
	like(read_file($bad_calls), qr/^plan$/m, 'the failing binary was actually tried');
}

done_testing();
