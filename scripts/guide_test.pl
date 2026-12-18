#!/usr/bin/env perl
# guide_test.pl - Guide write-verification coverage report and gate (read-only).
#
# The Guide proves a write by reading the app's own state back after the write
# (app_action_execute runs the row's `verify` spec). This script reports which
# write actions in @gb::app_actions have such a spec, which are explicitly
# accepted without one, and which are uncovered; --strict turns the last group
# into a non-zero exit so a new write cannot land unverified by accident.
#
# What it reads:
#   - perl/help.pl and the app-action gb parts (the same standalone load as
#     scripts/agent_help.pl) to build @gb::app_actions from the generated
#     registry perl/gb/app_actions_generated.pl (falling back to the hand-written
#     rows when the generated file is absent). Tier 3 facts are generated, not
#     hand-written here.
#   - The accepted allowlist: a JSON object whose keys are "app/do" write action
#     names and whose values are one-line reason strings. Missing or blank
#     reasons, a non-object allowlist and an unreadable file are report errors.
#
# A write action is any registry row whose `kind` is defined and not 'read'
# (absent means 'read', matching help::app_action_find). It is covered when its
# row carries a non-empty `verify` spec: either a plain hash (do/field/equals/
# miss/needs...) or the selector form { by => 'action', variants => { ... } }
# with at least one non-empty variant. Any non-empty verify data counts.
#
# This script never opens a database and writes nothing.
#
#   perl scripts/guide_test.pl [--app NAME] [--allow FILE] [--json] [--strict]
#   perl scripts/guide_test.pl --help
#
#   --app NAME     narrow the report/gate to one app
#   --allow FILE   read the accepted allowlist from FILE instead of
#                  scripts/guide_test_accepted.json
#   --json         one JSON object: totals, covered/accepted/uncovered lists,
#                  per-app summary, stale accepted entries, errors
#   --strict       exit 1 if any write is neither covered nor accepted with a
#                  reason; exit 0 otherwise
#   --help         usage, without loading the registry
#
# Exit codes: 0 ok, 1 --strict found an uncovered write, 2 usage/load/report
# error (including an accepted entry without a reason).

use strict;
use warnings;
no warnings qw(once);

use Cwd qw(abs_path);
use FindBin ();
use JSON::PP ();

my $ROOT = abs_path("$FindBin::Bin/..");
my $DEFAULT_ALLOW = "$ROOT/scripts/guide_test_accepted.json";

sub usage {
	return <<'USAGE';
guide_test.pl - Guide write-verification coverage report and gate (read-only)

  perl scripts/guide_test.pl [--app NAME] [--allow FILE] [--json] [--strict]
  perl scripts/guide_test.pl --help

  --app NAME     report only this app's actions
  --allow FILE   read the accepted allowlist from FILE instead of
                 scripts/guide_test_accepted.json
  --json         print the same report as one JSON object
  --strict       exit 1 when a write is neither covered by a verify spec nor
                 accepted with a reason
  --help         this text

A write action is a registry row whose kind is defined and not "read". It is
covered when its row carries a non-empty verify spec (a plain hash or a
by/variants selector with at least one variant). The accepted allowlist is a
JSON object mapping "app/do" to a one-line reason string; every accepted entry
must carry a non-empty reason or it is reported as an error.

Reads @gb::app_actions from the generated registry through perl/help.pl and the
gb parts. Opens no database and writes nothing.
USAGE
}

# ---- registry -------------------------------------------------------------

# perl/help.pl resolves its sibling parts relative to the working directory, so
# enter the repo root first, exactly as scripts/agent_help.pl does. The gb parts
# are pure data; 13 pulls in 14_app_actions_registry.pl, which builds
# @gb::app_actions from perl/gb/app_actions_generated.pl (or the fallbacks).
sub load_registry {
	chdir $ROOT or die "guide_test: cannot enter $ROOT: $!\n";
	require './perl/help.pl';
	require './perl/gb/03_engines_and_tools.pl';
	require './perl/gb/09_voice_actions_house.pl';
	require './perl/gb/10_voice_actions_comms.pl';
	require './perl/gb/11_voice_actions_system.pl';
	require './perl/gb/12_voice_actions_errand.pl';
	require './perl/gb/13_voice_actions_media.pl';
	return;
}

# Any non-empty verify data counts. A selector (`by`) only covers when it has at
# least one non-empty variant spec; an empty selector is not a proof.
sub verify_covered {
	my ($spec) = @_;
	return 0 unless ref $spec eq 'HASH' && %{$spec};
	if (defined $spec->{'by'}) {
		my $variants = $spec->{'variants'};
		return 0 unless ref $variants eq 'HASH' && %{$variants};
		return (grep { ref $_ eq 'HASH' && %{$_} } values %{$variants}) ? 1 : 0;
	}
	return 1;
}

# ---- allowlist ------------------------------------------------------------

sub load_allowlist {
	my ($file) = @_;
	my %accepted;
	my @errors;
	unless (defined $file && length $file) {
		push @errors, 'no allowlist file given';
		return (\%accepted, \@errors);
	}
	unless (-f $file) {
		push @errors, "allowlist '$file' does not exist";
		return (\%accepted, \@errors);
	}
	open my $fh, '<', $file or do {
		push @errors, "cannot read allowlist '$file': $!";
		return (\%accepted, \@errors);
	};
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP::decode_json(defined $raw ? $raw : '') };
	if ($@ || ref $data ne 'HASH') {
		push @errors, "allowlist '$file' is not a JSON object";
		return (\%accepted, \@errors);
	}
	for my $action (sort keys %{$data}) {
		my $reason = $data->{$action};
		my $text = '';
		if (defined $reason && !ref $reason) {
			$text = "$reason";
			$text =~ s/^\s+|\s+$//g;
		}
		unless (length $text) {
			push @errors, "accepted entry '$action' has no reason";
			next;
		}
		$accepted{$action} = $text;
	}
	return (\%accepted, \@errors);
}

# ---- report ---------------------------------------------------------------

sub build_report {
	my ($opt, $accepted, $allow_errors) = @_;
	my $filter = defined $opt->{'app'} ? lc($opt->{'app'}) : '';
	my @records;
	for my $row (@gb::app_actions) {
		next unless ref $row eq 'HASH';
		my $app = defined $row->{'app'} ? "$row->{'app'}" : '';
		my $do = defined $row->{'do'} ? "$row->{'do'}" : '';
		next unless length $app && length $do;
		my $kind = (defined $row->{'kind'} && length $row->{'kind'})
			? lc("$row->{'kind'}")
			: 'read';
		push @records, {
			app => $app, do => $do, action => "$app/$do",
			kind => $kind, verify => $row->{'verify'},
		};
	}

	my @scope = length($filter)
		? grep { lc($_->{'app'}) eq $filter } @records
		: @records;

	my (%apps, %app_entries);
	my (@covered, @accepted_rows, @uncovered);
	my ($reads, $writes) = (0, 0);

	for my $r (@scope) {
		if ($r->{'kind'} eq 'read') {
			$reads++;
			next;
		}
		$writes++;
		my $app = $r->{'app'};
		$apps{$app} ||= {
			writes => 0, covered => [], accepted => [], uncovered => [],
		};
		$apps{$app}{'writes'}++;
		my ($status, $reason);
		if (verify_covered($r->{'verify'})) {
			$status = 'covered';
			push @covered, {
				action => $r->{'action'}, app => $app, do => $r->{'do'},
			};
			push @{ $apps{$app}{'covered'} }, $r->{'action'};
		}
		elsif (exists $accepted->{ $r->{'action'} }) {
			$status = 'accepted';
			$reason = $accepted->{ $r->{'action'} };
			push @accepted_rows, {
				action => $r->{'action'}, app => $app, do => $r->{'do'},
				reason => $reason,
			};
			push @{ $apps{$app}{'accepted'} }, $r->{'action'};
		}
		else {
			$status = 'uncovered';
			push @uncovered, {
				action => $r->{'action'}, app => $app, do => $r->{'do'},
			};
			push @{ $apps{$app}{'uncovered'} }, $r->{'action'};
		}
		push @{ $app_entries{$app} }, {
			action => $r->{'action'}, status => $status, reason => $reason,
		};
	}

	# Stale allowlist entries: no longer an uncovered write anywhere in the
	# registry (now covered, or no such write). Informational, not an error.
	my %full_uncovered = map { $_->{'action'} => 1 }
		grep { $_->{'kind'} ne 'read' && !verify_covered($_->{'verify'}) }
		@records;
	my @stale = sort grep { !$full_uncovered{$_} } keys %{$accepted};

	my $report = {
		registry_source => $gb::app_actions_source // 'unknown',
		totals => {
			actions   => scalar @scope,
			reads     => $reads,
			writes    => $writes,
			covered   => scalar @covered,
			accepted  => scalar @accepted_rows,
			uncovered => scalar @uncovered,
		},
		covered     => \@covered,
		accepted    => \@accepted_rows,
		uncovered   => \@uncovered,
		apps        => \%apps,
		stale_accepted => \@stale,
		errors      => [ @{$allow_errors} ],
	};
	$report->{'app'} = $filter if length $filter;
	return ($report, \%app_entries);
}

sub print_human {
	my ($report, $app_entries) = @_;
	print "Guide write verification coverage (read-only)\n";
	print "registry: $report->{'registry_source'}\n";
	print "app: $report->{'app'}\n" if defined $report->{'app'};
	my $t = $report->{'totals'};
	printf "actions: %d  reads: %d  writes: %d\n",
		$t->{'actions'}, $t->{'reads'}, $t->{'writes'};
	printf "covered: %d  accepted: %d  uncovered: %d\n",
		$t->{'covered'}, $t->{'accepted'}, $t->{'uncovered'};

	for my $app (sort keys %{$report->{'apps'}}) {
		my $a = $report->{'apps'}{$app};
		printf "\n%s (%d write%s: %d covered, %d accepted, %d uncovered)\n",
			$app, $a->{'writes'}, ($a->{'writes'} == 1 ? '' : 's'),
			scalar @{ $a->{'covered'} }, scalar @{ $a->{'accepted'} },
			scalar @{ $a->{'uncovered'} };
		for my $entry (@{ $app_entries->{$app} || [] }) {
			my $line = sprintf "  %-11s %s", "[$entry->{'status'}]", $entry->{'action'};
			$line .= " - $entry->{'reason'}"
				if $entry->{'status'} eq 'accepted' && defined $entry->{'reason'};
			print "$line\n";
		}
	}

	if (@{ $report->{'uncovered'} }) {
		print "\nUncovered writes (no verify spec and not accepted):\n";
		print "  $_->{'action'}\n" for @{ $report->{'uncovered'} };
	}
	else {
		print "\nAll writes are covered or accepted.\n";
	}
	if (@{ $report->{'stale_accepted'} }) {
		print "\nAccepted entries that no longer name an uncovered write:\n";
		print "  $_\n" for @{ $report->{'stale_accepted'} };
	}
	return;
}

my $JSON = JSON::PP->new->canonical->pretty;

sub main {
	my (@argv) = @_;
	my %opt = (
		app => undef, allow => $DEFAULT_ALLOW, json => 0, strict => 0,
		help => 0,
	);
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--app' || $arg eq '--allow') {
			my $value = $argv[$i + 1];
			unless (defined $value && length $value) {
				print STDERR "guide_test: $arg needs a value\n";
				return 2;
			}
			$opt{ substr($arg, 2) } = $value;
			$i++;
		}
		elsif ($arg =~ /^--(app|allow)=(.*)$/s) {
			my ($name, $value) = ($1, $2);
			unless (length $value) {
				print STDERR "guide_test: --$name needs a value\n";
				return 2;
			}
			$opt{$name} = $value;
		}
		elsif ($arg eq '--json') { $opt{'json'} = 1 }
		elsif ($arg eq '--strict') { $opt{'strict'} = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1 }
		else {
			print STDERR "guide_test: unknown option '$arg'\n";
			return 2;
		}
	}

	if ($opt{'help'}) {
		print usage();
		return 0;
	}

	load_registry();
	if (!@gb::app_actions) {
		print STDERR "guide_test: the app-action registry is empty\n";
		return 2;
	}

	my ($accepted, $allow_errors) = load_allowlist($opt{'allow'});
	my ($report, $app_entries) = build_report(\%opt, $accepted, $allow_errors);

	if ($opt{'json'}) {
		print $JSON->encode($report);
	}
	else {
		print_human($report, $app_entries);
	}
	for my $err (@{ $report->{'errors'} }) {
		print STDERR "guide_test: error: $err\n";
	}

	if ($opt{'strict'}) {
		return 1 if @{ $report->{'uncovered'} };
		return 2 if @{ $report->{'errors'} };
		return 0;
	}
	return @{ $report->{'errors'} } ? 2 : 0;
}

exit(main(@ARGV)) unless caller;

1;
