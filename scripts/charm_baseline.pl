#!/usr/bin/env perl

# charm_baseline.pl - explicit, reviewed charm baseline store and advisory comparator.
#
#   perl scripts/charm_baseline.pl add --route ROUTE --rule RULE --count N \
#       --evidence TEXT --reason TEXT [--expires YYYY-MM-DD] [--owner TEXT] \
#       [--first-seen YYYY-MM-DD] [--baseline FILE] [--today YYYY-MM-DD] [--json]
#   perl scripts/charm_baseline.pl update (--fingerprint FP | --route ROUTE --rule RULE) \
#       [--count N] [--evidence TEXT] [--reason TEXT] [--expires DATE] [--owner TEXT] \
#       [--baseline FILE] [--today YYYY-MM-DD] [--json]
#   perl scripts/charm_baseline.pl compare --findings FILE [--baseline FILE] \
#       [--today YYYY-MM-DD] [--json]
#   perl scripts/charm_baseline.pl list [--baseline FILE] [--today YYYY-MM-DD] [--json]
#   perl scripts/charm_baseline.pl check [--baseline FILE] [--json]
#
# The comparator is advisory: it reads a baseline and current findings and prints
# new / accepted_baseline / fixed / expired buckets with a charm score and trend.
# It NEVER writes the baseline and never auto-accepts a new finding. Only the
# explicit `add` and `update` commands write it, and every entry must carry an
# accepted reason plus either an expiry date or owner context for a permanent row.
#
# Findings input (--findings): a JSON array of findings, or an object with
# `findings`, `routes` ([{ route, findings: [...] }]), `pages` or `engines`.
# A finding is { rule, route?, count?, detail?, evidence? }.
#
# Statuses:
#   new               not covered by an unexpired baseline entry, or the count above it
#   accepted_baseline covered by an unexpired baseline entry (reason + expiry shown)
#   fixed             baseline count no longer present in the current findings
# Expired baseline entries are listed separately and never accept a finding.
#
# Score: 100 - 10 * new_count - 2 * accepted_count, clamped to 0..100.
# Trend: current total charm violations minus the unexpired baseline count.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use FindBin qw($Bin);
use JSON::PP ();

use lib "$Bin/../lib";
require JawnOS::Domain::Loader;

binmode(STDOUT, ':encoding(UTF-8)');

my $root = abs_path("$Bin/..");
my $default_baseline = "$root/qa/ui/charm_baseline.json";

sub usage {
	return <<'USAGE';
charm_baseline.pl - explicit charm baseline and advisory comparator

  perl scripts/charm_baseline.pl add --route ROUTE --rule RULE --count N \
       --evidence TEXT --reason TEXT [--expires YYYY-MM-DD] [--owner TEXT] \
       [--first-seen YYYY-MM-DD] [--baseline FILE] [--today YYYY-MM-DD] [--json]
  perl scripts/charm_baseline.pl update (--fingerprint FP | --route ROUTE --rule RULE) \
       [--count N] [--evidence TEXT] [--reason TEXT] [--expires DATE] [--owner TEXT] \
       [--baseline FILE] [--today YYYY-MM-DD] [--json]
  perl scripts/charm_baseline.pl compare --findings FILE [--baseline FILE] \
       [--today YYYY-MM-DD] [--json]
  perl scripts/charm_baseline.pl list [--baseline FILE] [--today YYYY-MM-DD] [--json]
  perl scripts/charm_baseline.pl check [--baseline FILE] [--json]

  --baseline FILE  baseline JSON (default qa/ui/charm_baseline.json)
  --today DATE     YYYY-MM-DD used for expiry (default today, local date)
  --json           print one JSON object

The comparator is advisory and never writes the baseline or auto-accepts a new
finding. Only add/update write it; every entry needs a non-empty accepted reason
and an expiry date (or owner context for a permanent row).
USAGE
}

my %opt = (
	baseline => $default_baseline,
	today => '',
	json => 0,
	help => 0,
);
my %flag = map { $_ => 1 } qw(route rule count evidence reason expires owner
	first_seen fingerprint findings);
my @argv = @ARGV;
my $cmd = @argv ? shift @argv : '';
while (@argv) {
	my $arg = shift @argv;
	if ($arg eq '--json') { $opt{'json'} = 1; next; }
	if ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1; next; }
	if ($arg eq '--baseline') { $opt{'baseline'} = shift(@argv) // ''; next; }
	if ($arg eq '--today') { $opt{'today'} = shift(@argv) // ''; next; }
	if ($arg =~ /^--([a-z_]+)$/ && $flag{$1}) {
		$opt{$1} = shift(@argv) // '';
		next;
	}
	die "charm_baseline: unknown option $arg\n";
}

if ($opt{'help'} || !length $cmd) { print usage(); exit($opt{'help'} ? 0 : 2); }
$opt{'baseline'} = "$root/qa/ui/charm_baseline.json" unless length $opt{'baseline'};
my $today = length $opt{'today'} ? $opt{'today'} : subs::charm_baseline_today();
if (!subs::charm_baseline_date_valid($today)) {
	die "charm_baseline: --today must be a YYYY-MM-DD date\n";
}

sub encode_doc {
	my ($doc, $pretty) = @_;
	my $j = JSON::PP->new->utf8->canonical;
	$j = $j->pretty if $pretty;
	return $j->encode($doc);
}

sub print_doc {
	my ($doc) = @_;
	print encode_doc($doc, 0), "\n";
}

sub fail {
	my ($message, $extra) = @_;
	if ($opt{'json'}) {
		print_doc({ ok => JSON::PP::false, errors => [ $message ], ($extra ? %$extra : ()) });
	}
	else {
		print STDERR "charm_baseline: $message\n";
	}
	exit 1;
}

sub load_doc {
	my ($path, $missing_ok) = @_;
	return { version => 1, entries => [] } if $missing_ok && !-f $path;
	fail("baseline file not found: $path") unless -f $path;
	open(my $fh, '<:raw', $path) or fail("$path: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $doc = eval { JSON::PP->new->utf8->decode($raw) };
	fail("$path is not JSON: $@") unless ref $doc eq 'HASH';
	return $doc;
}

sub write_doc {
	my ($path, $doc) = @_;
	my ($dir) = $path =~ m{^(.*)/[^/]+$};
	make_path($dir) if defined $dir && length $dir && !-d $dir;
	my $tmp = "$path.tmp.$$";
	open(my $fh, '>:raw', $tmp) or fail("cannot write $tmp: $!");
	print $fh encode_doc($doc, 1);
	close($fh) or fail("cannot close $tmp: $!");
	rename($tmp, $path) or fail("cannot rename $tmp to $path: $!");
}

sub require_valid_doc {
	my ($doc, $path) = @_;
	my $errors = subs::charm_baseline_validate_doc($doc);
	return if !@$errors;
	if ($opt{'json'}) {
		print_doc({ ok => JSON::PP::false, baseline => $path, errors => $errors });
	}
	else {
		print STDERR "charm_baseline: $path is not a valid baseline:\n";
		print STDERR "  $_\n" for @$errors;
	}
	exit 1;
}

sub entry_row {
	my ($e, $extra) = @_;
	my %row = (
		fingerprint => ($e->{'fingerprint'} // ''),
		route => ($e->{'route'} // ''),
		rule => ($e->{'rule'} // ''),
		count => int($e->{'count'} || 0),
		evidence => ($e->{'evidence'} // ''),
		first_seen => ($e->{'first_seen'} // ''),
		updated => ($e->{'updated'} // ''),
		accepted_reason => ($e->{'accepted_reason'} // ''),
		owner => ($e->{'owner'} // ''),
		expires => ($e->{'expires'} // ''),
	);
	$row{$_} = $extra->{$_} for keys %{ $extra || {} };
	return \%row;
}

sub extract_findings {
	my ($doc) = @_;
	return @$doc if ref $doc eq 'ARRAY';
	return () unless ref $doc eq 'HASH';
	my @out;
	my $push = sub {
		my ($f, $route) = @_;
		return unless ref $f eq 'HASH';
		my %g = %$f;
		if (!defined $g{'route'} || !length $g{'route'}) { $g{'route'} = defined $route ? $route : ''; }
		$g{'route'} =~ s{^https?://[^/]+}{} unless ref $g{'route'};
		push @out, \%g;
	};
	if (ref $doc->{'findings'} eq 'ARRAY') {
		$push->($_, $doc->{'route'}) for @{ $doc->{'findings'} };
		return @out;
	}
	if (ref $doc->{'routes'} eq 'ARRAY') {
		for my $r (@{ $doc->{'routes'} }) {
			next unless ref $r eq 'HASH';
			my $route = $r->{'route'} // $r->{'path'} // $r->{'url'} // '';
			for my $f (@{ ref $r->{'findings'} eq 'ARRAY' ? $r->{'findings'} : [] }) {
				$push->($f, $route);
			}
		}
		return @out;
	}
	if (ref $doc->{'pages'} eq 'ARRAY') {
		for my $pg (@{ $doc->{'pages'} }) {
			next unless ref $pg eq 'HASH';
			my $route = $pg->{'route'} // $pg->{'path'} // $pg->{'url'} // '';
			$push->($_, $route) for @{ ref $pg->{'findings'} eq 'ARRAY' ? $pg->{'findings'} : [] };
			if (ref $pg->{'probe'} eq 'HASH' && ref $pg->{'probe'}{'findings'} eq 'ARRAY') {
				$push->($_, $route) for @{ $pg->{'probe'}{'findings'} };
			}
		}
		return @out;
	}
	if (ref $doc->{'engines'} eq 'HASH') {
		for my $name (sort keys %{ $doc->{'engines'} }) {
			my $d = $doc->{'engines'}{$name};
			next unless ref $d eq 'HASH' && ref $d->{'findings'} eq 'ARRAY';
			$push->($_, '') for @{ $d->{'findings'} };
			last;
		}
	}
	return @out;
}

sub load_json_file {
	my ($path) = @_;
	fail("findings file not found: $path") unless -f $path;
	open(my $fh, '<:raw', $path) or fail("$path: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $doc = eval { JSON::PP->new->utf8->decode($raw) };
	fail("$path is not JSON: $@") unless defined $doc;
	return $doc;
}

sub result_row {
	my ($e, $extra) = @_;
	my %row = (
		fingerprint => ($e->{'fingerprint'} // ''),
		route => ($e->{'route'} // ''),
		rule => ($e->{'rule'} // ''),
		count => int($e->{'count'} || 0),
		baseline_status => ($e->{'baseline_status'} // ''),
		accepted_reason => ($e->{'accepted_reason'} // ''),
		owner => ($e->{'owner'} // ''),
		expires => ($e->{'expires'} // ''),
	);
	$row{'current_count'} = int($e->{'current_count'})
		if defined $e->{'current_count'} && !ref $e->{'current_count'};
	$row{'baseline_count'} = int($e->{'baseline_count'})
		if defined $e->{'baseline_count'} && !ref $e->{'baseline_count'};
	$row{$_} = $extra->{$_} for keys %{ $extra || {} };
	return \%row;
}

if ($cmd eq 'check') {
	my $doc = load_doc($opt{'baseline'}, 0);
	my $errors = subs::charm_baseline_validate_doc($doc);
	my $ok = @$errors ? 0 : 1;
	if ($opt{'json'}) {
		print_doc({ ok => ($ok ? JSON::PP::true : JSON::PP::false),
			baseline => $opt{'baseline'}, errors => $errors });
	}
	else {
		print $ok ? "charm_baseline: ok (" . scalar(@{ $doc->{'entries'} || [] }) . " entries)\n"
			: "charm_baseline: invalid\n";
		print "  $_\n" for @$errors;
	}
	exit($ok ? 0 : 1);
}

if ($cmd eq 'list') {
	my $doc = load_doc($opt{'baseline'}, 0);
	require_valid_doc($doc, $opt{'baseline'});
	my @rows;
	for my $e (grep { ref $_ eq 'HASH' } @{ $doc->{'entries'} || [] }) {
		my $expired = (length($e->{'expires'} // '') && subs::charm_baseline_date_valid($e->{'expires'})
			&& $e->{'expires'} lt $today) ? 1 : 0;
		push @rows, entry_row($e, { expired => ($expired ? JSON::PP::true : JSON::PP::false) });
	}
	if ($opt{'json'}) {
		print_doc({ ok => JSON::PP::true, advisory => JSON::PP::true, today => $today,
			baseline => $opt{'baseline'}, entries => \@rows });
		exit 0;
	}
	print "charm_baseline: $opt{'baseline'} (today $today)\n";
	for my $r (@rows) {
		print '  ', ($r->{'expired'} ? 'EXPIRED ' : ''), $r->{'fingerprint'}, ' ', $r->{'route'},
			' ', $r->{'rule'}, " count=$r->{'count'}";
		print " expires=$r->{'expires'}" if length $r->{'expires'};
		print " owner=$r->{'owner'}" if length $r->{'owner'};
		print "\n    reason: $r->{'accepted_reason'}\n" if length $r->{'accepted_reason'};
	}
	exit 0;
}

if ($cmd eq 'add') {
	my $doc = load_doc($opt{'baseline'}, 1);
	# Do not append to a corrupt baseline.
	my $verrs = subs::charm_baseline_validate_doc($doc);
	require_valid_doc($doc, $opt{'baseline'}) if @{ $doc->{'entries'} || [] };
	my %entry = (
		route => $opt{'route'},
		rule => $opt{'rule'},
		count => $opt{'count'},
		evidence => $opt{'evidence'},
		accepted_reason => $opt{'reason'},
		owner => $opt{'owner'},
		expires => $opt{'expires'},
		first_seen => $opt{'first_seen'},
	);
	my $res = subs::charm_baseline_upsert($doc, \%entry, today => $today);
	if (!$res->{'ok'}) {
		if ($opt{'json'}) {
			print_doc({ ok => JSON::PP::false, errors => $res->{'errors'} });
		}
		else {
			print STDERR "charm_baseline: baseline entry refused:\n";
			print STDERR "  $_\n" for @{ $res->{'errors'} || [] };
		}
		exit 1;
	}
	write_doc($opt{'baseline'}, $res->{'doc'});
	my $row = entry_row($res->{'entry'});
	if ($opt{'json'}) {
		print_doc({ ok => JSON::PP::true, action => $res->{'action'}, baseline => $opt{'baseline'},
			today => $today, entry => $row });
	}
	else {
		print "charm_baseline: $res->{'action'} $row->{'route'} $row->{'rule'} ($row->{'fingerprint'})\n";
		print "  count=$row->{'count'} expires=$row->{'expires'} owner=$row->{'owner'}\n";
		print "  reason: $row->{'accepted_reason'}\n";
	}
	exit 0;
}

if ($cmd eq 'update') {
	my $doc = load_doc($opt{'baseline'}, 0);
	require_valid_doc($doc, $opt{'baseline'});
	my $target_fp = defined $opt{'fingerprint'} && length $opt{'fingerprint'}
		? $opt{'fingerprint'}
		: subs::charm_finding_fingerprint({ route => ($opt{'route'} // ''), rule => ($opt{'rule'} // '') });
	my @entries = grep { ref $_ eq 'HASH' } @{ $doc->{'entries'} || [] };
	my ($existing) = grep {
		(my $fp = ($_->{'fingerprint'} // '')) =~ s/^\s+|\s+$//g;
		length $fp ? $fp eq $target_fp : subs::charm_finding_fingerprint($_) eq $target_fp;
	} @entries;
	if (!$existing) {
		fail("no baseline entry matches $target_fp");
	}
	my %merged = %$existing;
	$merged{'count'} = $opt{'count'} if defined $opt{'count'};
	$merged{'evidence'} = $opt{'evidence'} if defined $opt{'evidence'};
	$merged{'accepted_reason'} = $opt{'reason'} if defined $opt{'reason'};
	$merged{'owner'} = $opt{'owner'} if defined $opt{'owner'};
	$merged{'expires'} = $opt{'expires'} if defined $opt{'expires'};
	$merged{'first_seen'} = $opt{'first_seen'} if defined $opt{'first_seen'};
	my $res = subs::charm_baseline_upsert($doc, \%merged, today => $today,
		reset_first_seen => (defined $opt{'first_seen'} ? 1 : 0));
	if (!$res->{'ok'}) {
		if ($opt{'json'}) {
			print_doc({ ok => JSON::PP::false, errors => $res->{'errors'} });
		}
		else {
			print STDERR "charm_baseline: baseline update refused:\n";
			print STDERR "  $_\n" for @{ $res->{'errors'} || [] };
		}
		exit 1;
	}
	write_doc($opt{'baseline'}, $res->{'doc'});
	my $row = entry_row($res->{'entry'});
	if ($opt{'json'}) {
		print_doc({ ok => JSON::PP::true, action => 'updated', baseline => $opt{'baseline'},
			today => $today, entry => $row });
	}
	else {
		print "charm_baseline: updated $row->{'route'} $row->{'rule'} ($row->{'fingerprint'})\n";
		print "  count=$row->{'count'} first_seen=$row->{'first_seen'} expires=$row->{'expires'}\n";
	}
	exit 0;
}

if ($cmd eq 'compare') {
	my $doc = load_doc($opt{'baseline'}, 0);
	require_valid_doc($doc, $opt{'baseline'});
	fail('compare needs --findings FILE') unless defined $opt{'findings'} && length $opt{'findings'};
	my $source = load_json_file($opt{'findings'});
	my @findings = extract_findings($source);
	my $res = subs::charm_baseline_compare($doc, \@findings, today => $today);
	if ($opt{'json'}) {
		print_doc({ ok => JSON::PP::true, findings_source => $opt{'findings'},
			baseline => $opt{'baseline'}, %$res });
		exit 0;
	}
	print "charm_baseline compare (advisory; today $today)\n";
	for my $r (@{ $res->{'new'} || [] }) {
		print "  NEW      $r->{'route'} $r->{'rule'} +$r->{'count'}"
			. ($r->{'baseline_status'} eq 'expired' ? ' (baseline expired)' : '')
			. "\n"
			. ($r->{'detail'} ? "    $r->{'detail'}\n" : '')
			. ($r->{'baseline_status'} eq 'expired' && length $r->{'expires'}
				? "    expired $r->{'expires'}\n" : '');
	}
	for my $r (@{ $res->{'accepted'} || [] }) {
		print "  ACCEPTED $r->{'route'} $r->{'rule'} count=$r->{'count'}"
			. ($r->{'expires'} ? " expires=$r->{'expires'}" : '')
			. ($r->{'owner'} ? " owner=$r->{'owner'}" : '') . "\n"
			. "    reason: $r->{'accepted_reason'}\n";
	}
	for my $r (@{ $res->{'fixed'} || [] }) {
		print "  FIXED    $r->{'route'} $r->{'rule'} -$r->{'count'}"
			. ($r->{'partial'} ? ' (partial)' : '') . "\n";
	}
	for my $fp (@{ $res->{'expired'} || [] }) {
		print "  EXPIRED  $fp\n";
	}
	print "  charm violations: $res->{'charm_violations'} (accepted $res->{'accepted_count'}, new $res->{'new_count'}, fixed $res->{'fixed_count'})\n";
	print "  score: $res->{'score'}/100; trend: $res->{'trend'}{'direction'}"
		. " ($res->{'trend'}{'baseline'} baseline -> $res->{'trend'}{'current'} current)\n";
	exit 0;
}

fail("unknown command '$cmd' (want add, update, compare, list or check)");
