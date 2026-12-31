#!/usr/bin/perl
# tests-for: engine/crates/jawn-utility/src/lib.rs engine/crates/jawn-utility/src/main.rs engine/crates/jawn-utility/Cargo.toml engine/crates/jawn-utility/fixtures/golden.json engine/Cargo.toml
# covers:    Slice E (job 00000901): the pure-Rust utility controller core
#            crate at parity with the Perl model — batch pools and
#            intervals (subs::batch_pools/batch_interval), the rolling
#            runtime window, the pass cap, epoch-aligned due slots and
#            selection, apply-run stamps and the controls fingerprint.
#            The golden fixture was generated from the Perl subs; this
#            test re-derives it with those subs so drift on either side
#            fails here. The crate's own cargo unit tests
#            (`cargo test -p jawn-utility`, via engine_tests) pin the
#            Rust side to the same fixture.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json encode_json);
use JawnOSTest;

my $fixture_path = "$FindBin::Bin/../engine/crates/jawn-utility/fixtures/golden.json";
open(my $fh, '<', $fixture_path) or die "open $fixture_path: $!";
my $fixture_text = do { local $/; <$fh> };
close $fh;
my $fixture = decode_json($fixture_text);
my $controls = $fixture->{'controls'};
my $row = $controls->{'sig1'};
my $expected = $fixture->{'expected'};

# The crate is a workspace member beside the engine binary.
my $cargo = read_file("$FindBin::Bin/../engine/Cargo.toml");
like($cargo, qr{"crates/jawn-utility"}, 'jawn-utility is a workspace member');
ok(-f "$FindBin::Bin/../engine/crates/jawn-utility/src/main.rs", 'the CLI binary source exists');

# Pools and intervals resolve exactly as the fixture recorded from Perl.
is_deeply(subs::batch_pools($row), $expected->{'pools'}, 'batch_pools matches the golden pools');
is(subs::batch_interval($row, 'alpha'), 120, 'a pooled job keeps the pool pace');
is(subs::batch_interval($row, 'beta'), undef, 'an unpooled job has no pool pace');

# The due/selection formula of perl/utility_jobs.pl over the Perl pace.
my $now = $fixture->{'now'};
my $cap = subs::utility_pass_cap_value($fixture->{'pass_cap'});
is($cap, $expected->{'pass_cap_value'}, 'the pass cap matches');
is(subs::utility_pass_cap_value(undef), $expected->{'pass_cap_default'}, 'and its default');
my (@selected, @pending);
foreach my $t (sort keys %{$row}) {
	next if $t =~ /^__/;
	my $u = $row->{$t};
	next unless ref $u eq 'HASH';
	my $effective = subs::batch_interval($row, $t);
	$effective = ($u->{interval} || 0) unless defined $effective;
	my $period = $effective * 1000;
	my $anchor = $u->{last_run} || 0;
	$anchor = $u->{last_attempt} if ($u->{last_attempt} || 0) > $anchor;
	my $due = ($anchor && $period) ? (int($anchor / $period) + 1) * $period : $now;
	next unless $effective > 0 && $now >= $due && ($u->{toggle} // '') eq 'on';
	if (@selected < $cap) { push @selected, $t; } else { push @pending, $t; }
}
is_deeply(\@selected, $expected->{'selected'}, 'the selected due jobs match the fixture');
is_deeply(\@pending, $expected->{'pending'}, 'and the capped remainder stays pending');

# The fingerprint the Rust crate must reproduce byte for byte.
is(subs::utility_controller_fingerprint($controls), $expected->{'fingerprint'},
	'the Perl fingerprint still matches the golden fixture');

# Rolling windows, including the empty-history case with no average.
for my $i (0 .. 2) {
	my ($samples, $new, $limit) = (
		[ [], [1000, 2000, 3000], 'nonsense' ]->[$i],
		[ 20000, 4000, 'x' ]->[$i],
		[ 10, 3, 0 ]->[$i],
	);
	my ($window, $average) = subs::utility_runtime_window($samples, $new, $limit);
	is_deeply($window, $expected->{'windows'}[$i]{'window'}, "window case $i matches");
	is($average // undef, $expected->{'windows'}[$i]{'average'}, "window case $i average matches");
}

# The caller-policy layer (F3): re-derive its fixture cases with the pure
# Perl runner logic in perl/utility_jobs.pl (utility_runner, utility_gate_verdict).
my $perl_policy_interval = sub {
	my ($job, $interval, $pol) = @_;
	my $want = $pol->{'sync_cadence_seconds'} || 0;
	$interval = $want if $job eq 'git_sync' && $want > 0;
	my $pace = $pol->{'navigation_pace_seconds'} || 0;
	$interval = $pace if $job eq 'navigation' && $interval > 0 && $pace && $pace < $interval;
	if ($pol->{'phone_saver'} && $job ne 'navigation' && $interval > 0) {
		$interval = $interval * 4;
		$interval = 300 if $interval < 300;
	}
	return $interval;
};
foreach my $c (@{ $expected->{'policy'}{'cases'} }) {
	is($perl_policy_interval->($c->{'job'}, $c->{'base_interval'}, $c->{'policy'}),
		$c->{'expected_interval'}, "policy case $c->{'job'} base $c->{'base_interval'}");
}
my $gate_verdict = sub {
	my ($job, $line) = @_;
	return 0 unless defined $line && !ref $line;
	return 1 if $job eq 'land_queue_watch'
		&& $line =~ /^land queue: (?:not a computer or server|not the coding box|not in view)\z/;
	return 1 if $job eq 'intelligence_claim_watch'
		&& $line =~ /^claim board: (?:not a computer or server|not the coding box|not in view|not a checkout)\z/;
	return 0;
};
foreach my $c (@{ $expected->{'gate'}{'cases'} }) {
	my $refund = $gate_verdict->($c->{'job'}, $c->{'line'});
	is($refund ? 1 : 0, $c->{'refund'} ? 1 : 0, "gate refund $c->{'job'}: $c->{'line'}");
	my $hold = $refund ? ($c->{'line'} =~ /not in view\z/ ? 0 : 60000) : 0;
	is($hold, $c->{'hold_ms'}, "gate hold $c->{'job'}: $c->{'line'}");
}
foreach my $c (@{ $expected->{'clamp'}{'cases'} }) {
	my $due = $c->{'due_ms'};
	my $now = $expected->{'clamp'}{'now_ms'};
	my $period = $expected->{'clamp'}{'period_ms'};
	$due = $now if $due > $now + $period;
	is($due, $c->{'due'}, "clamp due $c->{'due_ms'}");
}
foreach my $c (@{ $expected->{'nudge'}{'cases'} }) {
	my $now = $expected->{'nudge'}{'now_ms'};
	my $nudge = $c->{'nudge_ms'};
	my $got = ($c->{'job'} eq 'remote_machine_sync' && $nudge && $now - $nudge < 120000) ? $now : undef;
	is($got // undef, $c->{'due_ms'}, "nudge $c->{'job'} $nudge");
}
my %eff = map { $_->{'name'} => $_->{'effective_seconds'} } @{ $expected->{'plan_policy'}{'jobs'} };
foreach my $t (sort keys %{$row}) {
	next if $t =~ /^__/;
	next unless ref $row->{$t} eq 'HASH';
	my $base = subs::batch_interval($row, $t);
	$base = ($row->{$t}->{'interval'} || 0) unless defined $base;
	my $want = $perl_policy_interval->($t, $base, $expected->{'plan_policy'}{'policy'});
	is($eff{$t}, $want, "plan policy effective $t");
}

# The adoption and migration model (F6): re-derive every fixture case from the
# live Perl subs in Render.pm and the inline utility_controller expressions in
# perl/utility_jobs.pl.
my $adopt = $expected->{'adopt'};
my $adopt_defaults = $adopt->{'defaults'};
my $copy = sub { decode_json(encode_json($_[0])) };
my $perl_pristine = sub {
	my ($r, $defs) = @_;
	foreach my $t (keys %{$defs}) {
		my $def = ($defs->{$t}->{'toggle'} || 'off');
		my $cur = ($r->{$t}->{'toggle'} || 'off');
		return 0 if $cur ne $def;
	}
	return 1;
};

for my $c (@{ $adopt->{'relay_ungroup'}{'cases'} }) {
	my $r = $copy->($c->{'row'});
	my $changed = subs::utility_relay_ungroup($r) ? 1 : 0;
	is($changed, $c->{'changed'} ? 1 : 0, 'relay_ungroup changed');
	is_deeply($r, $c->{'after'}, 'relay_ungroup row after');
}
for my $c (@{ $adopt->{'clothesline'}{'cases'} }) {
	my $r = $copy->($c->{'row'});
	my $changed = 0;
	if ($r->{'clothesline'}
		&& ($r->{'clothesline'}->{'group'} // '') eq 'fast'
		&& (($r->{'clothesline'}->{'interval'} || 0) == 300)) {
		$r->{'clothesline'}->{'group'} = '';
		$r->{'clothesline'}->{'interval'} = 30 * 60;
		$changed = 1;
	}
	is($changed, $c->{'changed'} ? 1 : 0, 'clothesline changed');
	is_deeply($r, $c->{'after'}, 'clothesline row after');
}
for my $c (@{ $adopt->{'navigation'}{'cases'} }) {
	my $r = $copy->($c->{'row'});
	my $changed = 0;
	if ($r->{'navigation'}
		&& ($r->{'navigation'}->{'toggle'} || 'off') eq 'off'
		&& ($r->{'navigation'}->{'interval'} || 0) == 600
		&& !$r->{'__batch_groups'}) {
		$r->{'navigation'}->{'interval'} = 240;
		$changed = 1;
	}
	is($changed, $c->{'changed'} ? 1 : 0, 'navigation changed');
	is_deeply($r, $c->{'after'}, 'navigation row after');
}
for my $c (@{ $adopt->{'merge_defaults'}{'cases'} }) {
	my $r = $copy->($c->{'row'});
	my $changed = 0;
	foreach my $t (keys %{$adopt_defaults}) {
		unless (exists $r->{$t}) {
			$r->{$t} = $copy->($adopt_defaults->{$t});
			$changed = 1;
		}
	}
	is($changed, $c->{'changed'} ? 1 : 0, 'merge_defaults changed');
	is_deeply($r, $c->{'after'}, 'merge_defaults row after');
}
for my $c (@{ $adopt->{'pristine'}{'cases'} }) {
	is($perl_pristine->($c->{'row'}, $adopt_defaults) ? 1 : 0,
		$c->{'expected'} ? 1 : 0, 'pristine row');
}
for my $c (@{ $adopt->{'inherit'}{'cases'} }) {
	my $own = $copy->($c->{'own'});
	my $legacy = $c->{'legacy'};
	my $changed = 0;
	if (!$own->{'__settings'}->{'last_change'} && $legacy && $perl_pristine->($own, $adopt_defaults)) {
		foreach my $t (keys %{$adopt_defaults}) {
			my $leg = $legacy->{$t} or next;
			foreach my $k (qw/toggle interval/) {
				next unless defined $leg->{$k};
				$own->{$t}->{$k} = $leg->{$k};
			}
		}
		$changed = 1;
	}
	is($changed, $c->{'changed'} ? 1 : 0, 'inherit changed');
	is_deeply($own, $c->{'after'}, 'inherit row after');
}
my @adopt_device_types = @{ $adopt->{'prune'}{'device_types'} };
for my $c (@{ $adopt->{'prune'}{'cases'} }) {
	my $controls = $copy->($c->{'controls'});
	my @removed;
	if (grep { $controls->{$_} } @adopt_device_types) {
		my $any_pristine = 0;
		foreach my $k (keys %{$controls}) {
			next if grep { $_ eq $k } @adopt_device_types;
			next unless $k =~ /^[0-9a-f]{32}$/;
			if ($perl_pristine->($controls->{$k}, $adopt_defaults)) { $any_pristine = 1; last; }
		}
		unless ($any_pristine) {
			foreach my $dt (@adopt_device_types) {
				if ($controls->{$dt}) { delete $controls->{$dt}; push @removed, $dt; }
			}
		}
	}
	@removed = sort @removed;
	is_deeply(\@removed, $c->{'removed'}, 'prune removed rows');
	is_deeply($controls, $c->{'after'}, 'prune controls after');
}
for my $c (@{ $adopt->{'needs_adoption'}{'cases'} }) {
	my $got = subs::utility_row_needs_adoption(
		$c->{'adopted'} ? 1 : 0, $c->{'row_lc'}, $c->{'runtime_lc'}) ? 1 : 0;
	is($got, $c->{'expected'} ? 1 : 0, 'needs_adoption');
}
{
	my $rc = $adopt->{'adopt_runtime'};
	my $jobs = $copy->($rc->{'jobs'});
	my $changed = 0;
	foreach my $t (keys %{$jobs}) {
		next if $t =~ /^__/;
		next unless ref $jobs->{$t} eq 'HASH';
		my $lasted = $jobs->{$t}->{'lasted_run'};
		$changed++ unless defined $lasted && $lasted =~ /^\d+$/ && $lasted >= $rc->{'process_start_ms'};
	}
	subs::utility_adopt_runtime($jobs, $rc->{'now_ms'}, $rc->{'process_start_ms'});
	is($changed, $rc->{'changed'}, 'adopt_runtime changed count');
	is_deeply($jobs, $rc->{'after'}, 'adopt_runtime jobs after');
}
for my $c (@{ $adopt->{'status'}{'cases'} }) {
	my $status = ($c->{'now_ms'} - $c->{'last_run_ms'} > $c->{'effective_seconds'} * 5 * 1000)
		? 'bad' : 'good';
	is($status, $c->{'expected'}, 'status dot');
}
for my $c (@{ $adopt->{'bare_jobs'}{'cases'} }) {
	my $got = subs::utility_bare_jobs($c->{'row'});
	is_deeply($got, $c->{'expected'}, 'bare_jobs');
}
for my $c (@{ $adopt->{'runtime_stamped'}{'cases'} }) {
	my $rt = $copy->($c->{'runtime'});
	my $ret = subs::utility_runtime_stamped($rt, $c->{'stamp'});
	is($ret, $c->{'returned'}, 'runtime_stamped return');
	is_deeply($rt, $c->{'runtime_after'}, 'runtime_stamped runtime after');
}

# Fractional pace parity (F11): the Perl runner computes period = interval*1000
# (500 ms for a 0.5 s interval) and batch_pools int()s a pool's seconds, so a
# fractional pool pace truncates to the 900 s default.
my $pf = $expected->{'plan_frac'};
my $frow = $pf->{'row'};
my $fnow = $pf->{'now'};
my $fcap = $pf->{'pass_cap'};
my (@fselected, @fpending, @fjobs);
foreach my $t (sort keys %{$frow}) {
	next if $t =~ /^__/;
	next unless ref $frow->{$t} eq 'HASH';
	my $u = $frow->{$t};
	my $pool = subs::batch_pool_of($frow, $t);
	my $own = 0 + $u->{'interval'};
	my $effective = $pool ? (0 + $pool->{'seconds'}) : $own;
	my $anchor = $u->{'last_run'} || 0;
	$anchor = $u->{'last_attempt'} if ($u->{'last_attempt'} || 0) > $anchor;
	my $due_ms;
	if ($effective > 0) {
		my $period = $effective * 1000;
		$due_ms = $anchor > 0 ? (int($anchor / $period) + 1) * $period : $fnow;
		$due_ms = $fnow if $due_ms > $fnow + $period;
	}
	else {
		$due_ms = $fnow;
	}
	my $due = $effective > 0 && $fnow >= $due_ms && ($u->{'toggle'} // '') eq 'on';
	if ($due) { if (@fselected < $fcap) { push @fselected, $t } else { push @fpending, $t } }
	push @fjobs, {
		name => $t,
		pool => ($pool ? $pool->{'id'} : undef),
		interval_seconds => $own,
		effective_seconds => $effective,
		interval_ms => int($own * 1000 + 0.5),
		effective_ms => int($effective * 1000 + 0.5),
		anchor_ms => $anchor,
		due_ms => $due_ms,
		due => ($due ? 1 : 0),
	};
}
is_deeply(\@fselected, $pf->{'selected'}, 'fractional plan selected');
is_deeply(\@fpending, $pf->{'pending'}, 'fractional plan pending');
is(scalar(@fjobs), scalar(@{ $pf->{'jobs'} }), 'fractional plan job count');
for my $i (0 .. $#fjobs) {
	my ($got, $exp) = ($fjobs[$i], $pf->{'jobs'}[$i]);
	for my $k (qw/name pool interval_seconds effective_seconds interval_ms effective_ms anchor_ms due_ms/) {
		is_deeply($got->{$k}, $exp->{$k}, "fractional plan job $i $k");
	}
	is($got->{'due'} ? 1 : 0, $exp->{'due'} ? 1 : 0, "fractional plan job $i due");
}

done_testing();
