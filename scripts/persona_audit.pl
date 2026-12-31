#!/usr/bin/perl
# persona_audit.pl - how the House character is doing, from the existing ledger.
#
#   perl scripts/persona_audit.pl [--days N] [--db PATH] [--json] [--help]
#
# Prints the persona's turn volume and quality by surface (landed, rated,
# liked, latency, model), the version history with who wrote and promoted each
# one, the active helper/guardian grants, and a drift line for a surface whose
# ratings have fallen. Strictly read-only: it reads guide_turn, the persona
# record and the grant settings, and writes nothing.
#
# The maths lives in persona_audit_report() so a test can drive it with fixture
# rows; main() is the CLI.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Spec ();
require Mojo::JSON;

# A number from a stored text column, or undef.
sub _persona_audit_number {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	return undef unless "$value" =~ /^\s*\d+(?:\.\d+)?\s*$/;
	return $value + 0;
}

# A percentage, rounded, or 0 when there is no denominator.
sub _persona_audit_pct {
	my ($part, $whole) = @_;
	return 0 unless $whole;
	return int($part / $whole * 100 + 0.5);
}

# The whole report, from rows already in memory. No database, no writes, which
# is what lets a test pass fixture turns straight in. opts:
#   since      epoch ms; rows older than this are skipped
#   days       the window the caller asked for (reported, not recomputed)
#   persona    the active persona hash (optional)
#   active     the active persona row (optional)
#   versions   the persona rows, newest first (optional)
#   grants     the grant list from the_jawn_grants_read (optional)
# A report-only scan for dependency markers in the persona's own answers. A
# persona that says "I missed you" or "you need me" is cultivating attachment,
# not helping. It never blocks a turn; it names the phrase and the surface so the
# owner can look. Bounded to ten turns in the report.
my @NEEDY_PHRASES = (
	'i missed you',
	'i was waiting',
	"i've been waiting",
	"please don't go",
	"don't leave me",
	'i need you',
	'you need me',
	'only i understand',
	'only i know you',
	'no one else understands',
	"you're all i have",
	'stay with me',
);

sub persona_audit_neediness {
	my ($rows) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	my (%phrase, @turns);
	for my $row ( @$rows ) {
		next unless ref $row eq 'HASH';
		my $answer = $row->{'answer'};
		next unless defined $answer && !ref $answer && length $answer;
		my $flat = lc $answer;
		my @found;
		for my $p ( @NEEDY_PHRASES ) {
			push @found, $p if index($flat, $p) >= 0;
		}
		next unless @found;
		$phrase{$_}++ for @found;
		push @turns, {
			surface => (defined $row->{'surface'} && !ref $row->{'surface'}) ? "$row->{'surface'}" : '',
			at => _persona_audit_number($row->{'timestamp'}) || 0,
			phrases => \@found,
		};
	}
	my @shown = @turns;
	@shown = @shown[0 .. 9] if @shown > 10;
	return {
		hits => scalar @turns,
		by_phrase => { map { $_ => $phrase{$_} } sort keys %phrase },
		turns => \@shown,
	};
}

sub persona_audit_report {
	my ($rows, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$rows = [] unless ref $rows eq 'ARRAY';
	my $since = _persona_audit_number($opts->{'since'});
	my $days = _persona_audit_number($opts->{'days'});
	$days = 7 unless defined $days && $days > 0;

	my (%surface, $turns, $rated, $liked, $handoffs);
	$turns = $rated = $liked = $handoffs = 0;
	for my $row ( @$rows ) {
		next unless ref $row eq 'HASH';
		my $ts = _persona_audit_number($row->{'timestamp'});
		$ts = _persona_audit_number($row->{'server_time'}) unless defined $ts;
		next if defined $since && defined $ts && $ts < $since;
		$turns++;
		my $name = (defined $row->{'surface'} && !ref $row->{'surface'} && length $row->{'surface'})
			? "$row->{'surface'}" : 'guide';
		my $s = $surface{$name} ||= {
			surface => $name, turns => 0, landed => 0,
			rated => 0, liked => 0, latency => 0, latency_n => 0, model => '',
		};
		$s->{'turns'}++;
		my $verdict = $row->{'verdict'};
		my $outcome = $row->{'outcome'};
		$handoffs++ if defined $outcome && !ref $outcome && $outcome eq 'handoff';
		$s->{'landed'}++ if (defined $row->{'action_ok'} && "$row->{'action_ok'}" eq '1')
			|| (defined $outcome && ($outcome eq 'confirmed' || $outcome eq 'verified'));
		if (defined $verdict && !ref $verdict && "$verdict" =~ /^[01]$/) {
			$s->{'rated'}++;
			$rated++;
			if ("$verdict" eq '1') { $s->{'liked'}++; $liked++; }
		}
		my $lat = _persona_audit_number($row->{'latency_ms'});
		if (defined $lat) { $s->{'latency'} += $lat; $s->{'latency_n'}++; }
		my $model = $row->{'model'};
		$s->{'model'} = "$model" if defined $model && !ref $model && length $model;
	}

	my @surfaces;
	my @drift;
	for my $name ( sort keys %surface ) {
		my $s = $surface{$name};
		my $avg = $s->{'latency_n'} ? int($s->{'latency'} / $s->{'latency_n'} + 0.5) : undef;
		push @surfaces, {
			surface => $name,
			turns => $s->{'turns'},
			landed => $s->{'landed'},
			rated => $s->{'rated'},
			liked => $s->{'liked'},
			rate => _persona_audit_pct($s->{'liked'}, $s->{'rated'}),
			latency_ms => $avg,
			model => $s->{'model'},
		};
		push @drift, {
			surface => $name,
			rated => $s->{'rated'},
			rate => _persona_audit_pct($s->{'liked'}, $s->{'rated'}),
		} if $s->{'rated'} >= 3 && _persona_audit_pct($s->{'liked'}, $s->{'rated'}) < 50;
	}

	my @versions;
	my @promotions;
	for my $v ( @{ ref $opts->{'versions'} eq 'ARRAY' ? $opts->{'versions'} : [] } ) {
		next unless ref $v eq 'HASH';
		my $row = {
			version => _persona_audit_number($v->{'version'}) || 0,
			status => defined $v->{'status'} && !ref $v->{'status'} ? "$v->{'status'}" : '',
			name => defined $v->{'name'} && !ref $v->{'name'} ? "$v->{'name'}" : '',
			created_by => defined $v->{'created_by'} && !ref $v->{'created_by'} ? "$v->{'created_by'}" : '',
			promoted_by => defined $v->{'promoted_by'} && !ref $v->{'promoted_by'} ? "$v->{'promoted_by'}" : '',
		};
		push @versions, $row;
		push @promotions, $row if length $row->{'promoted_by'};
	}

	my @grants;
	for my $g ( @{ ref $opts->{'grants'} eq 'ARRAY' ? $opts->{'grants'} : [] } ) {
		next unless ref $g eq 'HASH';
		next if length($g->{'revoked_at'} // '');
		push @grants, {
			principal => $g->{'principal'} // '',
			grantee => $g->{'grantee'} // '',
			role => $g->{'role'} // '',
			created_by => $g->{'created_by'} // '',
		};
	}

	my $persona = ref $opts->{'persona'} eq 'HASH' ? $opts->{'persona'} : {};
	my $active = ref $opts->{'active'} eq 'HASH' ? $opts->{'active'} : undef;
	return {
		days => $days,
		since => $since,
		turns => $turns,
		rated => $rated,
		liked => $liked,
		rate => _persona_audit_pct($liked, $rated),
		handoffs => $handoffs,
		surfaces => \@surfaces,
		drift => \@drift,
		persona => {
			name => defined $persona->{'name'} ? $persona->{'name'} : '',
			active_version => $active ? (_persona_audit_number($active->{'version'}) || 0) : 0,
			active_uuid => $active && defined $active->{'uuid'} ? "$active->{'uuid'}" : '',
		},
		versions => \@versions,
		promotions => \@promotions,
		grants => \@grants,
		neediness => persona_audit_neediness($rows),
	};
}

sub _persona_audit_print {
	my ($report) = @_;
	$report = {} unless ref $report eq 'HASH';
	my $days = $report->{'days'} || 0;
	print "persona audit - the last $days day(s) (read-only)\n";
	print 'turns: ' . ($report->{'turns'} || 0)
		. '  rated: ' . ($report->{'rated'} || 0)
		. '  liked: ' . ($report->{'liked'} || 0)
		. '  rate: ' . ($report->{'rate'} || 0) . "%\n";
	print 'handoffs: ' . ($report->{'handoffs'} || 0) . "\n" if ($report->{'handoffs'} || 0) > 0;
	my @surfaces = @{ $report->{'surfaces'} || [] };
	if (@surfaces) {
		print "by surface:\n";
		for my $s ( @surfaces ) {
			print '  ' . sprintf('%-10s', $s->{'surface'})
				. ' turns ' . $s->{'turns'}
				. '  landed ' . $s->{'landed'}
				. '  rated ' . $s->{'rated'}
				. '  liked ' . $s->{'liked'}
				. '  ' . $s->{'rate'} . '%'
				. '  ' . (defined $s->{'latency_ms'} ? $s->{'latency_ms'} . 'ms' : '-')
				. '  ' . (length $s->{'model'} ? $s->{'model'} : '-') . "\n";
		}
	}
	my $p = $report->{'persona'} || {};
	print 'persona: ' . ($p->{'name'} || '(none)')
		. '  active v' . ($p->{'active_version'} || 0) . "\n";
	my @versions = @{ $report->{'versions'} || [] };
	if (@versions) {
		print "versions:\n";
		for my $v ( @versions ) {
			print '  v' . $v->{'version'} . ' ' . $v->{'status'}
				. '  written by ' . ($v->{'created_by'} || '-')
				. '  promoted by ' . ($v->{'promoted_by'} || '-') . "\n";
		}
	}
	my @grants = @{ $report->{'grants'} || [] };
	if (@grants) {
		print "grants:\n";
		for my $g ( @grants ) {
			print '  ' . ($g->{'grantee'} || '?') . ' is a ' . ($g->{'role'} || '?')
				. ' for ' . ($g->{'principal'} || '?')
				. '  granted by ' . ($g->{'created_by'} || '-') . "\n";
		}
	}
	my @drift = @{ $report->{'drift'} || [] };
	if (@drift) {
		print "drift (fewer than half of rated turns liked):\n";
		for my $d ( @drift ) {
			print '  ' . $d->{'surface'} . '  ' . $d->{'rate'} . '% of ' . $d->{'rated'} . " rated\n";
		}
	}
	my $needy = $report->{'neediness'} || {};
	if (($needy->{'hits'} || 0) > 0) {
		print 'neediness: ' . $needy->{'hits'} . ' turn(s) carry a dependency phrase';
		my %by = %{ $needy->{'by_phrase'} || {} };
		print ' (' . join(', ', map { $_ . ' x' . $by{$_} } sort keys %by) . ')' if %by;
		print "\n";
	}
	return;
}

sub main {
	my @argv = @_;
	my ($help, $json, $days, $db_opt) = (0, 0, undef, '');
	my ($days_eq) = map { /^--days=(\d+)$/ ? $1 : () } @argv;
	$days = $days_eq if defined $days_eq;
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--days' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) {
			$days = $argv[++$i];
		}
		elsif ($arg eq '--db') {
			unless (defined $argv[$i + 1] && length $argv[$i + 1]) {
				print STDERR "persona audit: --db needs a path\n";
				return 2;
			}
			$db_opt = $argv[++$i];
		}
		elsif ($arg eq '--json') { $json = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $help = 1 }
	}
	$days = 7 unless defined $days && $days > 0;
	if ($help) {
		print <<'USAGE';
persona_audit.pl - how the House character is doing, read-only

  perl scripts/persona_audit.pl [--days N] [--db PATH] [--json]

  --days N    how many days back to report (default 7)
  --db PATH   database to read (default the house's own database)
  --json      print the same report as one JSON object
  --help      this text

Reads guide_turn, the persona record and the persona grants. Prints volume and
quality by surface (landed, rated, liked, latency, model), the version history
with who wrote and promoted each one, the active helper/guardian grants, a
drift line for a surface whose ratings fell, and a report-only scan for
dependency phrases in the persona's own answers. Writes nothing.
USAGE
		return 0;
	}

	# A --db path is resolved against the caller before the chdir, so a relative
	# throwaway store names the file the caller meant.
	my $db_override = length $db_opt ? File::Spec->rel2abs($db_opt) : '';
	chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";

	my $now;
	if (length $db_override) {
		unless (-e $db_override) {
			print STDERR "persona audit: no database at $db_override - run this from the house's own tree\n";
			return 2;
		}
		# A named --db is a throwaway or another tree's file: open it read-only
		# and skip the house modules that need config.json. The domain modules
		# are loaded once, before the grabber override, so a late AUTOLOAD cannot
		# replace the read-only handle.
		require JawnOS::DB;
		eval {
			require JawnOS::Domain::Loader;
			require JawnOS::Domain::TheJawn;
			require JawnOS::Domain::Key;
			require JawnOS::Domain::Name;
			require JawnOS::Domain::Say;
			1;
		} or do {
			my $error = $@ || 'unknown load error';
			print STDERR "persona audit: could not load the app modules: $error\n";
			return 2;
		};
		my $ADAPTER = JawnOS::DB->new(dbfile => $db_override);
		my $SQL = $ADAPTER->sqlite;
		my $DB = $ADAPTER;
		unless (eval { $DB->query('PRAGMA query_only = 1'); 1 }) {
			print STDERR "persona audit: could not open $db_override read-only\n";
			return 2;
		}
		{
			no warnings 'once';
			no warnings 'redefine';
			*subs::database_grabber = sub { return ($DB, $db_override, $SQL) };
			*subs::database_path = sub { return $db_override };
		}
		$now = int(time() * 1000);
	}
	else {
		require './perl/subroutines.pl';
		$now = &subs::rightNow();
	}

	my $since = $now - $days * 86400 * 1000;
	my $rows = eval {
		&subs::db_query(
			q{select * from guide_turn where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and coalesce(path, '') <> 'semantic_shadow' order by cast(timestamp as integer) desc},
			$since, $now)->hashes->to_array;
	};
	unless (defined $rows) {
		print STDERR "persona audit: the turn ledger could not be read\n";
		return 2;
	}

	my $active = eval {
		&subs::db_raw(q{select uuid, version, status, name, created_by, promoted_by from persona where status = 'active' order by version desc limit 1})->[0];
	};
	my $versions = eval {
		&subs::db_raw(q{select uuid, version, status, name, created_by, promoted_by from persona order by version desc limit 20});
	} || [];
	my $persona = eval { &subs::the_jawn_persona({}) } || {};
	my $grants = eval { &subs::the_jawn_grants_read() } || [];

	my $report = persona_audit_report($rows, {
		since => $since,
		days => $days,
		persona => $persona,
		active => (ref $active eq 'HASH' ? $active : undef),
		versions => $versions,
		grants => $grants,
	});

	if ($json) {
		print Mojo::JSON::encode_json($report), "\n";
		return 0;
	}
	_persona_audit_print($report);
	return 0;
}

exit(main(@ARGV)) unless caller;

1;
