#!/usr/bin/perl

# Agent timing baseline audit: what full agent tasks took, by path class, size
# and model speed, from the landing task records and the model spend ledger.
# Phase 2 of the adaptive survey budget: background numbers before any
# allowance is tuned. Read-only: it reads the landing queue, the code index
# (when present) and the live database; it writes nothing.
#
#   perl scripts/agent_timing_audit.pl                 # the last 30 days
#   perl scripts/agent_timing_audit.pl --days 7
#   perl scripts/agent_timing_audit.pl --days 0        # all recorded landings
#   perl scripts/agent_timing_audit.pl --json
#   perl scripts/agent_timing_audit.pl --root /path --queue /path/land-queue
#   perl scripts/agent_timing_audit.pl --db /path/jawnos.db --index /path/code_index.db
#
# Sources:
# - landed tickets in <git-common-dir>/land-queue/*.json with a `task` record
#   (claim paths and start, scope original_at, survey turns/minutes/top-ups,
#   wall_s/claim_wall_s/wait_s/land_s and an optional model speed block);
# - a `landed` event in land.jsonl whose task record has no ticket file;
# - ai_spend rows (provider, model, tokens_out, ms) for house model calls,
#   giving output tokens per second per provider and model;
# - code index chunks under <root>/run/code_index.db (or the primary checkout's)
#   for chunk and line sizes, with current file line counts as the fallback.
#
# Exit: 0 a report (even when sources are missing) - 2 bad usage.

use strict;
use warnings;

# Job labels and DB/index paths are arbitrary text (em dashes, CJK, emoji).
# Give both output streams a UTF-8 layer so character strings are encoded on
# the way out instead of warning "Wide character in print".
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Cwd qw(abs_path);
use FindBin ();
use lib "$FindBin::Bin/../lib";
use JawnOS::DB;
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use POSIX qw(strftime);

require "$FindBin::Bin/land_lib.pl";

my %opt = (
	'days' => 30,
	'json' => 0,
);
GetOptions(
	'root=s'  => \$opt{'root'},
	'queue=s' => \$opt{'queue'},
	'db=s'    => \$opt{'db'},
	'index=s' => \$opt{'index'},
	'days=i'  => \$opt{'days'},
	'json'    => \$opt{'json'},
	'help'    => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) if $opt{'days'} < 0;

my ($root, $common) = resolve_root();
my $queue = (defined $opt{'queue'} && length $opt{'queue'}) ? $opt{'queue'} : "$common/land-queue";
my $db    = resolve_db($root);
my $index = resolve_index($root);
my $now    = time;
my $cutoff = $opt{'days'} > 0 ? $now - $opt{'days'} * 86400 : 0;
my $since  = $cutoff ? strftime('%Y-%m-%d %H:%M', localtime($cutoff)) : '';

my ($records, $stats) = collect_tasks($queue, $root, $cutoff);
my $idx = open_index($index);
enrich_records($records, $root, $idx);
my $spend = spend_summary($db, $cutoff);
eval { $idx->{'dbh'}->disconnect } if ref $idx eq 'HASH' && $idx->{'dbh'};

my (%classes, %file_buckets, %line_buckets, %chunk_buckets, %task_models, %ratios);
for my $r (@$records) {
	if (defined $r->{'survey_minutes'} && defined $r->{'wall_s'} && $r->{'wall_s'} > 0) {
		push @{ $ratios{'survey_share'} }, $r->{'survey_minutes'} / ($r->{'wall_s'} / 60);
	}
	if (defined $r->{'survey_minutes'} && defined $r->{'files'} && $r->{'files'} > 0) {
		push @{ $ratios{'survey_per_file'} }, $r->{'survey_minutes'} / $r->{'files'};
	}
	if (defined $r->{'survey_minutes'} && defined $r->{'lines'} && $r->{'lines'} > 0) {
		push @{ $ratios{'survey_per_100_lines'} }, $r->{'survey_minutes'} / ($r->{'lines'} / 100);
	}
	push @{ $file_buckets{ files_bucket($r->{'files'}) } }, $r;
	push @{ $line_buckets{ lines_bucket($r->{'lines'}) } }, $r;
	push @{ $chunk_buckets{ chunks_bucket($r->{'chunks'}) } }, $r;
	for my $c (@{ $r->{'classes'} || [] }) {
		push @{ $classes{$c} }, $r;
	}
	if (ref $r->{'speed'} eq 'HASH') {
		push @{ $task_models{ model_key($r->{'speed'}) } }, $r;
	}
}

my $overall = records_summary($records) || { tasks => 0 };
for my $k (sort keys %ratios) {
	$overall->{$k} = stats_for(@{ $ratios{$k} });
}
my %pclass = map { $_ => class_summary($_, $classes{$_}) } sort keys %classes;
my %fb = map { $_ => records_summary($file_buckets{$_}) } sort keys %file_buckets;
my %lb = map { $_ => records_summary($line_buckets{$_}) } sort keys %line_buckets;
my %cb = map { $_ => records_summary($chunk_buckets{$_}) } sort keys %chunk_buckets;
my %tm = map { $_ => task_model_summary($task_models{$_}) } sort keys %task_models;

my %out = (
	generated_at  => $now,
	root          => $root,
	queue         => $queue,
	days          => $opt{'days'},
	since         => ($since || 'all'),
	landed_tickets => $stats->{'tickets'},
	without_timing => $stats->{'without_timing'},
	event_only     => $stats->{'event_only'},
	tasks          => scalar @$records,
	index          => {
		available => $idx->{'available'} ? 1 : 0,
		path      => ($idx->{'path'} // ''),
		(defined $idx->{'note'} && length $idx->{'note'} ? (note => $idx->{'note'}) : ()),
	},
	overall       => $overall,
	path_classes  => \%pclass,
	file_buckets  => \%fb,
	line_buckets  => \%lb,
	chunk_buckets => \%cb,
	task_models   => \%tm,
	spend         => $spend,
);

if ($opt{'json'}) {
	print JSON::PP->new->canonical->encode(\%out), "\n";
	exit 0;
}

print 'agent timing baseline: ', scalar(@$records), ' task(s) over ', $opt{'days'}, ' day(s)',
	' (since ', ($since || 'all'), ")\n";
print "queue: $queue\n";
print 'landed tickets: ', $stats->{'tickets'}, '; without timing: ', $stats->{'without_timing'},
	'; event-only: ', $stats->{'event_only'}, "\n";
for my $k (qw(wall_s claim_wall_s survey_minutes survey_turns survey_share
	survey_per_file survey_per_100_lines wait_s land_s files lines chunks tokens_per_second)) {
	next unless defined $overall->{$k};
	print '  ', $k, ': ', fmt_stats($overall->{$k}), "\n";
}
if (%pclass) {
	print "by path class:\n";
	for my $c (sort keys %pclass) {
		my $s = $pclass{$c};
		printf "  %-10s tasks %-3d wall %s  survey %s  turns %s  files %s\n",
			$c, $s->{'tasks'}, fmt_stats($s->{'wall_s'}), fmt_stats($s->{'survey_minutes'}),
			fmt_stats($s->{'survey_turns'}), fmt_stats($s->{'files'});
	}
}
for my $row ([ 'by files', \%fb ], [ 'by lines', \%lb ], [ 'by chunks', \%cb ]) {
	my ($label, $map) = @$row;
	next unless %$map;
	print "$label:\n";
	for my $b (sort keys %$map) {
		my $s = $map->{$b};
		printf "  %-10s tasks %-3d wall %s  survey %s\n",
			$b, $s->{'tasks'}, fmt_stats($s->{'wall_s'}), fmt_stats($s->{'survey_minutes'});
	}
}
if (%tm) {
	print "task model speed:\n";
	for my $m (sort keys %tm) {
		printf "  %-40s tasks %-3d tok/s %s\n",
			$m, $tm{$m}{'tasks'}, fmt_stats($tm{$m}{'tokens_per_second'});
	}
}
if ($spend->{'available'}) {
	print 'ai_spend speed since ', ($spend->{'since'} || 'all'), ":\n";
	my $models = $spend->{'models'} || {};
	if (!%$models) {
		print '  ', ($spend->{'note'} || 'no timed model calls'), "\n";
	}
	else {
		my @timed = grep { ($models->{$_}{'timed_calls'} // 0) > 0 } sort keys %$models;
		if (!@timed) {
			print "  no timed model calls yet (ai_spend.ms lands for new calls after the update)\n";
		}
		for my $m (@timed) {
			my $s = $models->{$m};
			printf "  %-40s calls %-5d timed %-5d out %-8d tok/s %s\n",
				$m, $s->{'calls'}, $s->{'timed_calls'}, $s->{'tokens_out'},
				(defined $s->{'tokens_per_second'} ? $s->{'tokens_per_second'} : 'n/a');
		}
	}
}
else {
	print 'ai_spend speed: unavailable (', ($spend->{'note'} || 'no database'), ")\n";
}
print 'index: ', ($idx->{'available'} ? 'used ' . ($idx->{'path'} // '') : 'not used'), "\n";

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
agent_timing_audit.pl - read-only task timing baseline from landed tickets
  perl scripts/agent_timing_audit.pl [--days N] [--json]
                                     [--root DIR] [--queue DIR]
                                     [--db PATH] [--index PATH]
  --days N       only landings in the last N days (default 30; 0 means all)
  --root DIR     repo root (default this checkout)
  --queue DIR    landing queue dir (default <git-common-dir>/land-queue)
  --db PATH      house database (default <root>/database/jawnos.db)
  --index PATH   code index database (default <root>/run/code_index.db or the
                 primary checkout's); missing index falls back to file lines
  --json         one machine-readable JSON object
USAGE
	exit $code;
}

sub resolve_root {
	my ($rroot, $rcommon);
	if (defined $opt{'root'} && length $opt{'root'}) {
		$rroot = abs_path($opt{'root'}) || $opt{'root'};
		my ($rc, $out) = LandQueue::run_cmd('git', '-C', $rroot, 'rev-parse',
			'--path-format=absolute', '--git-common-dir');
		if ($rc == 0 && defined $out && $out =~ m{^/}) { $rcommon = $out }
		else { $rcommon = -d "$rroot/.git" ? "$rroot/.git" : $rroot }
	}
	else {
		my ($r, $c) = eval { LandQueue::repo() };
		if (defined $r && length $r) { $rroot = $r; $rcommon = $c }
		else {
			$rroot = abs_path('.') || '.';
			$rcommon = -d "$rroot/.git" ? "$rroot/.git" : $rroot;
		}
	}
	return ($rroot, $rcommon);
}

sub resolve_db {
	my ($rroot) = @_;
	if (defined $opt{'db'} && length $opt{'db'}) {
		my $p = $opt{'db'};
		return ($p =~ m{^/} ? $p : (abs_path($p) || $p));
	}
	my $primary = eval { LandQueue::primary_checkout($rroot) };
	if (defined $primary && length $primary && $primary ne $rroot
		&& -f "$primary/database/jawnos.db") {
		return "$primary/database/jawnos.db";
	}
	return "$rroot/database/jawnos.db";
}

sub resolve_index {
	my ($rroot) = @_;
	if (defined $opt{'index'} && length $opt{'index'}) {
		my $p = $opt{'index'};
		return ($p =~ m{^/} ? $p : (abs_path($p) || $p));
	}
	my $p = "$rroot/run/code_index.db";
	return $p if -f $p;
	my $primary = eval { LandQueue::primary_checkout($rroot) };
	if (defined $primary && length $primary && -f "$primary/run/code_index.db") {
		return "$primary/run/code_index.db";
	}
	return '';
}

sub num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $v;
}

sub round1 {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	$v = 0 + $v;
	return int($v * 10 + ($v >= 0 ? 0.5 : -0.5)) / 10;
}

sub collect_tasks {
	my ($qdir, $rroot, $cut) = @_;
	my @records;
	my %seen;
	my ($tickets, $without, $events_only) = (0, 0, 0);
	my $ticket_list = eval { LandQueue::tickets($qdir) } || [];
	for my $t (@$ticket_list) {
		next unless ref $t eq 'HASH';
		next unless ($t->{'state'} // '') eq 'landed';
		my $task = ref $t->{'task'} eq 'HASH' ? $t->{'task'} : undef;
		my $finished = num($t->{'finished_at'});
		my $when = $task ? num($task->{'landed_at'}) : undef;
		$when = $finished unless defined $when;
		next if $cut && defined $when && $when > 0 && $when < $cut;
		$tickets++;
		unless ($task) { $without++; next }
		my $rec = normalize_task($task, {
			id => (defined $t->{'id'} ? $t->{'id'} : ''),
			branch => (defined $t->{'branch'} ? $t->{'branch'} : ''),
			agent => (defined $t->{'agent'} ? $t->{'agent'} : ''),
			source => 'ticket',
			finished => $finished,
		});
		unless ($rec) { $without++; next }
		if (!@{ $rec->{'paths'} || [] } && defined $t->{'base'} && length $t->{'base'}
			&& defined $t->{'sha'} && length $t->{'sha'}) {
			my ($rc, $out) = LandQueue::run_cmd('git', '-C', $rroot, 'diff', '--name-only',
				$t->{'base'}, $t->{'sha'});
			if ($rc == 0 && defined $out && length $out) {
				my @p = grep { length } split /\n/, $out;
				if (@p) { $rec->{'paths'} = \@p; $rec->{'path_source'} = 'git diff' }
			}
		}
		push @records, $rec;
		my $id = defined $t->{'id'} ? "$t->{'id'}" : '';
		$seen{$id} = 1 if length $id;
	}
	my $event_list = eval { LandQueue::events($qdir) } || [];
	for my $e (@$event_list) {
		next unless ref $e eq 'HASH';
		next unless ($e->{'event'} // '') eq 'landed';
		my $id = defined $e->{'id'} ? "$e->{'id'}" : '';
		next if length $id && $seen{$id};
		my $task = ref $e->{'task'} eq 'HASH' ? $e->{'task'} : undef;
		next unless $task;
		my $when = num($task->{'landed_at'});
		$when = num($e->{'at'}) unless defined $when;
		next if $cut && defined $when && $when > 0 && $when < $cut;
		my $rec = normalize_task($task, {
			id => $id,
			branch => (defined $e->{'branch'} ? $e->{'branch'} : ''),
			agent => '',
			source => 'event',
			finished => $when,
		});
		next unless $rec;
		push @records, $rec;
		$events_only++;
		$seen{$id} = 1 if length $id;
	}
	return (\@records, {
		tickets => $tickets,
		without_timing => $without,
		event_only => $events_only,
	});
}

sub normalize_task {
	my ($task, $meta) = @_;
	my %r = (
		id     => ($meta->{'id'} // ''),
		branch => ($meta->{'branch'} // ''),
		agent  => ($meta->{'agent'} // ''),
		source => ($meta->{'source'} // ''),
	);
	for my $k (qw(wall_s claim_wall_s survey_minutes survey_turns survey_topups
		wait_s land_s original_at claim_started)) {
		my $v = num($task->{$k});
		$r{$k} = $v if defined $v;
	}
	my $finished = num($meta->{'finished'});
	$finished = num($task->{'landed_at'}) unless defined $finished;
	if (!defined $r{'wall_s'} && defined $r{'original_at'} && defined $finished
		&& $finished > $r{'original_at'}) {
		$r{'wall_s'} = int($finished) - int($r{'original_at'});
	}
	if (!defined $r{'claim_wall_s'} && defined $r{'claim_started'} && defined $finished
		&& $finished > $r{'claim_started'}) {
		$r{'claim_wall_s'} = int($finished) - int($r{'claim_started'});
	}
	my @paths;
	if (ref $task->{'claim_paths'} eq 'ARRAY') {
		@paths = grep { defined $_ && !ref $_ && length "$_" } @{ $task->{'claim_paths'} };
	}
	$r{'paths'} = \@paths;
	$r{'path_source'} = 'claim' if @paths;
	if (ref $task->{'speed'} eq 'HASH') {
		my %speed = %{ $task->{'speed'} };
		my $tps = num($speed{'tokens_per_second'});
		if (!defined $tps) {
			my $out = num($speed{'tokens_out'});
			my $ms  = num($speed{'model_ms'});
			$tps = round1($out / ($ms / 1000)) if defined $out && $out > 0 && defined $ms && $ms > 0;
		}
		$speed{'tokens_per_second'} = $tps if defined $tps;
		$r{'speed'} = \%speed;
	}
	my $timed = 0;
	for my $k (qw(wall_s claim_wall_s survey_minutes survey_turns wait_s land_s)) {
		$timed = 1 if defined $r{$k};
	}
	$timed = 1 if ref $r{'speed'} eq 'HASH' && defined $r{'speed'}{'tokens_per_second'};
	return $timed ? \%r : undef;
}

sub open_index {
	my ($path) = @_;
	my $label = defined $path ? $path : '';
	return { available => 0, path => $label, note => 'index not found' }
		unless length $label && -f $label;
	my $dbh = eval { JawnOS::DB->new(dbfile => $label)->dbh };
	return { available => 0, path => $label, note => 'could not open the index database' }
		unless $dbh;
	$dbh->{RaiseError} = 0;
	$dbh->{PrintError} = 0;
	$dbh->do('PRAGMA query_only = 1');
	$dbh->do('PRAGMA busy_timeout = 2000');
	my $have = eval {
		$dbh->selectrow_array("select count(*) from sqlite_master where type = 'table' and name = 'chunk'");
	};
	unless ($have) {
		eval { $dbh->disconnect };
		return { available => 0, path => $label, note => 'chunk table absent' };
	}
	my $sth = eval {
		$dbh->prepare('select count(*) as chunks, coalesce(max("end"), 0) as lines from chunk where path = ?');
	};
	unless ($sth) {
		eval { $dbh->disconnect };
		return { available => 0, path => $label, note => 'chunk table could not be queried' };
	}
	return { available => 1, path => $label, dbh => $dbh, sth => $sth };
}

sub enrich_records {
	my ($records, $rroot, $idx) = @_;
	my %cache;
	for my $r (@$records) {
		my (%seen, @paths);
		for my $p (@{ $r->{'paths'} || [] }) {
			next unless defined $p && !ref $p && length "$p";
			next if $seen{$p}++;
			push @paths, "$p";
		}
		$r->{'paths'} = \@paths;
		my (%classes, %cs);
		my ($lines, $chunks) = (0, 0);
		my ($have_lines, $have_chunks) = (0, 0);
		for my $p (@paths) {
			my $c = path_class($p);
			$classes{$c} = 1;
			$cs{$c} ||= { files => 0, lines => undef, chunks => undef };
			$cs{$c}{'files'}++;
			my $s = path_size($p, $rroot, $idx, \%cache);
			if (defined $s->{'lines'}) {
				$lines += $s->{'lines'};
				$have_lines = 1;
				$cs{$c}{'lines'} = ($cs{$c}{'lines'} // 0) + $s->{'lines'};
			}
			if (defined $s->{'chunks'}) {
				$chunks += $s->{'chunks'};
				$have_chunks = 1;
				$cs{$c}{'chunks'} = ($cs{$c}{'chunks'} // 0) + $s->{'chunks'};
			}
		}
		$r->{'classes'} = [ sort keys %classes ];
		$r->{'class_stats'} = \%cs;
		$r->{'files'} = @paths ? scalar(@paths) : undef;
		$r->{'lines'} = $have_lines ? $lines : undef;
		$r->{'chunks'} = $have_chunks ? $chunks : undef;
	}
}

sub path_size {
	my ($path, $rroot, $idx, $cache) = @_;
	return $cache->{$path} if exists $cache->{$path};
	my ($lines, $chunks);
	if (ref $idx eq 'HASH' && $idx->{'available'} && $idx->{'sth'}) {
		my $row = eval {
			my $sth = $idx->{'sth'};
			$sth->execute($path);
			my $r = $sth->fetchrow_arrayref;
			$sth->finish;
			$r;
		};
		if (ref $row eq 'ARRAY') {
			my $count = ($row->[0] // 0) + 0;
			$chunks = $count if $count > 0;
			my $end = ($row->[1] // 0) + 0;
			$lines = $end if $end > 0;
		}
	}
	if (!defined $lines) {
		my $file = "$rroot/$path";
		if (-f $file && -r $file && (-s $file // 0) <= 5_000_000 && open(my $fh, '<', $file)) {
			my $n = 0;
			my $last = "\n";
			while (my $line = <$fh>) {
				$n++;
				$last = substr($line, -1, 1);
			}
			close $fh;
			$n++ if $n > 0 && $last ne "\n";
			$lines = $n;
		}
	}
	$cache->{$path} = { lines => $lines, chunks => $chunks };
	return $cache->{$path};
}

sub path_class {
	my ($p) = @_;
	$p = '' unless defined $p;
	return 'docs'     if $p =~ m{^docs/} || $p =~ /\.md$/ || $p eq 'AGENTS.md';
	return 'tests'    if $p =~ m{^t/} || $p =~ m{^qa/};
	return 'scripts'  if $p =~ m{^scripts/};
	return 'domain'   if $p =~ m{^lib/JawnOS/Domain/};
	return 'manager'  if $p =~ m{^lib/JawnOS/Manager/};
	return 'controller' if $p =~ m{^lib/JawnOS/Controller/};
	return 'routes'   if $p =~ m{^lib/JawnOS/Routes/};
	return 'lib'      if $p =~ m{^lib/};
	return 'perl'     if $p =~ m{^perl/};
	return 'web'      if $p =~ m{^(?:public|templates)/};
	return 'engine'   if $p =~ m{^engine/};
	return 'desktop'  if $p =~ m{^desktop/};
	return 'firmware' if $p =~ m{^(?:jp|jt|jw)/};
	return 'other';
}

sub files_bucket {
	my ($n) = @_;
	return 'unknown' unless defined $n;
	return '0' if $n <= 0;
	return '1' if $n == 1;
	return '2-3' if $n <= 3;
	return '4-10' if $n <= 10;
	return '11+';
}

sub lines_bucket {
	my ($n) = @_;
	return 'unknown' unless defined $n;
	return '<=200' if $n <= 200;
	return '201-1000' if $n <= 1000;
	return '1001-3000' if $n <= 3000;
	return '3001+';
}

sub chunks_bucket {
	my ($n) = @_;
	return 'unknown' unless defined $n;
	return '<=5' if $n <= 5;
	return '6-20' if $n <= 20;
	return '21-60' if $n <= 60;
	return '61+';
}

sub model_key {
	my ($speed) = @_;
	my $provider = (defined $speed->{'provider'} && !ref $speed->{'provider'} && length "$speed->{'provider'}")
		? "$speed->{'provider'}" : '(unknown)';
	my $model = (defined $speed->{'model'} && !ref $speed->{'model'} && length "$speed->{'model'}")
		? "$speed->{'model'}" : '(unknown)';
	return "$provider/$model";
}

sub stats_for {
	my (@values) = @_;
	my @n = sort { $a <=> $b }
		grep { defined $_ && !ref $_ && "$_" =~ /^-?\d+(?:\.\d+)?$/ } @values;
	return undef unless @n;
	return {
		n   => scalar @n,
		min => round1($n[0]),
		p50 => round1(LandQueue::percentile(\@n, 0.5)),
		p90 => round1(LandQueue::percentile(\@n, 0.9)),
		p95 => round1(LandQueue::percentile(\@n, 0.95)),
		max => round1($n[-1]),
	};
}

sub records_summary {
	my ($list) = @_;
	my @r = @$list;
	return undef unless @r;
	my $tps = sub {
		my ($rec) = @_;
		return (ref $rec->{'speed'} eq 'HASH') ? $rec->{'speed'}{'tokens_per_second'} : undef;
	};
	return {
		tasks => scalar @r,
		wall_s => stats_for(map { $_->{'wall_s'} } @r),
		claim_wall_s => stats_for(map { $_->{'claim_wall_s'} } @r),
		survey_minutes => stats_for(map { $_->{'survey_minutes'} } @r),
		survey_turns => stats_for(map { $_->{'survey_turns'} } @r),
		wait_s => stats_for(map { $_->{'wait_s'} } @r),
		land_s => stats_for(map { $_->{'land_s'} } @r),
		files => stats_for(map { $_->{'files'} } @r),
		lines => stats_for(map { $_->{'lines'} } @r),
		chunks => stats_for(map { $_->{'chunks'} } @r),
		tokens_per_second => stats_for(map { $tps->($_) } @r),
	};
}

sub class_summary {
	my ($c, $list) = @_;
	my $base = records_summary($list);
	return undef unless $base;
	my @r = @$list;
	my $cs = sub {
		my ($rec, $field) = @_;
		my $x = $rec->{'class_stats'} && $rec->{'class_stats'}{$c};
		return ref $x eq 'HASH' ? $x->{$field} : undef;
	};
	$base->{'files'} = stats_for(map { $cs->($_, 'files') } @r);
	$base->{'lines'} = stats_for(map { $cs->($_, 'lines') } @r);
	$base->{'chunks'} = stats_for(map { $cs->($_, 'chunks') } @r);
	return $base;
}

sub task_model_summary {
	my ($list) = @_;
	my @r = @$list;
	return undef unless @r;
	return {
		tasks => scalar @r,
		tokens_per_second => stats_for(map { $_->{'speed'}{'tokens_per_second'} } @r),
		tokens_in => stats_for(map { $_->{'speed'}{'tokens_in'} } @r),
		tokens_out => stats_for(map { $_->{'speed'}{'tokens_out'} } @r),
		model_ms => stats_for(map { $_->{'speed'}{'model_ms'} } @r),
		wall_s => stats_for(map { $_->{'wall_s'} } @r),
		survey_minutes => stats_for(map { $_->{'survey_minutes'} } @r),
	};
}

sub spend_summary {
	my ($path, $cut) = @_;
	my %out = (available => 0, models => {});
	return { available => 0, models => {}, note => 'database not found' }
		unless defined $path && length $path && -f $path;
	$out{'path'} = $path;
	my $dbh = eval { JawnOS::DB->new(dbfile => $path)->dbh };
	unless ($dbh) {
		$out{'note'} = 'could not open the database';
		return \%out;
	}
	$dbh->{RaiseError} = 0;
	$dbh->{PrintError} = 0;
	$dbh->do('PRAGMA query_only = 1');
	$dbh->do('PRAGMA busy_timeout = 2000');
	my $cols = eval { $dbh->selectall_arrayref('PRAGMA table_info(ai_spend)') } || [];
	my %col = map { $_->[1] => 1 } grep { ref $_ eq 'ARRAY' && @$_ > 1 } @$cols;
	unless (keys %col) {
		eval { $dbh->disconnect };
		$out{'note'} = 'ai_spend table absent';
		return \%out;
	}
	unless ($col{'ms'}) {
		eval { $dbh->disconnect };
		$out{'available'} = 1;
		$out{'note'} = 'ai_spend has no ms column yet';
		return \%out;
	}
	my $since = $cut ? strftime('%Y-%m-%d %H:%M', localtime($cut)) : '';
	my $where = ($since && $col{'minute'}) ? 'where minute >= ?' : '';
	my @bind = $where ? ($since) : ();
	my $tin  = $col{'tokens_in'} ? 'tokens_in' : '0';
	my $tout = $col{'tokens_out'} ? 'tokens_out' : '0';
	my $tc   = $col{'tokens_cached'} ? 'tokens_cached' : '0';
	my $sql = 'select provider, model, count(*) as calls,'
		. ' sum(case when ms > 0 then 1 else 0 end) as timed_calls,'
		. " coalesce(sum(case when ms > 0 then $tin else 0 end), 0) as tokens_in,"
		. " coalesce(sum(case when ms > 0 then $tout else 0 end), 0) as tokens_out,"
		. " coalesce(sum(case when ms > 0 then $tc else 0 end), 0) as tokens_cached,"
		. ' coalesce(sum(case when ms > 0 then ms else 0 end), 0) as ms'
		. ' from ai_spend ' . $where . ' group by provider, model order by provider, model';
	my $rows = eval { $dbh->selectall_arrayref($sql, { Slice => {} }, @bind) };
	eval { $dbh->disconnect };
	unless (ref $rows eq 'ARRAY') {
		$out{'note'} = 'ai_spend query failed';
		return \%out;
	}
	my %models;
	my %tot = (calls => 0, timed_calls => 0, tokens_in => 0, tokens_out => 0, tokens_cached => 0, ms => 0);
	for my $r (@$rows) {
		next unless ref $r eq 'HASH';
		my $provider = (defined $r->{'provider'} && length "$r->{'provider'}") ? "$r->{'provider'}" : '(unknown)';
		my $model = (defined $r->{'model'} && length "$r->{'model'}") ? "$r->{'model'}" : '(unknown)';
		my $key = "$provider/$model";
		my %entry = (
			provider => $provider,
			model => $model,
			calls => int($r->{'calls'} || 0),
			timed_calls => int($r->{'timed_calls'} || 0),
			tokens_in => int($r->{'tokens_in'} || 0),
			tokens_out => int($r->{'tokens_out'} || 0),
			tokens_cached => int($r->{'tokens_cached'} || 0),
			ms => int($r->{'ms'} || 0),
		);
		$entry{'tokens_per_second'} = $entry{'ms'} > 0 && $entry{'tokens_out'} > 0
			? round1($entry{'tokens_out'} / ($entry{'ms'} / 1000)) : undef;
		$models{$key} = \%entry;
		for my $k (qw(calls timed_calls tokens_in tokens_out tokens_cached ms)) {
			$tot{$k} += $entry{$k};
		}
	}
	$out{'available'} = 1;
	$out{'since'} = ($since || 'all');
	$out{'models'} = \%models;
	$out{'calls'} = $tot{'calls'};
	$out{'timed_calls'} = $tot{'timed_calls'};
	$out{'tokens_in'} = $tot{'tokens_in'};
	$out{'tokens_out'} = $tot{'tokens_out'};
	$out{'tokens_cached'} = $tot{'tokens_cached'};
	$out{'ms'} = $tot{'ms'};
	$out{'tokens_per_second'} = $tot{'ms'} > 0 && $tot{'tokens_out'} > 0
		? round1($tot{'tokens_out'} / ($tot{'ms'} / 1000)) : undef;
	return \%out;
}

sub fmt_stats {
	my ($s) = @_;
	return 'n=0' unless ref $s eq 'HASH';
	return 'n=' . ($s->{'n'} // 0)
		. ' p50=' . (defined $s->{'p50'} ? $s->{'p50'} : 'n/a')
		. ' p90=' . (defined $s->{'p90'} ? $s->{'p90'} : 'n/a')
		. ' p95=' . (defined $s->{'p95'} ? $s->{'p95'} : 'n/a');
}
