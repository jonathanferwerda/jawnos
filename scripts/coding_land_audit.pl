#!/usr/bin/perl

# coding_land_audit.pl - which worktrees hold commits the trunk does not have.
#
#   perl scripts/coding_land_audit.pl [--root PATH] [--trunk REF]
#                                     [--prefix agent/] [--all] [--json]
#
# Read-only. A coding conversation commits and then lands through
# scripts/land_enqueue.pl; a run that used its turns between those two steps
# leaves a branch nobody queued, and nothing in the run record used to say so.
# This walks the repository's worktrees and reports each branch ahead of the
# trunk, newest commit first in the row's own fields. It never deletes,
# fetches, queues or touches a worktree: the panel's Queue press and the
# landing coordinator are the only writers.
#
# Exit: 0 with a report (even an empty one), 2 on usage. A git that cannot be
# read is reported in the row, not treated as a failure.

use strict;
use warnings;
use utf8;

use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Cwd qw(abs_path);

# Branch names and commit subjects are arbitrary Unicode: encode character
# strings on the way out instead of warning "Wide character in print".
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt;
GetOptions(
	\%opt,
	'root=s', 'trunk=s', 'prefix=s', 'all', 'json', 'help|h',
) or usage(2);
usage(0) if $opt{'help'};
usage(2) if @ARGV;

my $root = $opt{'root'} // (($ENV{'HOME'} // '') . '/jawnos');
my $abs = abs_path($root);
$root = $abs if defined $abs && length $abs;
my $trunk = $opt{'trunk'} // 'origin/working';
my $prefix = $opt{'prefix'} // 'agent/';

sub usage {
	my ($code) = @_;
	my $out = $code ? \*STDERR : \*STDOUT;
	print $out "usage: perl scripts/coding_land_audit.pl [--root PATH] [--trunk REF]\n"
		. "                                   [--prefix agent/] [--all] [--json]\n";
	exit $code;
}

# A list-form open: the paths come from git and never meet a shell.
sub git {
	my @cmd = @_;
	open(my $fh, '-|', @cmd) or return ('', 0);
	local $/;
	my $out = <$fh>;
	close $fh;
	$out = '' unless defined $out;
	return ($out, ($? == 0) ? 1 : 0);
}

my ($porcelain, $ok) = git('git', '-C', $root, 'worktree', 'list', '--porcelain');
unless ($ok) {
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({ ok => 0, root => $root, error => 'not a git checkout' }), "\n";
	}
	else {
		print "coding_land_audit: $root is not a git checkout\n";
	}
	exit 0;
}

my @worktrees;
my $row = {};
foreach my $line ( split /\n/, $porcelain ) {
	if ($line =~ /^worktree\s+(.+)$/) {
		push @worktrees, $row if $row->{'path'};
		$row = { path => $1 };
		next;
	}
	$row->{'head'} = $1 if $line =~ /^HEAD\s+(\S+)$/;
	$row->{'branch'} = $1 if $line =~ /^branch\s+refs\/heads\/(.+)$/;
}
push @worktrees, $row if $row->{'path'};
my $primary = $worktrees[0] ? $worktrees[0]{'path'} : '';

my @rows;
foreach my $wt ( @worktrees ) {
	next unless defined $wt->{'path'} && length $wt->{'path'};
	next if defined $primary && length $primary && $wt->{'path'} eq $primary;
	my $branch = $wt->{'branch'} // '';
	next unless length $branch;
	next if !$opt{'all'} && length $prefix && index($branch, $prefix) != 0;
	my ($ahead) = git('git', '-C', $wt->{'path'}, 'rev-list', '--count', "$trunk..HEAD");
	$ahead = 0 unless defined $ahead && $ahead =~ /^\d+$/;
	next unless $ahead > 0;
	my ($log) = git('git', '-C', $wt->{'path'}, 'log', '-1', '--date=short', '--format=%ad%x09%s');
	$log =~ s/\s+$//;
	my ($date, $subject) = split /\t/, ($log // ''), 2;
	push @rows, {
		ahead   => $ahead + 0,
		branch  => $branch,
		path    => $wt->{'path'},
		date    => ($date // ''),
		subject => ($subject // ''),
	};
}

@rows = sort { $b->{'ahead'} <=> $a->{'ahead'} || $a->{'branch'} cmp $b->{'branch'} } @rows;

if ($opt{'json'}) {
	print JSON::PP->new->canonical->encode({
		ok    => 1,
		root  => $root,
		trunk => $trunk,
		count => scalar(@rows),
		rows  => \@rows,
	}), "\n";
	exit 0;
}

print scalar(@rows) . ' unqueued branch' . (@rows == 1 ? '' : 'es') . " under $root (trunk $trunk)\n";
foreach my $r ( @rows ) {
	my $date = length $r->{'date'} ? $r->{'date'} . '  ' : '';
	print '  ' . $r->{'ahead'} . '  ' . $r->{'branch'} . '  ' . $r->{'path'}
		. '  ' . $date . $r->{'subject'} . "\n";
}
print "  (none)\n" unless @rows;
exit 0;
