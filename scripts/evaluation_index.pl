#!/usr/bin/perl
# evaluation_index.pl - build, inspect or query the Evaluation report index.
#
#   perl scripts/evaluation_index.pl [--report]
#   perl scripts/evaluation_index.pl --build [--if-stale] [--limit N] [--model M]
#   perl scripts/evaluation_index.pl --query "what changed" [--app coffee] [--limit N]
#
# The index is machine-local (run/evaluation_index.db) and holds vectors plus
# the report uuid, scope, time and text hash - never the report prose. A query
# opens only the winning sealed reports for a headline and excerpt. Build writes
# the index; report and query write nothing.
use strict;
use warnings;

# Evaluation text is arbitrary Unicode. Give both output streams a UTF-8
# layer so character strings are encoded on the way out instead of warning
# Wide character in print.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
use FindBin;
use JSON::PP ();

my ($build, $report, $query, $app, $limit, $model, $path, $batch, $if_stale, $json, $help, $self_test) = (0, 0, '', '', 0, '', '', 0, 0, 0, 0, 0);
my @args = @ARGV;
while (@args) {
	my $a = shift @args;
	if ($a eq '--build') { $build = 1; next; }
	if ($a eq '--report') { $report = 1; next; }
	if ($a eq '--query') { $query = shift @args; next; }
	if ($a eq '--app') { $app = shift @args; next; }
	if ($a eq '--limit') { $limit = shift @args; next; }
	if ($a eq '--model') { $model = shift @args; next; }
	if ($a eq '--path') { $path = shift @args; next; }
	if ($a eq '--batch') { $batch = shift @args; next; }
	if ($a eq '--if-stale') { $if_stale = 1; next; }
	if ($a eq '--json') { $json = 1; next; }
	if ($a eq '--self-test') { $self_test = 1; next; }
	if ($a eq '--help' || $a eq '-h') { $help = 1; next; }
	print STDERR "evaluation_index: unknown option $a\n";
	exit 2;
}

if ($help) {
	print <<'USAGE';
evaluation_index.pl - the Evaluation report index (machine-local, vector-only)

  perl scripts/evaluation_index.pl [--report] [--json]
  perl scripts/evaluation_index.pl --build [--if-stale] [--limit N] [--model M] [--batch N]
  perl scripts/evaluation_index.pl --query "what changed" [--app NAME] [--limit N]

  --build     embed the sealed report history (incremental by text hash)
  --if-stale  with --build, only when the history or model moved
  --report    status (the default action)
  --query     nearest reports for a question
  --app       scope for a query; absent searches every report
  --limit     build: newest reports to read (5000); query: hits (3)
  --model     override the chosen embedder (default: the Guide's model)
  --batch     texts per embedding request (default 32)
  --json      the machine form
  --self-test validate the argument defaults, no house needed
  --help      this text

Build writes run/evaluation_index.db. Report and query write nothing.
USAGE
	exit 0;
}

if ($self_test) {
	die "evaluation_index self-test: query default is not empty\n" if defined $query && length $query;
	die "evaluation_index self-test: report default is set\n" if $report;
	die "evaluation_index self-test: build default is set\n" if $build;
	print "self-test OK\n";
	exit 0;
}

chdir "$FindBin::Bin/.." or die "evaluation_index: cannot find the jawnos root: $!\n";
require './perl/subroutines.pl';

if ($build) {
	if ($if_stale && !&subs::evaluation_index_due($path ? { path => $path } : {})) {
		print "evaluation index is current\n" unless $json;
		print JSON::PP->new->canonical->encode({ ok => 1, skipped => 'current' }), "\n" if $json;
		exit 0;
	}
	$limit = 5000 unless $limit =~ /^\d+$/ && $limit > 0;
	my $result = &subs::evaluation_index_build({
		($model ? (model => $model) : ()),
		($path ? (path => $path) : ()),
		($batch ? (batch => $batch) : ()),
		limit => $limit,
	});
	if ($json) {
		print JSON::PP->new->canonical->encode($result), "\n";
	} elsif ($result->{'ok'}) {
		printf "built %s: %d reports, %d embedded, %dd, %s, %.2fs\n",
			$result->{'path'}, $result->{'count'}, $result->{'embedded'},
			$result->{'dim'}, $result->{'model'}, $result->{'seconds'};
	} else {
		print STDERR 'evaluation index: ' . ($result->{'error'} // 'build failed') . "\n";
	}
	exit($result->{'ok'} ? 0 : 1);
}

if (defined $query && length $query) {
	$limit = 3 unless $limit =~ /^\d+$/ && $limit > 0;
	my $result = &subs::evaluation_index_query($app, $query, {
		limit => $limit,
		($path ? (path => $path) : ()),
	});
	if ($json) {
		print JSON::PP->new->canonical->encode($result), "\n";
	} elsif ($result->{'ok'}) {
		print 'model ' . $result->{'model'} . ', ' . $result->{'dim'} . "d\n";
		foreach my $m ( @{ $result->{'matches'} || [] } ) {
			print '  ' . $m->{'score'} . '  ' . $m->{'at'} . '  ' . $m->{'app'} . ' - ' . $m->{'headline'} . "\n";
			print '     ' . $m->{'excerpt'} . "\n" if length $m->{'excerpt'};
		}
	} else {
		print STDERR 'evaluation index: ' . ($result->{'error'} // 'query failed') . "\n";
	}
	exit($result->{'ok'} ? 0 : 1);
}

my $status = &subs::evaluation_index_report($path ? { path => $path } : {});
if ($json) {
	print JSON::PP->new->canonical->encode($status), "\n";
} elsif ($status->{'ok'}) {
	print 'evaluation index: ' . ($status->{'enabled'} ? 'on' : 'off') . "\n";
	print '  path:    ' . $status->{'path'} . "\n";
	print '  model:   ' . ($status->{'model'} // '(none)') . "\n";
	print '  reports: ' . ($status->{'reports'} // 0) . "\n";
	print '  built:   ' . ($status->{'built_at'} // '(never)') . "\n";
} else {
	print 'evaluation index: ' . ($status->{'error'} // 'not built') . "\n";
}
exit($status->{'ok'} || ($status->{'error'} // '') eq 'not built' ? 0 : 1);
