#!/usr/bin/perl
# evaluation_correlation_audit.pl - what Evaluation would link or prune, read-only.
#
#   perl scripts/evaluation_correlation_audit.pl [--app NAME] [--days N] [--json] [--help]
#
# Evaluation now requires a relationship to persist across reports before it is
# filed, and keeps a linked pair while the history still names it. This audit
# shows, before anything is written, which current neighbours clear the new bar,
# which linked pairs would be pruned, and which apps have enough reports to be
# read at all. It reads the appointments, the sealed history and the sc_ links;
# it writes nothing - no setting, no row, no file.
use strict;
use warnings;
use FindBin;
use Encode qw(decode);
use Mojo::JSON qw(decode_json encode_json);

# CLI text is arbitrary Unicode; layer encodes character strings on the way out
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $RECENT_MS = 45 * 86400000;
my $MIN_SEEN = 2;
my $MIN_AGE_MS = 7 * 86400000;

# The decision for one current pair. Kept pure so a test can drive it without a
# database. `standing` is the pair's history entry or undef.
sub evaluation_correlation_audit_decision {
	my ($kind, $current, $standing, $now) = @_;
	my $seen = $standing ? ($standing->{'seen'} || 0) : 0;
	my $first = $standing ? ($standing->{'first_seen'} || 0) : 0;
	my $last = $standing ? ($standing->{'last_seen'} || 0) : 0;
	my $strong = 0;
	if ($kind eq 'around') {
		$strong = (($current->{'lift'} || 0) >= 3 && ($current->{'hits'} || 0) >= 5) ? 1 : 0;
	}
	elsif ($kind eq 'conditions') {
		$strong = (defined $current->{'z'} && abs($current->{'z'}) >= 2
			&& defined $current->{'ratio'} && abs($current->{'ratio'} - 1) >= 0.25
			&& ($current->{'n'} || 0) >= 8) ? 1 : 0;
	}
	my $would_link = ($strong && $seen >= $MIN_SEEN && $first && $first <= $now - $MIN_AGE_MS) ? 1 : 0;
	my $recent = ($last && $last >= $now - $RECENT_MS) ? 1 : 0;
	return {
		seen => $seen,
		first_seen => $first,
		last_seen => $last,
		strong => $strong,
		recent => $recent,
		would_link => $would_link,
		would_prune => ($recent ? 0 : 1),
	};
}

# Build the report for one app from already-read pieces. `candidates` is the
# event scan, `conditions` the measure contrasts, `standing` the history list,
# and `linked` the apps currently in an sc_ list.
sub evaluation_correlation_audit_app {
	my ($app, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = $opts->{'now'} || time * 1000;
	my $candidates = ref $opts->{'candidates'} eq 'ARRAY' ? $opts->{'candidates'} : [];
	my $conditions = ref $opts->{'conditions'} eq 'ARRAY' ? $opts->{'conditions'} : [];
	my $standing = ref $opts->{'standing'} eq 'ARRAY' ? $opts->{'standing'} : [];
	my $linked = ref $opts->{'linked'} eq 'ARRAY' ? $opts->{'linked'} : [];
	my %stand = map {
		join("\t", $_->{'kind'}, $_->{'app'}, ($_->{'measure'} // '')) => $_
	} grep { ref $_ eq 'HASH' } @{$standing};
	my %linked = map { $_ => 1 } grep { defined $_ && length $_ } @{$linked};
	my (@pairs, %seen_pair);
	foreach my $entry ( @{$candidates} ) {
		next unless ref $entry eq 'HASH' && $entry->{'app'};
		my $s = $stand{ join("\t", 'around', $entry->{'app'}, '') };
		my $d = &evaluation_correlation_audit_decision('around', $entry, $s, $now);
		push @pairs, {
			kind => 'around', app => $entry->{'app'},
			lift => $entry->{'lift'}, hits => $entry->{'hits'},
			offset_minutes => $entry->{'offset_minutes'},
			of => ($s ? ($s->{'of'} || 0) : 0),
			%{$d},
		};
		$seen_pair{ 'around|' . $entry->{'app'} } = 1;
	}
	foreach my $entry ( @{$conditions} ) {
		next unless ref $entry eq 'HASH' && $entry->{'app'};
		my $measure = $entry->{'measure'} // '';
		my $s = $stand{ join("\t", 'conditions', $entry->{'app'}, $measure) };
		my $d = &evaluation_correlation_audit_decision('conditions', $entry, $s, $now);
		push @pairs, {
			kind => 'conditions', app => $entry->{'app'}, measure => $measure,
			z => $entry->{'z'}, ratio => $entry->{'ratio'}, n => $entry->{'n'},
			confidence => $entry->{'confidence'},
			of => ($s ? ($s->{'of'} || 0) : 0),
			%{$d},
		};
		$seen_pair{ 'conditions|' . $entry->{'app'} . '|' . $measure } = 1;
	}
	@pairs = sort { ($b->{'would_link'} || 0) <=> ($a->{'would_link'} || 0)
		|| ($b->{'seen'} || 0) <=> ($a->{'seen'} || 0)
		|| ($a->{'app'} // '') cmp ($b->{'app'} // '') } @pairs;
	my @prune;
	foreach my $other ( sort keys %linked ) {
		my @mine = grep { ($_->{'app'} // '') eq $other } @pairs;
		my $held = grep { $_->{'strong'} || $_->{'recent'} } @mine;
		push @prune, $other unless $held;
	}
	return {
		app => $app,
		linked => [ sort keys %linked ],
		prune => \@prune,
		pairs => \@pairs,
	};
}

sub _audit_print_app {
	my ($report) = @_;
	print '  ' . $report->{'app'} . "\n";
	print '    linked: ' . (@{$report->{'linked'}} ? join(', ', @{$report->{'linked'}}) : '(none)') . "\n";
	print '    would prune: ' . (@{$report->{'prune'}} ? join(', ', @{$report->{'prune'}}) : '(none)') . "\n";
	if (!@{$report->{'pairs'}}) {
		print "    no current neighbours\n";
		return;
	}
	foreach my $p ( @{$report->{'pairs'}} ) {
		my $what = $p->{'kind'} eq 'conditions' ? ($p->{'measure'} || 'measure') : 'around';
		my $now = $p->{'kind'} eq 'conditions'
			? 'z=' . ($p->{'z'} // '?') . ' ratio=' . ($p->{'ratio'} // '?') . ' n=' . ($p->{'n'} // '?')
			: 'lift=' . ($p->{'lift'} // '?') . ' hits=' . ($p->{'hits'} // '?');
		printf "    %-10s %-24s %-34s seen %d/%d  %s\n",
			$p->{'kind'}, $p->{'app'}, $now, $p->{'seen'}, ($p->{'of'} // 0),
			$p->{'would_link'} ? 'WOULD LINK' : '';
	}
}

sub main {
	my (@argv) = @_;
	my ($app, $days, $json, $help) = ('', 0, 0, 0);
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--app' && defined $argv[$i + 1] && length $argv[$i + 1]) { $app = $argv[$i + 1] }
		elsif ($arg eq '--days' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) { $days = $argv[$i + 1] }
		elsif ($arg eq '--json') { $json = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $help = 1 }
	}
	if ($help) {
		print <<'USAGE';
evaluation_correlation_audit.pl - what Evaluation would link or prune (read-only)

  perl scripts/evaluation_correlation_audit.pl [--app NAME] [--days N] [--json]

  --app NAME  one scope; default every scope with a cadence or history
  --days N    evidence window in days (default the house setting, 180)
  --json      print one JSON object instead of the human report
  --help      this text

Reads appointments, evaluation_history and the sc_ links. Prints each current
neighbour and condition with its seen/of history, flags a pair that would be
filed now, and lists the linked apps that would be pruned. Writes nothing.
USAGE
		return 0;
	}
	chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
	require './perl/subroutines.pl';
	my $now = &subs::rightNow();
	$days = &subs::evaluation_evidence_days() unless $days > 0;
	$days = 30 if $days < 30;
	$days = 365 if $days > 365;
	my $since = $now - $days * 86400000;

	my @apps;
	if (length $app) {
		@apps = ($app);
	}
	else {
		my $rows = eval {
			&subs::db_query(
				"select distinct app from settings where app is not null and app != '' and app != '__president'"
				. " and (setting like 'evaluation%' or setting like 'nightly_evaluation%')"
				. " union select distinct app from evaluation_history where app != '__president'"
			)->hashes;
		} || [];
		@apps = sort grep { defined $_ && length $_ && $_ ne '__president' } map { $_->{'app'} } @{$rows};
	}

	my @reports;
	foreach my $scope ( @apps ) {
		my $candidates = eval { &subs::evaluation_context_scan($scope, $since, 30 * 60000, 50) } || [];
		my $conditions = eval { &subs::evaluation_conditions($scope, $since, 50) } || [];
		my $standing = eval { &subs::evaluation_history_standing($scope, { runs => 30 }) } || [];
		my $mine = eval { &subs::settings_grabber({ app => $scope, benign => 1 }) } || {};
		my @linked;
		foreach my $key ( grep { /^sc_/ } keys %{$mine} ) {
			my $uuids = eval { decode_json($mine->{$key}) } || [];
			foreach my $u ( @{$uuids} ) {
				next if !$u || $u eq 'all';
				my $s = eval { &subs::settings_grabber({ uuid => $u }) } || {};
				push @linked, $s->{'app'} if $s->{'app'};
			}
		}
		push @reports, &evaluation_correlation_audit_app($scope, {
			now => $now, candidates => $candidates, conditions => $conditions,
			standing => $standing, linked => \@linked,
		});
	}

	if ($json) {
		print decode('UTF-8', encode_json({
			days => $days, since => $since, generated_at => $now,
			apps => \@reports,
		})), "\n";
		return 0;
	}
	print "Evaluation correlation audit - $days days, read-only\n";
	print "Nothing is written.\n\n";
	foreach my $report ( @reports ) { &_audit_print_app($report) }
	print "\ndone - nothing written.\n";
	return 0;
}

exit main(@ARGV) unless caller;
1;
