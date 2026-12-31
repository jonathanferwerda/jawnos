#!/usr/bin/perl
# tests-for: perl/utility_jobs.pl docs/rust-utility-controller.md
# covers:    Slice F8 — the Perl bridge client: one persistent `jawn-utility
#            bridge` child (same pid) serving plan and apply-run request lines;
#            flag off spawns no child and uses the Perl path; a bridge that dies
#            mid-session falls back to the single-shot exec and the next call
#            still works; responses are parsed.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);
use JawnOSTest;

{
	package T2317Log;
	sub info  { push @{$_[0]{'store'}}, $_[1]; return 1 }
	sub error { push @{$_[0]{'store'}}, $_[1]; return 1 }
}

my $root = root();
require "$root/perl/utility_jobs.pl";
my $src = read_file("$root/perl/utility_jobs.pl");
my ($pkg) = $src =~ /^package\s+([A-Za-z_]\w*);/m;
ok($pkg, "found the utility package ($pkg)");

sub rust_call   { no strict 'refs'; return &{"${pkg}::utility_rust_call"}(@_); }
sub bridge_close { no strict 'refs'; return &{"${pkg}::utility_rust_bridge_close"}(); }
sub runner_call { no strict 'refs'; return &{"${pkg}::utility_runner"}(); }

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

# A stub that speaks both the bridge line protocol (mode "bridge") and the
# single-shot CLI (argv[1] = mode), logging "<bridge|single> <pid> <mode>".
my $stub_dir = tempdir(CLEANUP => 1);
my $stub = "$stub_dir/jawn-utility";
my $stub_src = <<'STUB';
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP qw(decode_json encode_json);
$| = 1;
my $mode = $ARGV[0] // '';
my $calls = $ENV{'JAWNOS_TEST_CALLS'};
my $plan_path = $ENV{'JAWNOS_TEST_PLAN'};
my $broken = $ENV{'JAWNOS_TEST_BRIDGE_BROKEN'};
sub logline {
	my ($kind, $m) = @_;
	return unless $calls;
	open my $c, '>>', $calls or die $!;
	print {$c} "$kind $$ $m\n";
	close $c;
}
sub respond {
	my ($m, $req) = @_;
	if ($m eq 'schedule') {
		return encode_json({ ok => JSON::PP::true, key => ($req->{'key'} // 'k'), jobs => 1 });
	}
	if ($m eq 'due') {
		open my $f, '<', $plan_path or exit 3;
		my $txt = do { local $/; <$f> };
		close $f;
		my $p = eval { decode_json($txt) } || {};
		my (@eff, @due);
		for my $j (@{$p->{'jobs'} || []}) {
			push @eff, [ $j->{'name'}, int(($j->{'effective_seconds'} || 0) * 1000 + 0.5) ];
			push @due, [ $j->{'name'}, $j->{'due_ms'} || 0 ];
		}
		return encode_json({ ok => JSON::PP::true, eff => \@eff, due => \@due });
	}
	if ($m eq 'plan') {
		open my $f, '<', $plan_path or exit 3;
		my $txt = do { local $/; <$f> };
		return $txt;
	}
	if ($m eq 'apply-run') {
		my $job = (ref $req eq 'HASH' && ref $req->{'job'} eq 'HASH') ? $req->{'job'} : {};
		my $run = (ref $req eq 'HASH' && ref $req->{'run'} eq 'HASH') ? $req->{'run'} : {};
		my %stamp = (
			last_attempt  => 11111, last_runtime => 333, last_cpu => 444,
			last_runtimes => [333], last_cpus => [444],
			runtime_avg   => 424242, cpu_avg => 555,
		);
		if ($run->{'success'}) { $stamp{'last_run'} = 22222; $stamp{'last_effect'} = 'rust stamped'; }
		$job->{$_} = $stamp{$_} for keys %stamp;
		return encode_json($job);
	}
	if ($m eq 'window') {
		my $new = (ref $req eq 'HASH') ? ($req->{'new'} // 0) : 0;
		return encode_json({ window => [$new], average => $new });
	}
	return encode_json({ ok => JSON::PP::true, mode => $m });
}
if ($mode eq 'bridge' || $mode eq '--bridge') {
	exit 3 if $broken && -e $broken;
	my $served = 0;
	while (defined(my $line = <STDIN>)) {
		next if $line =~ /^\s*$/;
		my $req = eval { decode_json($line) };
		my $m = (ref $req eq 'HASH' && $req->{'mode'}) ? $req->{'mode'} : 'plan';
		logline('bridge', $m);
		print respond($m, $req), "\n";
		$served++;
		if ($ENV{'JAWNOS_TEST_BRIDGE_ONCE'} && $served >= 1) {
			if ($broken) { open my $b, '>', $broken; print {$b} "1\n"; close $b; }
			exit 0;
		}
	}
	exit 0;
}
my $in = do { local $/; <STDIN> };
my $req = (defined $in && length $in) ? eval { decode_json($in) } : {};
logline('single', $mode);
print respond($mode, ref $req eq 'HASH' ? $req : {}), "\n";
exit 0;
STUB
write_file($stub, $stub_src);
chmod 0755, $stub;

# --- run utility_runner with the tick's subs stubbed ------------------------
my $fakehome = tempdir(CLEANUP => 1);
make_path("$fakehome/.president");
my $logs = [];
my $logger = bless { store => $logs }, 'T2317Log';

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
		${"${pkg}::utility_rust_bridge_off"} = 0;
		${"${pkg}::utility_rust_bridge_noted"} = 0;
		%{"${pkg}::utility_slots"} = ();
		bridge_close();
		$gb::utility_tick_n = 0;
		@{$logs} = ();
	};

	# Flag off: the Perl path runs and no child is spawned.
	my $off_log = "$stub_dir/off-calls.log";
	unlink $off_log;
	local $ENV{'JAWNOS_UTILITY_RUST'};
	delete $ENV{'JAWNOS_UTILITY_RUST'};
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	local $ENV{'JAWNOS_TEST_CALLS'} = $off_log;
	$reset->();
	my $ran_off = {};
	$gb::timeouts = make_row($ran_off);
	runner_call();
	is_deeply([ sort keys %{$ran_off} ], ['alpha', 'beta'],
		'flag off: the Perl path runs the due jobs alpha and beta');
	ok(!-e $off_log, 'flag off spawns no bridge or single-shot child');
	is(scalar(keys %{"${pkg}::utility_rust_bridge"}), 0, 'flag off leaves no bridge handle');

	# Flag on: the compact tick (schedule + due) and both apply-runs go over ONE
	# child, its responses parsed.
	my $plan_path = "$stub_dir/plan.json";
	my $ref = reference_plan(make_row({}), $NOW, 2);
	write_file($plan_path, encode_json($ref));
	is_deeply($ref->{'selected'}, ['alpha', 'beta'], 'the fixture selects alpha and beta');

	my $on_log = "$stub_dir/on-calls.log";
	unlink $on_log;
	my $broken = "$stub_dir/bridge-broken";
	unlink $broken;
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	local $ENV{'JAWNOS_TEST_CALLS'} = $on_log;
	local $ENV{'JAWNOS_TEST_PLAN'} = $plan_path;
	delete $ENV{'JAWNOS_TEST_BRIDGE_ONCE'};
	local $ENV{'JAWNOS_TEST_BRIDGE_BROKEN'} = $broken;
	$reset->();
	my $ran_on = {};
	my $row_on = make_row($ran_on);
	$gb::timeouts = $row_on;
	runner_call();
	is_deeply([ sort keys %{$ran_on} ], ['alpha', 'beta'],
		'flag on serves the same due jobs over the bridge');
	is($row_on->{'alpha'}{'runtime_avg'}, 424242, 'the bridged apply-run response is parsed and copied back');
	my @on_lines = grep { length } split /\n/, (-e $on_log ? read_file($on_log) : '');
	my @on_parsed = map { [ split / /, $_ ] } @on_lines;
	is(scalar(@on_parsed), 4, 'schedule + due + two compact apply-runs were served');
	is_deeply([ map { $_->[0] } @on_parsed ], ['bridge', 'bridge', 'bridge', 'bridge'],
		'all four requests went over the bridge, not single-shot');
	is_deeply([ map { $_->[2] } @on_parsed ], ['schedule', 'due', 'apply-run', 'apply-run'],
		'schedule the row, due this tick, then apply-run for each finished job');
	ok(scalar(keys %{ +{ map { $_->[1] => 1 } @on_parsed } }) == 1,
		'all four used the same bridge child pid (one exec, reused)');

	# A bridge that dies mid-session falls back to single-shot; the next call works.
	my $die_log = "$stub_dir/die-calls.log";
	unlink $die_log;
	local $ENV{'JAWNOS_TEST_CALLS'} = $die_log;
	local $ENV{'JAWNOS_TEST_BRIDGE_ONCE'} = '1';
	$reset->();
	my $first = rust_call('window', { samples => [], new => 50 });
	is($first && $first->{'average'}, 50, 'the first call is answered by the bridge');
	my $second = rust_call('window', { samples => [], new => 7 });
	is($second && $second->{'average'}, 7, 'a dead bridge falls back and the call still answers');
	my $third = rust_call('window', { samples => [], new => 9 });
	is($third && $third->{'average'}, 9, 'the next call after the fallback works too');
	my @die_lines = grep { length } split /\n/, (-e $die_log ? read_file($die_log) : '');
	my @die_parsed = map { [ split / /, $_ ] } @die_lines;
	is($die_parsed[0][0], 'bridge', 'the first answer came from the bridge');
	ok(scalar(grep { $_->[0] eq 'single' } @die_parsed) >= 2,
		'after the bridge died the calls went single-shot');
	like(join("\n", @{$logs}),
		qr/utility rust core: bridge failed; falling back to the single-shot exec/,
		'the bridge fallback is noted once');
}

done_testing();
