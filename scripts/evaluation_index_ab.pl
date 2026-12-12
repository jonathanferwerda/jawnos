#!/usr/bin/perl
# evaluation_index_ab.pl - compare Evaluation reports with and without analogues.
#
#   perl scripts/evaluation_index_ab.pl [--days N] [--json] [--help]
#
# In A/B mode the agent labels each report semantic_mode = ab and
# semantic_arm = index or none. This read-only report groups those reports and
# compares the observable cost and shape: runs, tokens, analogues, report
# length, links/autolinks/prunes and errors. It does not claim a quality win;
# it shows whether the arms are balanced enough to read, and where to look next.
#
# It reads evaluation_history, opens the sealed reports and writes nothing.

use strict;
use warnings;
use FindBin;
use JSON::PP ();

sub _ab_num {
	my ($value) = @_;
	return 0 unless defined $value && $value =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

# Pure: reports in, arm summary out. A test drives this without a database.
sub evaluation_index_ab_report {
	my ($reports, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $since = $opts->{'since'} || 0;
	my %arms;
	foreach my $arm ( qw(index none) ) {
		$arms{$arm} = {
			arm => $arm, n => 0, tokens_in => 0, tokens_out => 0, tokens => 0,
			analogues => 0, text_chars => 0, links => 0, autolinks => 0,
			prunes => 0, errors => 0,
		};
	}
	foreach my $report ( @{ ref $reports eq 'ARRAY' ? $reports : [] } ) {
		next unless ref $report eq 'HASH';
		my $arm = $report->{'semantic_arm'} // '';
		next unless length $arm;
		next if $since && (($report->{'timestamp'} || 0) + 0) < $since;
		my $a = $arms{$arm} ||= {
			arm => $arm, n => 0, tokens_in => 0, tokens_out => 0, tokens => 0,
			analogues => 0, text_chars => 0, links => 0, autolinks => 0,
			prunes => 0, errors => 0,
		};
		$a->{'n'}++;
		$a->{'tokens_in'} += _ab_num($report->{'tokens_in'});
		$a->{'tokens_out'} += _ab_num($report->{'tokens_out'});
		$a->{'tokens'} += _ab_num($report->{'tokens'});
		$a->{'analogues'} += _ab_num($report->{'analogue_count'});
		$a->{'text_chars'} += length($report->{'text'} // '');
		$a->{'links'}++ if ref $report->{'linked'} eq 'HASH' || $report->{'linked'};
		$a->{'autolinks'} += ref $report->{'autolinked'} eq 'ARRAY' ? scalar @{$report->{'autolinked'}} : 0;
		$a->{'prunes'} += ref $report->{'pruned'} eq 'ARRAY' ? scalar @{$report->{'pruned'}} : 0;
		$a->{'errors'}++ if $report->{'error'};
	}
	foreach my $a ( values %arms ) {
		my $n = $a->{'n'} || 1;
		$a->{'tokens_avg'} = sprintf('%.1f', $a->{'tokens'} / $n);
		$a->{'tokens_in_avg'} = sprintf('%.1f', $a->{'tokens_in'} / $n);
		$a->{'tokens_out_avg'} = sprintf('%.1f', $a->{'tokens_out'} / $n);
		$a->{'analogues_avg'} = sprintf('%.2f', $a->{'analogues'} / $n);
		$a->{'text_chars_avg'} = sprintf('%.0f', $a->{'text_chars'} / $n);
	}
	return {
		since => $since,
		arms => { map { $_ => $arms{$_} } sort keys %arms },
	};
}

sub main {
	my (@argv) = @_;
	my ($days, $json, $help) = (28, 0, 0);
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--days' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) { $days = $argv[$i + 1] }
		elsif ($arg eq '--json') { $json = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $help = 1 }
	}
	if ($help) {
		print <<'USAGE';
evaluation_index_ab.pl - compare Evaluation reports with and without analogues

  perl scripts/evaluation_index_ab.pl [--days N] [--json]

  --days N   calendar days back (default 28)
  --json     the machine form
  --help     this text

Reads the sealed report history. Groups semantic_arm (index vs none) and reports
runs, tokens, analogues, report length, links/autolinks/prunes and errors.
Writes nothing.
USAGE
		return 0;
	}
	chdir "$FindBin::Bin/.." or die "evaluation_index_ab: cannot find the jawnos root: $!\n";
	require './perl/subroutines.pl';
	my $now = &subs::rightNow();
	my $since = $now - $days * 86400000;
	my $reports = eval { &subs::evaluation_history_reports('*', 5000, $since) } || [];
	my $report = &evaluation_index_ab_report($reports, { since => $since });
	$report->{'days'} = $days;
	$report->{'generated_at'} = $now;
	if ($json) {
		print JSON::PP->new->canonical->encode($report), "\n";
		return 0;
	}
	print "Evaluation index A/B - $days days, read-only\n";
	print "Nothing is written.\n\n";
	printf "%-8s %5s %10s %10s %10s %8s %7s %7s %7s\n",
		'arm', 'runs', 'tokens/run', 'analogues', 'chars/run', 'links', 'autolinks', 'prunes', 'errors';
	foreach my $arm ( sort keys %{ $report->{'arms'} } ) {
		my $a = $report->{'arms'}->{$arm};
		printf "%-8s %5d %10s %10s %10s %8d %7d %7d %7d\n",
			$arm, $a->{'n'}, $a->{'tokens_avg'}, $a->{'analogues_avg'},
			$a->{'text_chars_avg'}, $a->{'links'}, $a->{'autolinks'}, $a->{'prunes'}, $a->{'errors'};
	}
	if (($report->{'arms'}->{'index'} || {})->{'n'} && ($report->{'arms'}->{'none'} || {})->{'n'}) {
		print "\nBoth arms are present; compare cost and link/prune shape, not just length.\n";
	} else {
		print "\nOne arm is thin or absent; wait for the switchback to fill both.\n";
	}
	return 0;
}

exit main(@ARGV) unless caller;
