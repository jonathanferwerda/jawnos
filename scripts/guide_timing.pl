#!/usr/bin/perl
# guide_timing.pl - where a Guide request spends its milliseconds.
#
#   perl scripts/guide_timing.pl [--days N] [--source S] [--limit N] [--json] [--help]
#
# Reads the machine-local guide_timing table and prints, for each front door
# (text, converse, companion, associate, ask, keyboard) and route, the request
# count and total time, the average cost of every named stage, and the slowest
# recent requests with their own breakdown. The same report is folded into
# guide_audit.pl; the maths and the rendering live in the GuideTiming domain
# module so the two commands cannot drift.
#
# Strictly read-only: it reads guide_timing and prints. No row, setting or file
# is written.
use strict;
use warnings;
use FindBin;
use Mojo::JSON qw(encode_json);
use Encode qw(decode);

# Timing report text is arbitrary Unicode. Give both output streams a UTF-8
# layer; Mojo::JSON returns UTF-8 bytes, so decode its JSON to characters
# before printing through the layer.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

sub main {
	my (@argv) = @_;
	my ($days, $limit, $source, $json, $help) = (1, 8, '', 0, 0);
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--days' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) {
			$days = $argv[$i + 1];
		}
		elsif ($arg eq '--limit' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) {
			$limit = $argv[$i + 1];
		}
		elsif ($arg eq '--source' && defined $argv[$i + 1] && length $argv[$i + 1]) {
			$source = $argv[$i + 1];
		}
		elsif ($arg eq '--json') { $json = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $help = 1 }
	}
	$days = 1 unless $days > 0;
	$limit = 8 unless $limit > 0;

	if ($help) {
		print <<'USAGE';
guide_timing.pl - where a Guide request spends its milliseconds (read-only)

  perl scripts/guide_timing.pl [--days N] [--source S] [--limit N] [--json]

  --days N     how many days back to report (default 1)
  --source S   only one front door: text, converse, companion, associate, ask,
               keyboard, or the listen route's own label
  --limit N    how many slow requests to list (default 8)
  --json       print the same report as one JSON object
  --help       this text

Reads the machine-local guide_timing table, which the Guide's four front doors
write (a typed turn, Converse, the companion bubble, the associate, and the
/manager/help/ask window) plus each whisper transcription. For every source it
prints the request count and total time, the average cost of each named stage
(whisper.server, whisper.cli, whisper.convert, model.call, prompt.system,
intent, ledger and the rest), and the slowest recent requests with their own
breakdown. It writes nothing.
USAGE
		return 0;
	}

	chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
	require './perl/subroutines.pl';

	my $now = &subs::rightNow();
	my $db_path = (defined &subs::database_path) ? eval { &subs::database_path() } : '';
	$db_path = '' unless defined $db_path;
	unless (length $db_path && -e $db_path) {
		print STDERR 'guide timing: no database at ' . ($db_path || '(unknown path)')
			. " - run this from the house's own tree\n";
		return 2;
	}

	my $since = $now - $days * 86400 * 1000;
	my $rows = eval {
		&subs::db_query(
			q{select * from guide_timing where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer) desc},
			$since, $now)->hashes->to_array;
	};
	unless (defined $rows) {
		print STDERR "guide timing: guide_timing could not be read (has the migration run?)\n";
		return 2;
	}

	my $report = &subs::guide_timing_report($rows, $now,
		days => $days,
		limit => $limit,
		source => $source,
	);
	if ($json) {
		print decode('UTF-8', encode_json($report)), "\n";
		return 0;
	}
	&subs::guide_timing_print($report);
	return 0;
}

exit(main(@ARGV)) unless caller;

1;
