#!/usr/bin/perl
# eta_refresh.pl - keep every roadmap's dated ETA total line current.
#
# Each roadmap root job carries, at the top of its body, a line like:
#   ETA remaining: ~15w2d (sum of 14 estimated open slices of 20 open;
#   calibration x1.5 from 12 done job(s), 2026-12-29).
# The live ETA chip on the board always recomputes that total; this dated
# line in the body is the snapshot of record, and it goes stale as slices
# complete or estimates change. This script is the periodic refresh
# (daily utility slot `eta_refresh`, or by hand):
#
#   perl scripts/eta_refresh.pl [--root DIR] [--agent ID] [--no-report]
#                               [--dry-run] [--json]
#
# It never folds the calibration factor into a slice's estimate_s (the
# ratio actual/estimate is the calibration signal — see eta_annotate_jobs
# in agent_jobs.pl). It only rewrites the roadmap's top line when the
# computed values actually changed, so a second run is a no-op. Roadmap
# totals that moved more than 20% since the previous line, and slices
# whose label calibration diverges from the overall factor by more than
# 2x, are collected into one report job (task eta-refresh-report).
#
# Exit: 0 ok - 1 a board read/write failed - 2 usage.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);

# CLI text is arbitrary Unicode; layer encodes character strings on the way out
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt = ( root => undef, agent => 'eta-refresh', dry_run => 0, json => 0,
	report => 1, help => 0 );
GetOptions(
	'root=s'    => \$opt{'root'},
	'agent=s'   => \$opt{'agent'},
	'report!'   => \$opt{'report'},
	'dry-run'   => \$opt{'dry_run'},
	'json'      => \$opt{'json'},
	'help|h'    => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

my $root = defined $opt{'root'} && length $opt{'root'} ? abs_path($opt{'root'}) : repo_root();
fail(1, 'not in a git checkout (pass --root DIR)')
	unless defined $root && length $root && -d $root;
my $agent = length($opt{'agent'} // '') ? $opt{'agent'} : 'eta-refresh';
my $JSON = JSON::PP->new->utf8;
# stdout JSON must be characters so the output layer encodes it once
my $JSON_OUT = JSON::PP->new->canonical;

my ($lrc, $lout, $lerr) = run_jobs($root, 'list', '--all', '--json');
fail(1, "could not read the job board (exit $lrc): " . (length($lout) ? $lout : $lerr)) if $lrc != 0;
my $listed = eval { $JSON->decode($lout) };
fail(1, 'could not parse the job board JSON') unless ref $listed eq 'HASH' && ref $listed->{'jobs'} eq 'ARRAY';
my @jobs = @{ $listed->{'jobs'} };
my $cal = (ref $listed->{'calibration'} eq 'HASH') ? $listed->{'calibration'} : {};
my $factor = fmt_factor($cal->{'factor'});
my $samples = (defined $cal->{'samples'} && $cal->{'samples'} =~ /^\d+$/) ? int($cal->{'samples'}) : 0;

my %kids;
for my $j (@jobs) {
	next unless ref $j eq 'HASH' && defined $j->{'parent_id'} && length $j->{'parent_id'};
	push @{ $kids{ $j->{'parent_id'} } }, $j;
}
my $descendants = sub {
	my ($id) = @_;
	my (@out, %seen);
	my $walk;
	$walk = sub {
		my ($pid) = @_;
		for my $k (@{ $kids{$pid} || [] }) {
			next if $seen{ $k->{'id'} // '' }++;
			push @out, $k;
			$walk->($k->{'id'});
		}
	};
	$walk->($id);
	return \@out;
};

my $today = POSIX::strftime('%Y-%m-%d', localtime);

my (@refreshed, @unchanged, @moved, @divergences, @failed, @lines);
my $overall = (defined $cal->{'factor'} && $cal->{'factor'} =~ /^[\d.]+$/ && $cal->{'factor'} > 0)
	? $cal->{'factor'} : undef;

for my $j (sort { ($a->{'id'} // '') cmp ($b->{'id'} // '') } @jobs) {
	next unless _is_roadmap_root($j);
	my $rem = (defined $j->{'eta_remaining_s'} && $j->{'eta_remaining_s'} =~ /^\d+$/)
		? int($j->{'eta_remaining_s'}) : 0;
	next unless $rem > 0;
	my $open = [ grep { ($_->{'status'} // 'open') ne 'done' } @{ $descendants->($j->{'id'}) } ];
	my $n_est = grep { defined $_->{'estimate_s'} && $_->{'estimate_s'} =~ /^\d+$/ } @$open;
	my $line = "ETA remaining: ~" . duration_text($rem)
		. " (sum of $n_est estimated open slices of " . scalar(@$open)
		. " open; calibration x$factor from $samples done job(s), $today).";
	my $body = $j->{'body'} // '';
	my ($old_total) = parse_eta_line($body);
	if (defined $old_total && eta_line_matches($body, $line)) {
		push @unchanged, $j->{'id'};
		next;
	}
	my $moved = (defined $old_total && $old_total > 0 && abs($rem - $old_total) / $old_total > 0.2) ? 1 : 0;
	my $new_body = rewrite_eta_line($body, $line);
	if ($opt{'dry_run'}) {
		push @refreshed, $j->{'id'};
		push @moved, { id => $j->{'id'}, title => ($j->{'title'} // ''), old_s => $old_total, new_s => $rem } if $moved;
		next;
	}
	my ($urc, $uout, $uerr) = run_jobs($root, 'update', '--id', $j->{'id'}, '--body', $new_body, '--json');
	my $uans = eval { $JSON->decode($uout) };
	if ($urc == 0 && ref $uans eq 'HASH' && $uans->{'ok'}) {
		push @refreshed, $j->{'id'};
		push @moved, { id => $j->{'id'}, title => ($j->{'title'} // ''), old_s => $old_total, new_s => $rem } if $moved;
	}
	else {
		push @failed, { id => $j->{'id'}, error => (length($uerr) ? $uerr : (length($uout) ? $uout : "exit $urc")) };
	}
}

# Slices whose label cohort calibrates very differently from the board
# overall are worth a human look; the refresh reports but never rewrites
# their estimates.
if (defined $overall) {
	for my $j (@jobs) {
		next unless ($j->{'status'} // 'open') ne 'done';
		next unless defined $j->{'estimate_s'} && $j->{'estimate_s'} =~ /^\d+$/ && $j->{'estimate_s'} > 0;
		my $src = $j->{'eta_factor_source'} // '';
		next unless $src =~ /^label:(.+)$/;
		my $row = $cal->{'by_label'}{ lc $1 };
		next unless $row && defined $row->{'factor'} && $row->{'factor'} > 0;
		my $ratio = $row->{'factor'} / $overall;
		next unless $ratio > 2 || $ratio < 0.5;
		push @divergences, {
			id => $j->{'id'}, title => ($j->{'title'} // ''), label => lc $1,
			label_factor => $row->{'factor'} + 0, overall_factor => $overall + 0,
		};
	}
}

my $report_job;
if ($opt{'report'} && (@moved || @divergences) && !$opt{'dry_run'}) {
	my @report_lines = ("ETA refresh report $today (calibration x$factor from $samples done job(s)).", '');
	if (@moved) {
		push @report_lines, 'Roadmap totals moved more than 20% since their previous ETA line:';
		push @report_lines, map { "- job $_->{'id'} ($_->{'title'}): ~" . duration_text($_->{'old_s'} // 0) . " -> ~" . duration_text($_->{'new_s'} // 0) } @moved;
		push @report_lines, '';
	}
	if (@divergences) {
		push @report_lines, 'Slices whose label calibration diverges from the overall factor by more than 2x (re-estimate by hand if their scope changed):';
		push @report_lines, map { "- job $_->{'id'} ($_->{'title'}): label $_->{'label'} x$_->{'label_factor'} vs overall x$_->{'overall_factor'}" } @divergences;
	}
	my $report_body = join("\n", @report_lines);
	my ($existing) = grep { ($_->{'task'} // '') eq 'eta-refresh-report' && ($_->{'status'} // '') ne 'done' } @jobs;
	my @argv;
	if ($existing) {
		@argv = ('update', '--id', $existing->{'id'}, '--body', $report_body, '--json');
	}
	else {
		@argv = ('post', '--json', '--agent', $agent,
			'--title', 'ETA refresh report: roadmap totals moved or slice calibrations diverge',
			'--body', $report_body, '--label', 'job', '--task', 'eta-refresh-report');
	}
	my ($rrc, $rout, $rerr) = run_jobs($root, @argv);
	my $rans = eval { $JSON->decode($rout) };
	if ($rrc == 0 && ref $rans eq 'HASH' && $rans->{'ok'}) {
		my $job = (ref $rans->{'job'} eq 'HASH') ? $rans->{'job'} : $existing;
		$report_job = $job->{'id'} if ref $job eq 'HASH';
	}
	else {
		push @failed, { id => ($existing ? $existing->{'id'} : ''), error => (length($rerr) ? $rerr : 'report update failed') };
	}
}

my $summary = "eta_refresh: " . scalar(@refreshed) . " refreshed, " . scalar(@unchanged) . " unchanged"
	. ", " . scalar(@moved) . " moved, " . scalar(@divergences) . " divergences"
	. (defined $report_job ? ", report job $report_job" : '')
	. ($opt{'dry_run'} ? ' (dry-run)' : '');

if ($opt{'json'}) {
	print $JSON_OUT->encode({
		ok => (@failed ? JSON::PP::false : JSON::PP::true),
		dry_run => ($opt{'dry_run'} ? JSON::PP::true : JSON::PP::false),
		refreshed => \@refreshed, unchanged => \@unchanged,
		moved => \@moved, divergences => \@divergences, failed => \@failed,
		(defined $report_job ? (report_job => $report_job) : ()),
		summary => $summary,
	}), "\n";
}
else {
	print "$summary\n";
	for my $f (@failed) { print STDERR "FAILED $_->{'id'}: $_->{'error'}\n" for $f; }
}
exit(@failed ? 1 : 0);

sub _is_roadmap_root {
	my ($j) = @_;
	return 0 unless ref $j eq 'HASH';
	return 0 if defined $j->{'parent_id'} && length $j->{'parent_id'};
	my %labels = map { lc($_) => 1 } grep { defined && !ref } @{ (ref $j->{'labels'} eq 'ARRAY') ? $j->{'labels'} : [] };
	return $labels{'roadmap'} ? 1 : 0;
}

sub fmt_factor {
	my ($f) = @_;
	return '1' unless defined $f && !ref $f && $f =~ /^[\d.]+$/ && $f > 0;
	my $s = sprintf('%.3f', $f);
	$s =~ s/0+$// if $s =~ /\./;
	$s =~ s/\.$//;
	return length $s ? $s : '0';
}

sub duration_text {
	my ($s) = @_;
	$s = int($s || 0);
	return '0s' if $s <= 0;
	my $out = '';
	for my $pair ([604800, 'w'], [86400, 'd'], [3600, 'h'], [60, 'm'], [1, 's']) {
		my ($v, $u) = @$pair;
		if ($s >= $v) { $out .= int($s / $v) . $u; $s %= $v; }
	}
	return $out;
}

sub parse_duration_text {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	my %mult = (w => 604800, d => 86400, h => 3600, m => 60, s => 1);
	my $rest = "$text";
	my $total = 0;
	my $seen = 0;
	while ($rest =~ s/^(\d+)([wdhms])//) { $total += $1 * $mult{$2}; $seen++; }
	return ($seen && !length $rest) ? $total : undef;
}

# The previous total in the body's ETA line, undef when there is none.
sub parse_eta_line {
	my ($body) = @_;
	return undef unless defined $body && $body =~ /^ETA remaining: ~(\S+) \(sum of /;
	return parse_duration_text($1);
}

# Values equal (date ignored): the existing line already says this.
sub eta_line_matches {
	my ($body, $line) = @_;
	my $strip = sub {
		my ($s) = @_;
		$s =~ s/, \d{4}-\d{2}-\d{2}\)\./, DATE)./;
		return $s;
	};
	return 0 unless defined $body && $body =~ /^(ETA remaining: .*)$/m;
	return $strip->($1) eq $strip->($line) ? 1 : 0;
}

sub rewrite_eta_line {
	my ($body, $line) = @_;
	$body = '' unless defined $body;
	if ($body =~ /^ETA remaining: /) {
		$body =~ s/^ETA remaining: .*$/$line/m;
		return $body;
	}
	return length $body ? "$line\n\n$body" : "$line\n";
}

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
eta_refresh.pl - keep every roadmap's dated ETA total line current

  perl scripts/eta_refresh.pl [--root DIR] [--agent ID] [--no-report]
                              [--dry-run] [--json]

For every roadmap root job with estimated open slices, recomputes the
remaining ETA (agent_jobs.pl's own calibration) and rewrites the
"ETA remaining: ..." first line of the body when the values changed.
A run with no board changes writes nothing. Roadmap totals that moved
more than 20%, and slices whose label calibration diverges from the
overall factor by more than 2x, are collected into one report job
(task eta-refresh-report). Runs daily as the eta_refresh utility slot.
USAGE
	exit $code;
}

sub fail {
	my ($code, $msg) = @_;
	$msg =~ s/\n$//;
	print STDERR "eta_refresh: $msg\n";
	exit $code;
}

sub repo_root {
	my $cwd = getcwd();
	return undef unless defined $cwd && length $cwd;
	my ($code, $out) = run_git($cwd, 'rev-parse', '--show-toplevel');
	$out =~ s/\s+$//;
	return undef unless $code == 0 && length $out;
	return abs_path($out);
}

sub run_git {
	my ($dir, @argv) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, 'git', '-C', $dir, @argv);
	close $in;
	local $/;
	my $o = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $o);
}

sub run_jobs {
	my ($dir, @argv) = @_;
	my $script = "$dir/scripts/agent_jobs.pl";
	return (1, '', "no scripts/agent_jobs.pl in $dir") unless -f $script;
	my $old = getcwd();
	chdir($dir) or return (1, '', "chdir $dir: $!");
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, $script, @argv) };
	if (!$pid) {
		my $e = $@;
		chdir($old) if defined $old;
		return (1, '', "could not run agent_jobs.pl: $e");
	}
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $code = $? >> 8;
	chdir($old) if defined $old;
	return ($code, $o, $e);
}
