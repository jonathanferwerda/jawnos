#!/usr/bin/perl

# roadmap_jobs_seed.pl - seed the shared job board from the active roadmaps.
#
# docs/roadmap.md is the single entry point for product work. This reads its
# "This season" table and its "Documents, by status" table and posts one job
# for every open season step and every active/under-way roadmap document, so
# the IDE Claims whiteboard shows the active roadmap work. Re-running is safe:
# a job whose task slug already exists is skipped.
#
#   perl scripts/roadmap_jobs_seed.pl [--root DIR] [--roadmap FILE]
#                                     [--agent ID] [--dry-run] [--json]
#
# Exit: 0 ok - 1 roadmap missing or a post failed - 2 usage.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Basename qw(basename);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

my %opt = ( root => undef, roadmap => undef, agent => undef, dry_run => 0, json => 0, help => 0 );
GetOptions(
	'root=s'    => \$opt{'root'},
	'roadmap=s' => \$opt{'roadmap'},
	'agent=s'   => \$opt{'agent'},
	'dry-run'   => \$opt{'dry_run'},
	'json'      => \$opt{'json'},
	'help|h'    => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

my $root = defined $opt{'root'} && length $opt{'root'} ? abs_path($opt{'root'}) : repo_root();
fail(1, 'not in a git checkout (pass --root DIR)') unless defined $root && length $root && -d $root;
my $roadmap_path = defined $opt{'roadmap'} && length $opt{'roadmap'} ? $opt{'roadmap'} : "$root/docs/roadmap.md";
fail(1, "roadmap not found: $roadmap_path") unless -f $roadmap_path;
my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'}
	: (defined $ENV{'JAWNOS_AGENT'} && length $ENV{'JAWNOS_AGENT'} ? $ENV{'JAWNOS_AGENT'} : 'roadmap-seed');

my $JSON = JSON::PP->new->utf8;
my @candidates = parse_roadmap($roadmap_path);
fail(1, "no active roadmaps found in $roadmap_path") unless @candidates;

my ($rc, $list_out, $list_err) = run_jobs($root, 'list', '--all', '--json');
fail(1, "could not read the job board (exit $rc): " . (length($list_out) ? $list_out : $list_err)) if $rc != 0;
my $listed = eval { $JSON->decode($list_out) };
fail(1, 'could not parse the job board JSON') unless ref $listed eq 'HASH' && ref $listed->{'jobs'} eq 'ARRAY';
my (%have_task, %have_title);
for my $j (@{ $listed->{'jobs'} }) {
	next unless ref $j eq 'HASH';
	$have_task{ $j->{'task'} // '' } = $j if defined $j->{'task'} && length $j->{'task'};
	$have_title{ $j->{'title'} // '' } = $j if defined $j->{'title'} && length $j->{'title'};
}

my (@posted, @skipped, @failed);
for my $c (@candidates) {
	my $existing = $have_task{ $c->{'task'} } || $have_title{ $c->{'title'} };
	if ($existing) {
		push @skipped, { id => $existing->{'id'}, title => $existing->{'title'}, task => $c->{'task'} };
		next;
	}
	if ($opt{'dry_run'}) {
		push @posted, { id => '', title => $c->{'title'}, task => $c->{'task'} };
		next;
	}
	my @argv = ( 'post', '--json', '--agent', $agent,
		'--title', $c->{'title'}, '--body', $c->{'body'},
		'--label', join(',', @{ $c->{'labels'} }), '--paths', join(',', @{ $c->{'paths'} }),
		'--task', $c->{'task'} );
	my ($code, $out, $err) = run_jobs($root, @argv);
	my $ans = eval { $JSON->decode($out) };
	if ($code == 0 && ref $ans eq 'HASH' && ref $ans->{'job'} eq 'HASH') {
		my $job = $ans->{'job'};
		$have_task{ $job->{'task'} } = $job;
		$have_title{ $job->{'title'} } = $job;
		push @posted, { id => $job->{'id'}, title => $job->{'title'}, task => $job->{'task'} };
	}
	else {
		push @failed, { title => $c->{'title'}, task => $c->{'task'}, error => (length($err) ? $err : (length($out) ? $out : "exit $code")) };
	}
}

if ($opt{'json'}) {
	print $JSON->encode({
		ok      => (@failed ? JSON::PP::false : JSON::PP::true),
		dry_run => ($opt{'dry_run'} ? JSON::PP::true : JSON::PP::false),
		posted  => \@posted,
		skipped => \@skipped,
		failed  => \@failed,
	}), "\n";
}
else {
	my $tag = $opt{'dry_run'} ? 'would post' : 'posted';
	for my $p (@posted) {
		print $tag, ' ', (length($p->{'id'} // '') ? $p->{'id'} . '  ' : ''), $p->{'task'}, '  ', $p->{'title'}, "\n";
	}
	for my $s (@skipped) {
		print 'present  ', ($s->{'id'} // ''), '  ', $s->{'task'}, '  ', $s->{'title'}, "\n";
	}
	for my $f (@failed) {
		print STDERR 'FAILED  ', $f->{'task'}, '  ', $f->{'title'}, ': ', $f->{'error'}, "\n";
	}
	printf "roadmap jobs: %d %s, %d already present, %d failed\n",
		scalar(@posted), $tag, scalar(@skipped), scalar(@failed);
}
exit(@failed ? 1 : 0);

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
roadmap_jobs_seed.pl - seed the shared job board from the active roadmaps

  perl scripts/roadmap_jobs_seed.pl [--root DIR] [--roadmap FILE]
                                    [--agent ID] [--dry-run] [--json]

Reads docs/roadmap.md and posts one job per open "This season" step and one per
active or under-way roadmap document in "Documents, by status". A job whose task
slug (season-step-N or roadmap-<doc>) already exists is skipped, so a re-run is
safe. --dry-run prints what it would post and writes nothing.

USAGE
	exit $code;
}

sub fail {
	my ($code, $msg) = @_;
	print STDERR "roadmap_jobs_seed: $msg\n";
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
	my $pid = eval { open3($in, $out, $err, 'git', '-C', $dir, @argv) };
	return (1, '') unless $pid;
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

sub parse_roadmap {
	my ($path) = @_;
	open(my $fh, '<:encoding(UTF-8)', $path) or return ();
	my @lines = <$fh>;
	close $fh;
	chomp @lines;
	my @out;

	my @season = table_rows(\@lines, qr/^\|\s*#\s*\|\s*Step\s*\|\s*Done when\s*\|/);
	for my $cells (@season) {
		my ($n, $step, $done) = @{$cells}[0, 1, 2];
		next unless defined $n && $n =~ /^\d+$/;
		next unless defined $step && length $step;
		next if defined $done && $done =~ /\bdone\b/i;
		my $step_txt = plain($step);
		next unless length $step_txt;
		my $done_txt = plain($done // '');
		push @out, {
			task   => "season-step-$n",
			title  => "This season: $step_txt",
			body   => 'Done when: ' . $done_txt . "\n\nSource: docs/roadmap.md (This season).",
			labels => [ 'roadmap', 'season' ],
			paths  => [ 'docs/roadmap.md' ],
		};
	}

	my @docs = table_rows(\@lines, qr/^\|\s*Doc\s*\|\s*Status\s*\|\s*Read it for\s*\|/);
	for my $cells (@docs) {
		my ($doc_cell, $status_cell, $read_for) = @{$cells}[0, 1, 2];
		next unless defined $doc_cell;
		my ($doc) = $doc_cell =~ /`([^`]+)`/;
		$doc //= $doc_cell;
		$doc =~ s/^\s+|\s+$//g;
		next unless $doc =~ m{^docs/[\w./-]+\.md$};
		my $status_raw = plain($status_cell // '');
		my $lc = lc $status_raw;
		next unless $lc =~ /\bactive\b|\bunder way\b/;
		next if $lc =~ /\b(?:paused|complete|completed|done|historical|built|deferred)\b/;
		my $base = basename($doc, '.md');
		my $status = $lc =~ /under way/ ? 'under way'
			: ($lc =~ /off-path/ ? 'active but off-path' : 'active');
		my $read = plain($read_for // '');
		push @out, {
			task   => "roadmap-$base",
			title  => "Roadmap: $base ($status)",
			body   => "Status: $status_raw\nRead it for: $read\n\nSource: $doc",
			labels => [ 'roadmap' ],
			paths  => [ $doc ],
		};
	}
	return @out;
}

sub table_rows {
	my ($lines, $header_re) = @_;
	my $start = -1;
	for my $i (0 .. $#{$lines}) {
		if ($lines->[$i] =~ $header_re) { $start = $i; last; }
	}
	return () if $start < 0;
	my @rows;
	my $i = $start + 1;
	$i++ if $i <= $#{$lines} && $lines->[$i] =~ /^\s*\|\s*:?-{2,}/;
	for (; $i <= $#{$lines}; $i++) {
		my $l = $lines->[$i];
		last unless $l =~ /^\s*\|/;
		my @c = split /\|/, $l, -1;
		shift @c;
		pop @c;
		@c = map { my $x = $_; $x =~ s/^\s+|\s+$//g; $x } @c;
		next if @c && $c[0] =~ /^[-: ]+$/;
		push @rows, \@c;
	}
	return @rows;
}

sub plain {
	my ($s) = @_;
	$s //= '';
	$s =~ s/\*\*//g;
	$s =~ s/`//g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	return $s;
}
