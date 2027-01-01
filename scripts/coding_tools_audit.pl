#!/usr/bin/perl
# coding_tools_audit.pl - price each coding search mode from the run ledger.
#
#   perl scripts/coding_tools_audit.pl [--days N] [--json]
#
# Groups coding runs by the semantic mode snapshotted into the run state at
# start (tool / block / both / off; "unknown" for runs from before the
# snapshot existed) and reports, per mode: run count, finish rate, test-pass
# rate among runs that ran tests, median steps/calls/tokens/wall, and the
# mean tool mix. Read-only: it reads agent_run, agent_step and ai_spend and
# writes nothing. Model calls come from ai_spend (one banked row per call);
# runs before spend recorded the run id undercount calls and say so by
# landing in "unknown" only when their state has no mode snapshot.
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JawnOS::DB;
use JSON::PP ();

# Run errors and summaries are arbitrary Unicode: encode character strings on
# the way out instead of warning "Wide character in print".
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $days = 7;
my $json_out = 0;
while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg =~ /^--days=(\d+)$/) { $days = $1 + 0; }
	elsif ($arg eq '--days') {
		my $n = shift @ARGV;
		die "usage: perl scripts/coding_tools_audit.pl [--days N] [--json]\n"
			unless defined $n && $n =~ /^\d+$/;
		$days = $n + 0;
	}
	elsif ($arg eq '--json') { $json_out = 1; }
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: perl scripts/coding_tools_audit.pl [--days N] [--json]\n";
		exit 0;
	}
	else { die "unknown argument: $arg (try --help)\n"; }
}

my $root = "$FindBin::Bin/..";
my $adapter = eval { JawnOS::DB->new(dbfile => "$root/database/jawnos.db") };
die "cannot read the database: " . ($@ || 'unknown error') . "\n" unless $adapter;
my $dbh = $adapter->dbh;
$dbh->do('PRAGMA query_only = 1');

my $cutoff = time() * 1000 - $days * 86400 * 1000;
my $runs = $dbh->selectall_arrayref(
	'select id, state, error, final, started, finished, state_json from agent_run'
	. ' where kind = ? and cast(started as integer) >= ? order by cast(id as integer)',
	{ Slice => {} }, 'coding', "$cutoff");

my $FAIL = qr/stopped without|could not finish|i have to stop|not a clean|ran out of turn budget|budget is exhausted|cannot verify|i could not|stopped before|half-wired|not finished|i have not made/i;
my %by_mode;
foreach my $run (@{$runs}) {
	my $id = $run->{'id'};
	my $mode = 'unknown';
	my $state = eval { JSON::PP->new->decode($run->{'state_json'} // '') };
	if (ref $state eq 'HASH' && defined $state->{'semantic_mode'} && length $state->{'semantic_mode'}) {
		$mode = $state->{'semantic_mode'};
	}
	my $steps = $dbh->selectall_arrayref(
		'select action_json, observation from agent_step where run_id = ? order by seq',
		{ Slice => {} }, "$id");
	my %tools;
	my $test_pass = 0;
	my $test_any = 0;
	foreach my $step (@{$steps}) {
		my $a = eval { JSON::PP->new->decode($step->{'action_json'} // '{}') };
		next unless ref $a eq 'HASH';
		my $verb = $a->{'action'} // '';
		next unless length $verb;
		$tools{$verb}++;
		$tools{'symread'}++ if $verb eq 'read' && defined $a->{'symbol'} && length "$a->{'symbol'}";
		# The two ways a search is wasted: grepping a name where.pl declares
		# (locate answers it in one line) and a grep that matched nothing.
		if ($verb eq 'grep') {
			my $p = $a->{'pattern'} // '';
			$tools{'idgrep'}++ if $p =~ /^[A-Za-z_][A-Za-z0-9_]*$/ && $p =~ /[A-Z_]/;
			$tools{'nomatch'}++ if ($step->{'observation'} // '') =~ /\(no matches\)/;
		}
		if ($verb eq 'test') {
			$test_any++;
			$test_pass = 1 if ($step->{'observation'} // '') =~ /Result: PASS/;
		}
	}
	my ($calls, $tin, $tcached) = $dbh->selectrow_array(
		'select count(*), coalesce(sum(tokens_in),0), coalesce(sum(tokens_cached),0)'
		. ' from ai_spend where run = ?', undef, "$id");
	my $wall = (($run->{'finished'} // 0) && ($run->{'started'} // 0))
		? ($run->{'finished'} - $run->{'started'}) / 1000 : 0;
	my $finished = (($run->{'state'} // '') eq 'finished' && !(($run->{'error'} // '') =~ /\S/)
		&& !(($run->{'final'} // '') =~ $FAIL)) ? 1 : 0;
	push @{ $by_mode{$mode} }, {
		steps => scalar @{$steps}, calls => $calls + 0, tin => $tin + 0,
		tcached => $tcached + 0, wall => $wall,
		tools => \%tools, finished => $finished,
		test_any => $test_any, test_pass => $test_pass,
	};
}

sub med {
	my ($vals) = @_;
	return 0 unless @{$vals};
	my @s = sort { $a <=> $b } @{$vals};
	my $mid = int(@s / 2);
	return @s % 2 ? $s[$mid] : ($s[$mid - 1] + $s[$mid]) / 2;
}
sub mean {
	my ($vals) = @_;
	return 0 unless @{$vals};
	my $sum = 0; $sum += $_ for @{$vals};
	return $sum / @{$vals};
}

my %report;
foreach my $mode (sort keys %by_mode) {
	my $rows = $by_mode{$mode};
	my $with_tests = grep { $_->{'test_any'} } @{$rows};
	# Hoisted out of the hash below: a grep's list would otherwise swallow
	# the following hash entries as its own list.
	my $finished_n = grep { $_->{'finished'} } @{$rows};
	my $testpass_n = grep { $_->{'test_pass'} } @{$rows};
	my ($tin_sum, $cached_sum) = (0, 0);
	foreach my $row (@{$rows}) {
		$tin_sum += $row->{'tin'} // 0;
		$cached_sum += $row->{'tcached'} // 0;
	}
	my $cache_pct = $tin_sum > 0 ? int(100 * $cached_sum / $tin_sum + 0.5) : 0;
	my %tools;
	foreach my $k (qw(grep idgrep nomatch locate semantic read symread patch)) {
		$tools{$k} = mean([ map { $_->{'tools'}{$k} // 0 } @{$rows} ]);
	}
	my $reads_per_patch = $tools{'patch'} > 0 ? $tools{'read'} / $tools{'patch'} : 0;
	$report{$mode} = {
		runs        => scalar @{$rows},
		finished    => 0 + $finished_n,
		test_pass   => 0 + $testpass_n,
		test_runs   => 0 + $with_tests,
		steps_med   => med([ map { $_->{'steps'} } @{$rows} ]),
		calls_med   => med([ map { $_->{'calls'} } @{$rows} ]),
		tin_med     => med([ map { $_->{'tin'} } @{$rows} ]),
		wall_med_s  => med([ map { $_->{'wall'} } @{$rows} ]),
		tools_mean  => \%tools,
		reads_per_patch => $reads_per_patch,
		cached_mean => mean([ map { $_->{'tcached'} // 0 } @{$rows} ]),
		cache_pct   => $cache_pct,
	};
}

if ($json_out) {
	print JSON::PP->new->canonical(1)->pretty(1)->encode({ days => $days + 0, modes => \%report }), "\n";
	exit 0;
}
printf "coding tools audit - last %d days, %d runs\n\n", $days, scalar @{$runs};
printf "%-9s %5s %9s %8s %9s %9s %8s\n", 'mode', 'runs', 'finished', 'steps', 'calls', 'tin', 'wall';
foreach my $mode (sort keys %report) {
	my $r = $report{$mode};
	printf "%-9s %5d %5d/%-3d %8.0f %9.0f %8.0f %7.0fs\n",
		$mode, $r->{'runs'}, $r->{'finished'}, $r->{'runs'},
		$r->{'steps_med'}, $r->{'calls_med'}, $r->{'tin_med'} / 1000, $r->{'wall_med_s'};
	printf "  cache %d%% of input (%.0f cached/run); tests %d/%d PASS; mean tools/run: grep %.1f (identifier %.1f, no match %.1f) locate %.1f semantic %.1f read %.1f (symbol %.1f) patch %.1f, reads/patch %.1f\n",
		$r->{'cache_pct'}, $r->{'cached_mean'},
		$r->{'test_pass'}, $r->{'test_runs'},
		$r->{'tools_mean'}{'grep'}, $r->{'tools_mean'}{'idgrep'}, $r->{'tools_mean'}{'nomatch'},
		$r->{'tools_mean'}{'locate'}, $r->{'tools_mean'}{'semantic'},
		$r->{'tools_mean'}{'read'}, $r->{'tools_mean'}{'symread'}, $r->{'tools_mean'}{'patch'},
		$r->{'reads_per_patch'};
}
