#!/usr/bin/perl
# tests-for: perl/utility_jobs.pl engine/crates/jawn-utility/src/lib.rs docs/rust-utility-controller.md
# covers:    the Rust controller cutover behaves exactly like the Perl
#            controller for every utility job: the planner over all 34 default
#            jobs under the caller-policy variants, the settings migrations and
#            status (adopt), the runner's tick (selection, gate-verdict refund,
#            stamps, slots) flag off vs flag on with the real jawn-utility
#            binary, and the measured plan cost (Perl reference vs the bridged
#            Rust plan) printed as diagnostics.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);
use Time::HiRes ();
use JawnOSTest;

{
	package T2319Log;
	sub info  { push @{$_[0]{'store'}}, $_[1]; return 1 }
	sub error { push @{$_[0]{'store'}}, $_[1]; return 1 }
}

my $CANON = JSON::PP->new->canonical->allow_nonref;

my $root = root();
require "$root/perl/utility_jobs.pl";
require "$root/lib/JawnOS/Domain/Render.pm";
my $src = read_file("$root/perl/utility_jobs.pl");
my ($pkg) = $src =~ /^package\s+([A-Za-z_]\w*);/m;
ok($pkg, "found the utility package ($pkg)");

sub rust_bin_call { no strict 'refs'; return &{"${pkg}::utility_rust_bin"}() }
sub rust_call     { no strict 'refs'; return &{"${pkg}::utility_rust_call"}(@_) }
sub adopt_row     { no strict 'refs'; return &{"${pkg}::utility_rust_adopt_row"}(@_) }
sub bridge_close  { no strict 'refs'; return &{"${pkg}::utility_rust_bridge_close"}() }
sub runner_call   { no strict 'refs'; return &{"${pkg}::utility_runner"}() }

# Every default utility job name in gb.pl's $timeouts table.
my $gb_src = read_file("$root/perl/gb/01_state_and_defaults.pl");
my ($timeouts_src) = $gb_src =~ /our \$timeouts = \{(.*?)\n\};/s;
my @job_names = sort { $a cmp $b } map { /^\t'([A-Za-z0-9_]+)'\s*=>/ ? $1 : () } split /\n/, ($timeouts_src // '');
is(scalar(@job_names), 34, 'found the 34 default utility jobs in gb.pl');

my $NOW = 1_800_000_000_000;

# A comprehensive machine row: every default job with pools, varied paces,
# toggles and anchors, plus the fractional websocket pace the live audit found.
sub full_row {
	my $row = {
		'__batch_groups' => [
			{ id => 'navigation', label => 'Navigation', seconds => 240 },
			{ id => 'fast',       label => 'Fast',       seconds => 900 },
			{ id => 'slow',       label => 'Slow',       seconds => 3600 },
			{ id => 'daily',      label => 'Daily',      seconds => 86400 },
		],
		'__settings' => { last_change => 500 },
	};
	my @pools = ( '', 'navigation', 'fast', 'slow', 'daily' );
	my $i = 0;
	for my $name (@job_names) {
		$row->{$name} = {
			toggle => ($i % 7 == 5 ? 'off' : 'on'),
			interval => (60, 120, 300, 900, 1800, 3600, 30)[ $i % 7 ],
			group => $pools[ $i % @pools ],
			last_run => $NOW - (($i % 5) * 310_000),
			($i % 3 == 0 ? (last_attempt => $NOW - 90_000) : ()),
		};
		$i++;
	}
	$row->{'git_sync'} = { toggle => 'on', interval => 1800, group => 'slow', last_run => $NOW - 200_000 };
	$row->{'navigation'} = { toggle => 'off', interval => 600, last_run => $NOW - 900_000 };
	$row->{'remote_relay'} = { toggle => 'on', interval => 60, group => 'fast', last_run => $NOW - 250_000 };
	$row->{'clothesline'} = { toggle => 'on', interval => 300, group => 'fast', last_run => $NOW - 400_000 };
	$row->{'land_queue_watch'} = { toggle => 'on', interval => 4, last_run => $NOW - 10_000 };
	$row->{'intelligence_claim_watch'} = { toggle => 'on', interval => 4, last_run => $NOW - 20_000 };
	$row->{'websocket'} = { toggle => 'on', interval => 0.5, last_run => $NOW - 100 };
	return $row;
}

sub num_eq {
	my ($a, $b) = @_;
	return 0 unless defined $a && defined $b;
	return abs($a - $b) < 1e-9;
}

# Canonical JSON of a live row without the job CODE refs (the stored shape).
sub canon_row {
	my ($row) = @_;
	my %copy;
	for my $k (keys %{$row}) {
		my $v = $row->{$k};
		if (ref $v eq 'HASH') {
			my %h = %{$v};
			delete $h{'subroutine'};
			delete $h{'loop'};
			$copy{$k} = \%h;
		}
		else { $copy{$k} = $v }
	}
	return $CANON->encode(\%copy);
}

# The Perl runner's selection over the row, with the caller-policy overrides
# layered exactly as utility_runner does them.
sub perl_plan {
	my ($row, $now, $cap, $policy) = @_;
	$policy ||= {};
	my (@jobs, @selected, @pending);
	foreach my $t (sort keys %{$row}) {
		next if $t =~ /^__/;
		my $u = $row->{$t};
		next unless ref $u eq 'HASH';
		my $eff = subs::batch_interval($row, $t);
		$eff = ($u->{'interval'} || 0) unless defined $eff;
		if ($t eq 'git_sync' && ($policy->{'sync_cadence_seconds'} || 0) > 0) { $eff = $policy->{'sync_cadence_seconds'} }
		if ($t eq 'navigation' && $eff > 0 && ($policy->{'navigation_pace_seconds'} || 0)
			&& $policy->{'navigation_pace_seconds'} < $eff) { $eff = $policy->{'navigation_pace_seconds'} }
		if ($policy->{'phone_saver'} && $t ne 'navigation' && $eff > 0) {
			$eff = $eff * 4;
			$eff = 300 if $eff < 300;
		}
		my $anchor = $u->{'last_run'} || 0;
		$anchor = $u->{'last_attempt'} if ($u->{'last_attempt'} || 0) > $anchor;
		my $period = $eff * 1000;
		my $due_ms = $eff > 0 ? ($anchor ? (int($anchor / $period) + 1) * $period : $now) : $now;
		$due_ms = $now if $eff > 0 && $due_ms > $now + $period;
		my $nudge = $policy->{'remote_nudge_ms'} || 0;
		$due_ms = $now if $t eq 'remote_machine_sync' && $nudge && ($now - $nudge) < 120000;
		my $due = $eff > 0 && $now >= $due_ms;
		push @jobs, {
			name => $t, interval_seconds => $u->{'interval'}, effective_seconds => $eff,
			anchor_ms => $anchor, due_ms => $due_ms, due => $due ? 1 : 0,
		};
		next unless $due && (($u->{'toggle'} // '') eq 'on');
		if (scalar(@selected) < $cap) { push @selected, $t } else { push @pending, $t }
	}
	return { jobs => \@jobs, selected => \@selected, pending => \@pending };
}

# The Perl controller's row migrations, verbatim from utility_controller.
sub perl_adopt {
	my ($row, $defaults, $legacy, $now) = @_;
	if ($defaults) {
		foreach my $t (keys %{$defaults}) {
			unless (exists $row->{$t}) { $row->{$t} = $defaults->{$t} }
		}
	}
	if (subs::utility_relay_ungroup($row)) { $row->{'__settings'}{'last_change'} = $now }
	if ($row->{'clothesline'} && ($row->{'clothesline'}{'group'} // '') eq 'fast'
		&& (($row->{'clothesline'}{'interval'} || 0) == 300)) {
		$row->{'clothesline'}{'group'} = '';
		$row->{'clothesline'}{'interval'} = 30 * 60;
		$row->{'__settings'}{'last_change'} = $now;
	}
	if ($row->{'navigation'} && ($row->{'navigation'}{'toggle'} || 'off') eq 'off'
		&& ($row->{'navigation'}{'interval'} || 0) == 600 && !$row->{'__batch_groups'}) {
		$row->{'navigation'}{'interval'} = 240;
	}
	if ($legacy && !$row->{'__settings'}{'last_change'}) {
		my $pristine = 1;
		foreach my $t (keys %{$defaults}) {
			my $def = ($defaults->{$t}{'toggle'} || 'off');
			my $cur = ($row->{$t}{'toggle'} || 'off');
			if ($cur ne $def) { $pristine = 0; last }
		}
		if ($pristine) {
			foreach my $t (keys %{$defaults}) {
				my $leg = $legacy->{$t} or next;
				foreach my $k (qw/toggle interval/) {
					next unless defined $leg->{$k};
					$row->{$t}{$k} = $leg->{$k};
				}
			}
			$row->{'__settings'}{'last_change'} = $now;
		}
	}
	return $row;
}

my $bin = rust_bin_call();
my $have_bin = (defined $bin && length $bin && -x $bin) ? 1 : 0;
SKIP: {
	skip 'no jawn-utility binary staged (build with scripts/build_jawn_utility.pl)', 1 unless $have_bin;
	ok($have_bin, "jawn-utility binary resolves ($bin)");

	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = $bin;
	local *subs::database_grabber = sub { return (undef, undef, undef) };

	# --- 1. plan parity for every job under every caller-policy variant --------
	my @variants = (
		{ label => 'base',        policy => {} },
		{ label => 'phone_saver', policy => { phone_saver => JSON::PP::true } },
		{ label => 'sync+nav',    policy => { sync_cadence_seconds => 30, navigation_pace_seconds => 45 } },
		{ label => 'nudge',       policy => { remote_nudge_ms => $NOW - 1000 } },
		{ label => 'all',         policy => { sync_cadence_seconds => 30, navigation_pace_seconds => 45, phone_saver => JSON::PP::true, remote_nudge_ms => $NOW - 1000 } },
	);
	my $row = full_row();
	my $callable = [ sort grep { ($row->{$_}->{'toggle'} // '') eq 'on' } grep { !/^__/ } keys %{$row} ];
	my $row_job_count = scalar(grep { !/^__/ } keys %{$row});
	for my $v (@variants) {
		my $perl = perl_plan($row, $NOW, 2, $v->{'policy'});
		my ($rust) = rust_call('plan', {
			controls => { self => $row },
			machine => 'self',
			now => $NOW,
			pass_cap => 2,
			callable => $callable,
			(%{$v->{'policy'}} ? (policy => $v->{'policy'}) : ()),
		});
		ok(ref $rust eq 'HASH' && ref $rust->{'jobs'} eq 'ARRAY', "plan [$v->{label}]: the Rust plan answered");
		my %rust_jobs = map { $_->{'name'} => $_ } @{$rust->{'jobs'} || []};
		is(scalar(keys %rust_jobs), $row_job_count, "plan [$v->{label}]: a job entry for every job in the row (all 34 default functions + websocket)");
		my @diff;
		for my $p (@{$perl->{'jobs'}}) {
			my $r = $rust_jobs{$p->{'name'}};
			unless ($r) { push @diff, "$p->{name}: missing"; next }
			for my $f (qw(interval_seconds effective_seconds anchor_ms due_ms)) {
				push @diff, "$p->{name}.$f perl=$p->{$f} rust=$r->{$f}"
					unless num_eq($p->{$f}, $r->{$f});
			}
			push @diff, "$p->{name}.due perl=$p->{due} rust=$r->{due}"
				unless (($p->{'due'} ? 1 : 0) == ($r->{'due'} ? 1 : 0));
		}
		is(scalar(@diff), 0, "plan [$v->{label}]: every job's pace, anchor and due match Perl")
			or diag(join("\n", @diff[0 .. ($#diff < 6 ? $#diff : 6)]));
		is_deeply($rust->{'selected'}, $perl->{'selected'}, "plan [$v->{label}]: selected jobs match in order");
		is_deeply($rust->{'pending'}, $perl->{'pending'}, "plan [$v->{label}]: capped pending jobs match");
	}

	# fingerprint parity over the whole blob
	my $fp_perl = subs::utility_controller_fingerprint({ self => $row });
	my ($fp_rust) = rust_call('fingerprint', { controls => { self => $row } });
	is($fp_rust->{'fingerprint'}, $fp_perl, 'fingerprint matches Perl for the full 34-job row');

	# --- 2. adopt parity: Perl migrations vs Rust adopt on the same rows -------
	{
		my $defs = {
			alpha => { toggle => 'off', interval => 60 },
			beta  => { toggle => 'off', interval => 30 },
			fresh => { toggle => 'on', interval => 300 },
			remote_relay => { toggle => 'on', group => '', interval => 60 },
			remote_machine_sync => { toggle => 'on', group => '', interval => 120 },
			clothesline => { toggle => 'on', group => '', interval => 1800 },
			navigation => { toggle => 'off', interval => 240 },
		};
		my $legacy = { beta => { toggle => 'on', interval => 90 }, fresh => { toggle => 'off', interval => 77 } };
		my $base = {
			alpha => { toggle => 'off', interval => 60 },
			beta => { toggle => 'off', interval => 30 },
			remote_relay => { toggle => 'on', group => 'fast', interval => 60 },
			remote_machine_sync => { toggle => 'on', group => 'fast', interval => 120 },
			clothesline => { toggle => 'on', group => 'fast', interval => 300 },
			navigation => { toggle => 'off', interval => 600 },
			'__settings' => { last_change => 0 },
		};
		my $perl_row = perl_adopt(decode_json(encode_json($base)), decode_json(encode_json($defs)), decode_json(encode_json($legacy)), $NOW);
		my $rust_in = decode_json(encode_json($base));
		my ($ran, $changed) = adopt_row($rust_in, { defaults => $defs, legacy => $legacy, now => $NOW });
		is($ran, 1, 'adopt: the Rust core ran');
		is($changed, 1, 'adopt: the Rust core changed the row');
		is($CANON->encode($rust_in), $CANON->encode($perl_row),
			'adopt: the migrated row (relay, clothesline, navigation, defaults merge, pristine inherit, stamp) is identical to Perl');
		# a non-pristine row with a real last_change: migrations but no inherit
		my $base2 = decode_json(encode_json($base));
		$base2->{'__settings'}{'last_change'} = 123;
		$base2->{'alpha'}{'toggle'} = 'on';
		my $perl2 = perl_adopt(decode_json(encode_json($base2)), decode_json(encode_json($defs)), decode_json(encode_json($legacy)), $NOW);
		my $rust2 = decode_json(encode_json($base2));
		my ($ran2, $changed2) = adopt_row($rust2, { defaults => $defs, legacy => $legacy, now => $NOW });
		is($ran2, 1, 'adopt (edited row): the Rust core ran');
		is($CANON->encode($rust2), $CANON->encode($perl2),
			'adopt (edited row): migrations match Perl without an inherit');
	}

	# --- 3. runner differential: flag off vs flag on (real binary, bridge) -----
	my $CLOCK = $NOW;
	my $fakehome = tempdir(CLEANUP => 1);
	make_path("$fakehome/.president");
	my $logs = [];
	{
		no strict 'refs';
		${"${pkg}::log"} = bless { store => $logs }, 'T2319Log';
	}
	local *subs::rightNow = sub { return $CLOCK };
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
	local *subs::setting_grabber = sub { return '' };
	{
		no strict 'refs';
		local *{"${pkg}::utility_cpu_ms"} = sub { return 0 };
	}
	my $run_side = sub {
		my ($use_rust, $tick_count) = @_;
		$tick_count ||= 12;
		local $ENV{'JAWNOS_UTILITY_RUST'} = $use_rust ? 'on' : '0';
		local $ENV{'JAWNOS_UTILITY_BIN'} = $bin;
		$CLOCK = $NOW;
		{
			no strict 'refs';
			${"${pkg}::utility_rust_noted"} = 0;
			${"${pkg}::utility_rust_bridge_off"} = 0;
			${"${pkg}::utility_rust_bridge_noted"} = 0;
			%{"${pkg}::utility_slots"} = ();
			${"${pkg}::utility_pass_cap"} = 2;
			${"${pkg}::utility_boot_at"} = undef;
		}
		bridge_close();
		$gb::utility_functions_watcher = 1;
		$gb::utility_bare_checked = 1;
		$gb::announced_beat = 0;
		$gb::utility_tick_n = 0;
		my $row2 = full_row();
		my $ran = {};
		my $i = 0;
		for my $name (@job_names) {
			$row2->{$name}->{'subroutine'} = sub {
				$ran->{$name}++;
				return 'land queue: not in view' if $name eq 'land_queue_watch';
				return 'claim board: not in view' if $name eq 'intelligence_claim_watch';
				die "boom\n" if $name eq 'weather_radar' && ($ran->{$name} || 0) == 1;
				return "$name did work";
			};
		}
		$gb::timeouts = $row2;
		$gb::utility_defaults = full_row();
		@gb::device_types = ();
		$gb::utility_adopted = 1;
		$gb::utility_running = 1;
		my @ticks;
		my @c0 = times();
		my $t0 = Time::HiRes::time();
		for my $tick (1 .. $tick_count) {
			$ran = {};
			runner_call();
			push @ticks, { started => [ sort keys %{$ran} ], row => canon_row($row2) } if $tick_count <= 12;
			$CLOCK += 5000;
		}
		my $wall = Time::HiRes::time() - $t0;
		my @c1 = times();
		my $cpu = ($c1[0] + $c1[1]) - ($c0[0] + $c0[1]);
		my $slots;
		{
			no strict 'refs';
			$slots = $CANON->encode({ %{"${pkg}::utility_slots"} });
		}
		bridge_close();
		return { ticks => \@ticks, slots => $slots, wall => $wall, cpu => $cpu, runs => $tick_count };
	};
	my $off = $run_side->(0);
	my $on  = $run_side->(1);
	is_deeply($on->{'ticks'}, $off->{'ticks'}, 'runner: the full tick history (started jobs + row stamps) is identical flag on vs off');
	is($on->{'slots'}, $off->{'slots'}, 'runner: the slot table after the ticks is identical flag on vs off');
	my %all_started = map { $_ => 1 } map { @{$_->{'started'}} } @{$off->{'ticks'}};
	ok(scalar(keys %all_started) >= 5, 'runner: many utility functions ran across the ticks (' . scalar(keys %all_started) . ')');
	my $ran_rows = grep { @{$_->{'started'}} } @{$off->{'ticks'}};
	is($ran_rows, scalar(@{$off->{'ticks'}}), 'runner: every tick ran due work');
	# Real runner tick cost: flag off (in-process Perl) vs flag on (compact bridge).
	my $TICKS = 200;
	my $t_off = $run_side->(0, $TICKS);
	my $t_on  = $run_side->(1, $TICKS);
	my $off_us = $t_off->{'wall'} / $TICKS * 1e6;
	my $on_us  = $t_on->{'wall'} / $TICKS * 1e6;
	my $off_cpu_us = $t_off->{'cpu'} / $TICKS * 1e6;
	my $on_cpu_us  = $t_on->{'cpu'} / $TICKS * 1e6;
	diag(sprintf('real runner tick over %d ticks (%d jobs): flag off %.1f us wall / %.1f us cpu; flag on %.1f us wall / %.1f us cpu (%.2fx wall, %.2fx cpu)',
		$TICKS, scalar(@job_names), $off_us, $off_cpu_us, $on_us, $on_cpu_us,
		$off_us ? $on_us / $off_us : 0, $off_cpu_us ? $on_cpu_us / $off_cpu_us : 0));
	ok($on_us < $off_us * 3.0, 'flag-on runner tick stays within 3x the flag-off in-process tick (due + compact apply-run round trips, one bridge spawn)');
}

# --- 4. plan cost: Perl reference loop vs the bridged Rust binary ------------
SKIP: {
	skip 'no jawn-utility binary staged', 4 unless $have_bin;
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = $bin;
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	my $row = full_row();
	my $policy = { sync_cadence_seconds => 30, navigation_pace_seconds => 45, phone_saver => JSON::PP::true };
	my $N = 200;
	my @cpu0 = times();
	my $w0 = Time::HiRes::time();
	for (1 .. $N) { perl_plan($row, $NOW, 2, $policy) }
	my @cpu1 = times();
	my $perl_cpu = ($cpu1[0] + $cpu1[1]) - ($cpu0[0] + $cpu0[1]);
	my $perl_wall = Time::HiRes::time() - $w0;
	# warm the bridge once, then time the bridged plan
	rust_call('plan', { controls => { self => $row }, machine => 'self', now => $NOW, pass_cap => 2 });
	@cpu0 = times();
	$w0 = Time::HiRes::time();
	for (1 .. $N) {
		my ($res) = rust_call('plan', { controls => { self => $row }, machine => 'self', now => $NOW, pass_cap => 2, policy => $policy });
		die "rust plan failed" unless ref $res eq 'HASH' && ref $res->{'selected'} eq 'ARRAY';
	}
	@cpu1 = times();
	my $rust_cpu = ($cpu1[0] + $cpu1[1]) - ($cpu0[0] + $cpu0[1]);
	my $rust_wall = Time::HiRes::time() - $w0;
	bridge_close();
	my $perl_us = $perl_wall / $N * 1e6;
	my $rust_us = $rust_wall / $N * 1e6;
	my $perl_cpu_us = $perl_cpu / $N * 1e6;
	my $rust_cpu_us = $rust_cpu / $N * 1e6;
	diag(sprintf('full plan mode cost per tick over %d jobs: perl %.1f us wall / %.1f us cpu; rust single-shot-shape plan %.1f us wall / %.1f us cpu (%.2fx wall, %.2fx cpu)',
		scalar(@job_names), $perl_us, $perl_cpu_us, $rust_us, $rust_cpu_us,
		$perl_us ? $rust_us / $perl_us : 0, $perl_cpu_us ? $rust_cpu_us / $perl_cpu_us : 0));
	ok($perl_us > 0 && $rust_us > 0, 'plan benchmark measured both paths');
	ok($rust_us < 25_000, 'bridged rust plan stays under 25 ms per tick on the full job set');
	ok($rust_cpu_us < 25_000, 'bridged rust plan cpu stays under 25 ms per tick on the full job set');

	# --- 5. full flag-on per-tick cutover cost: compact due + cached adopt -------
	my $row2 = full_row();
	my $defs2 = full_row();
	my @on_jobs = grep { ($row2->{$_}->{'toggle'} // '') eq 'on' } grep { !/^__/ } keys %{$row2};
	my @statuses;
	for my $j (@on_jobs) {
		my $eff = subs::batch_interval($row2, $j);
		$eff = ($row2->{$j}{'interval'} || 0) unless defined $eff;
		push @statuses, [ $j, ($row2->{$j}{'last_run'} || 0), $eff ] if $eff > 0 && $eff == int($eff);
	}
	local *subs::sync_update_interval_get = sub { return 0 };
	local *subs::navigation_pace = sub { return 0 };
	local *subs::rightNow = sub { return $NOW };
	my $plan_call = sub { no strict 'refs'; return &{"${pkg}::utility_rust_plan"}(@_) };
	my $adopt_call = sub { no strict 'refs'; return &{"${pkg}::utility_rust_adopt_row"}(@_) };
	my $M = 200;
	my $perl_model_tick = sub {
		my $plan = perl_plan($row2, $NOW, 2);
		my $bad = 0;
		for my $s (@statuses) {
			$bad++ if ($NOW - $s->[1] > $s->[2] * 5 * 1000);
		}
		return scalar(@{$plan->{'selected'}}) + $bad;
	};
	my @c0 = times();
	my $t0 = Time::HiRes::time();
	$perl_model_tick->() for 1 .. $M;
	my @c1 = times();
	my $perl_tick_wall = (Time::HiRes::time() - $t0) / $M * 1000;
	my $perl_tick_cpu = ((($c1[0] + $c1[1]) - ($c0[0] + $c0[1])) * 1000) / $M;
	# warm: schedule the row once and let adopt cache its signature on a migrated copy
	my $plan_first = $plan_call->($row2, 2, 0);
	die "rust compact plan failed" unless ref $plan_first eq 'HASH' && $plan_first->{'ok'};
	my $rowA = full_row();
	$adopt_call->($rowA, { defaults => $defs2, now => $NOW });
	@c0 = times();
	$t0 = Time::HiRes::time();
	for my $it (1 .. $M) {
		my $res = $plan_call->($row2, 2, 0);
		die "rust compact plan failed" unless ref $res eq 'HASH' && $res->{'ok'};
		$adopt_call->($rowA, { defaults => $defs2, now => $NOW });
		my $bad = 0;
		for my $s (@statuses) {
			$bad++ if ($NOW - $s->[1] > $s->[2] * 5 * 1000);
		}
	}
	@c1 = times();
	my $rust_tick_wall = (Time::HiRes::time() - $t0) / $M * 1000;
	my $rust_tick_cpu = ((($c1[0] + $c1[1]) - ($c0[0] + $c0[1])) * 1000) / $M;
	# split: plan round trip alone, then the cached adopt check alone
	my $t1 = Time::HiRes::time();
	$plan_call->($row2, 2, 0) for 1 .. $M;
	my $plan_only_ms = (Time::HiRes::time() - $t1) / $M * 1000;
	$t1 = Time::HiRes::time();
	$adopt_call->($rowA, { defaults => $defs2, now => $NOW }) for 1 .. $M;
	my $adopt_only_ms = (Time::HiRes::time() - $t1) / $M * 1000;
	bridge_close();
	diag(sprintf('  split: plan round trip %.3f ms, cached adopt check %.3f ms per tick', $plan_only_ms, $adopt_only_ms));
	diag(sprintf('flag-on per-tick cutover cost over %d jobs (%d statuses, compact due + cached adopt): perl in-process model %.3f ms wall / %.3f ms cpu; rust bridge %.3f ms wall / %.3f ms cpu (%.2fx)',
		scalar(@on_jobs) + 1, scalar(@statuses), $perl_tick_wall, $perl_tick_cpu, $rust_tick_wall, $rust_tick_cpu,
		$perl_tick_wall ? $rust_tick_wall / $perl_tick_wall : 0));
	ok($rust_tick_wall > 0 && $perl_tick_wall > 0, 'per-tick cutover benchmark measured both paths');
	ok($rust_tick_wall < 50, 'flag-on cutover cost stays under 50 ms per tick');
}

done_testing();
