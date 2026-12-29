#!/usr/bin/perl
# memory_index.pl - build, inspect or query the Guide's record-memory index.
#
#   perl scripts/memory_index.pl --build [--model M] [--backend ollama|lexical]
#                                 [--path FILE] [--limit N] [--json]
#   perl scripts/memory_index.pl --if-due
#   perl scripts/memory_index.pl --report [--json]
#   perl scripts/memory_index.pl --query "what did we decide about the kitchen" [--limit N]
#
# The index covers Notes rows and the notes on appointments, newest first. It
# is machine-local (run/memory_index.db) and derived: an unchanged chunk keeps
# its vector, a model change rebuilds it, and the live row is read back at query
# time so a hidden or deleted record is never named by a stale vector.
#
# A build with no --model uses the house's memory_index_model setting, then
# granite-embedding:278m (the hub model the code index already keeps warm).
# --backend lexical builds a words-only index for tests and for a machine with
# no embedder; the query scores it lexically. Read-only except for the index
# file: it never writes the house database or a setting.

use strict;
use warnings;
use utf8;

# Record text is arbitrary Unicode. Give both output streams a UTF-8 layer so
# character strings are encoded on the way out instead of warning
# Wide character in print; $json_out already returns characters.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
my ($build, $if_due, $report, $query, $model, $backend, $limit, $path, $json, $help);
GetOptions(
	'build'     => \$build,
	'if-due'    => \$if_due,
	'report'    => \$report,
	'query=s'   => \$query,
	'model=s'   => \$model,
	'backend=s' => \$backend,
	'limit=i'   => \$limit,
	'path=s'    => \$path,
	'json'      => \$json,
	'help|h'    => \$help,
) or exit 2;

if ($help || !($build || $if_due || $report || (defined $query && length $query))) {
	print <<'USAGE';
memory_index.pl - build and query the Guide's record-memory index

  --build            build or refresh the index (incremental)
  --if-due           build only when a record is newer than the index
  --report           print the index metadata
  --query TEXT       rank the person's records for TEXT
  --model NAME       embedding model (default: the setting, then granite-embedding:278m)
  --backend NAME     ollama (default) or lexical; lexical needs no model
  --limit N          source rows to read on build, or matches to return
  --path FILE        a different index file (default run/memory_index.db)
  --json             machine-readable output
  --help             this text

Reads the live database for records and writes only the index file.
USAGE
	exit 0;
}

chdir $root or die "memory_index: cannot enter $root: $!\n";
require './perl/subroutines.pl';

my $json_out = JSON::PP->new->canonical;
sub emit {
	my ($value, $text) = @_;
	if ($json) {
		print $json_out->encode($value), "\n";
		return;
	}
	print $text if defined $text && length $text;
	return;
}

if ($build) {
	my %opts;
	$opts{'model'} = $model if defined $model && length $model;
	$opts{'backend'} = $backend if defined $backend && length $backend;
	$opts{'path'} = $path if defined $path && length $path;
	$opts{'limit'} = $limit if defined $limit && $limit > 0;
	my $r = subs::memory_index_build(\%opts);
	my $line = !$r->{'ok'}
		? 'memory_index: ' . ($r->{'error'} // 'build failed') . "\n"
		: sprintf("indexed %d chunk%s (%d record%s) with %s/%s, %d dim, %.1f s, fts %s\n",
			$r->{'count'} // 0, ($r->{'count'} // 0) == 1 ? '' : 's',
			$r->{'count'} // 0, ($r->{'count'} // 0) == 1 ? '' : 's',
			$r->{'backend'} // '', $r->{'model'} // '',
			$r->{'dim'} // 0, $r->{'seconds'} // 0, $r->{'fts'} ? 'yes' : 'no');
	emit($r, $line);
	exit($r->{'ok'} ? 0 : 1);
}

if ($if_due) {
	my %opts;
	$opts{'model'} = $model if defined $model && length $model;
	$opts{'backend'} = $backend if defined $backend && length $backend;
	$opts{'path'} = $path if defined $path && length $path;
	my $due = subs::memory_index_due(\%opts);
	my $ok = $due ? subs::memory_index_tick(\%opts) : 0;
	emit({ ok => $ok ? 1 : 0, due => $due ? 1 : 0 }, $due
		? ($ok ? "memory_index: refreshed\n" : "memory_index: a build is already running or failed\n")
		: "memory_index: up to date\n");
	exit($ok || !$due ? 0 : 1);
}

if ($report) {
	my %opts;
	$opts{'path'} = $path if defined $path && length $path;
	my $r = subs::memory_index_report(\%opts);
	my $line = !$r->{'ok'}
		? 'memory_index: ' . ($r->{'error'} // 'no index') . "\n"
		: sprintf("%s: %d chunk%s, %d record%s, %s/%s, %d dim, built %s, fts %s\n",
			$r->{'path'} // '', $r->{'chunks'} // 0, ($r->{'chunks'} // 0) == 1 ? '' : 's',
			$r->{'records'} // 0, ($r->{'records'} // 0) == 1 ? '' : 's',
			$r->{'backend'} // '', $r->{'model'} // '', $r->{'dim'} // 0,
			$r->{'built_at'} // '', $r->{'fts_table'} ? 'yes' : 'no');
	emit($r, $line);
	exit($r->{'ok'} ? 0 : 1);
}

my %opts;
$opts{'path'} = $path if defined $path && length $path;
$opts{'limit'} = $limit if defined $limit && $limit > 0;
$opts{'backend'} = $backend if defined $backend && length $backend;
my $r = subs::memory_index_query($query, \%opts);
if (!$r->{'ok'}) {
	emit($r, 'memory_index: ' . ($r->{'error'} // 'query failed') . "\n");
	exit 1;
}
my @lines = map {
	sprintf("%.3f  %s  %s  %s\n", $_->{'score'} // 0, $_->{'when'} // '', $_->{'app'} // '', $_->{'excerpt'} // '')
} @{ $r->{'matches'} || [] };
emit($r, @lines ? join('', @lines) : "nothing found\n");
exit 0;
