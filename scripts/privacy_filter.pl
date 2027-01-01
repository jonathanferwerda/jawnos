#!/usr/bin/perl

# Filter private, sensitive and censor-triggering text before a model provider
# sees it. The same engine is used by ai_chat_raw (Guide, Coding, Evaluation,
# Pen) and the Coding agent's sql tool; this script is the outside/Zed tool.
#
#   perl scripts/privacy_filter.pl [--provider alibaba] [--categories secret,personal,anatomy,profanity]
#   echo 'mail jane@example.com' | perl scripts/privacy_filter.pl
#   perl scripts/privacy_filter.pl --file note.txt --report
#   perl scripts/privacy_filter.pl --sql "select title, data from appointments limit 5"
#   perl scripts/privacy_filter.pl --sql "..." --db /tmp/scratch.db --json
#
# Text mode reads --file arguments or stdin. SQL mode runs one read-only
# SELECT/WITH and filters every cell with the same categories; secret-looking
# columns are replaced whole. Placeholders are the same [[EMAIL_1]] /
# [[ANATOMY_2]] tokens and fixed labels ([expletive], [redacted credential]) the
# model wire uses; --restore maps the numbered tokens back for local inspection.
# Exit 0 on success, 1 on a database/privacy error, 2 on bad usage.

use strict;
use warnings;
use utf8;

use FindBin ();
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Encode qw(decode encode);
require "$FindBin::Bin/../lib/JawnOS/Domain/PrivacyFilter.pm";

my %opt = (
	provider    => 'tool',
	categories  => '',
	restore     => 0,
	json        => 0,
	report      => 0,
	file        => [],
	'extra-term'=> [],
	sql         => '',
	db          => 'database/jawnos.db',
	'max-rows'  => 195,
	help        => 0,
);
if (!GetOptions(
		\%opt,
		'provider=s',
		'categories=s',
		'restore!',
		'json',
		'report',
		'file=s@',
		'extra-term=s@',
		'sql=s',
		'db=s',
		'max-rows=i',
		'help|h',
	)) {
	usage(2);
}
usage(0) if $opt{'help'};
$ENV{'JAWNOS_DB_FILE'} = $opt{'db'} if defined $opt{'db'} && length $opt{'db'};

sub house_privacy_raw {
	my ($db) = @_;
	return undef unless defined $db && length $db && -f $db;
	eval {
		require JawnOS::DB;
		my $dbh = eval { JawnOS::DB->new(dbfile => $db)->dbh };
		return undef unless $dbh;
		$dbh->{RaiseError} = 0;
		$dbh->{PrintError} = 0;
		$dbh->do('PRAGMA query_only = 1');
		my $val;
		for my $q (
			'select value from settings where app = ? and setting = ? and device = ? order by timestamp desc, id desc limit 1',
			'select value from settings where app = ? and setting = ? order by timestamp desc, id desc limit 1',
		) {
			my $sth = $dbh->prepare($q);
			next unless $sth;
			my @b = $q =~ /device/ ? ('__president', 'privacy_filter', 'all') : ('__president', 'privacy_filter');
			if ($sth->execute(@b)) {
				($val) = $sth->fetchrow_array;
				last if defined $val && length $val;
			}
		}
		eval { $dbh->disconnect };
		return $val;
	};
}

sub usage {
	my ($code) = @_;
	print <<'TXT';
usage: perl scripts/privacy_filter.pl [options] [file ...]
       echo TEXT | perl scripts/privacy_filter.pl --provider alibaba

  Text mode reads files or stdin and prints filtered text.
  SQL mode (--sql) runs one read-only SELECT/WITH against --db (default
  database/jawnos.db), caps rows, redacts secret columns and filters every cell.

  --provider NAME     model provider policy (default tool; local ollama is left
                      alone unless the house setting says mode all)
  --categories LIST   comma list: secret,personal,anatomy,profanity,custom,sensitive
  --extra-term TERM   add a custom term to hide (repeatable)
  --restore           map [[CATEGORY_n]] placeholders back for local inspection
  --file PATH         read this file (repeatable) instead of stdin
  --sql QUERY         one read-only SELECT/WITH query
  --db PATH           database for --sql (default database/jawnos.db)
  --max-rows N        row cap for --sql (default 195, max 1000)
  --json              machine-readable JSON result
  --report            print the filter counts to stderr
  --help              this text
TXT
	exit $code;
}

sub fail {
	my ($msg) = @_;
	if ($opt{'json'}) {
		print JSON::PP->new->utf8->canonical->encode({ ok => JSON::PP::false, error => "$msg" }), "\n";
	}
	else {
		print STDERR "privacy_filter: $msg\n";
	}
	exit 1;
}

sub filter_policy {
	my $cfg = subs::privacy_filter_config(house_privacy_raw($opt{'db'}));
	$cfg->{'enabled'} = 1;
	$cfg->{'mode'} = 'all';
	my @known = qw(secret personal anatomy profanity custom sensitive);
	my %known = map { $_ => 1 } @known;
	if (length $opt{'categories'}) {
		my %want;
		for my $name (split /[\s,]+/, $opt{'categories'}) {
			next unless length $name;
			fail("unknown category '$name' (known: @known)") unless $known{$name};
			$want{$name} = 1;
		}
		$cfg->{'categories'} = { map { $_ => ($want{$_} ? 1 : 0) } @known };
	}
	my $restore = $opt{'restore'} ? 1 : 0;
	$cfg->{'restore'} = {
		secret => 0, personal => $restore, profanity => $restore,
		anatomy => $restore, custom => $restore, sensitive => $restore,
	};
	my @terms = grep { defined && length } @{ $opt{'extra-term'} || [] };
	if (@terms) {
		$cfg->{'extra_terms'} = [ @{ $cfg->{'extra_terms'} || [] }, @terms ];
	}
	return subs::privacy_filter_policy($opt{'provider'}, 'cli', { privacy_filter => $cfg });
}

sub read_text_file {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or fail("cannot read $path: $!");
	local $/;
	my $bytes = <$fh>;
	close $fh;
	$bytes = '' unless defined $bytes;
	my $text = eval { decode('UTF-8', $bytes, Encode::FB_DEFAULT()) };
	return defined $text ? $text : $bytes;
}

sub read_stdin {
	binmode STDIN, ':raw';
	local $/;
	my $bytes = <STDIN>;
	$bytes = '' unless defined $bytes;
	my $text = eval { decode('UTF-8', $bytes, Encode::FB_DEFAULT()) };
	return defined $text ? $text : $bytes;
}

sub report_line {
	my ($report) = @_;
	my $counts = $report->{'counts'} || {};
	my @parts = map { "$_=$counts->{$_}" } grep { ($counts->{$_} || 0) } qw(secret personal anatomy profanity custom sensitive);
	return 'replaced=' . ($report->{'replaced'} || 0) . (@parts ? ' (' . join(' ', @parts) . ')' : '');
}

sub emit_result {
	my ($data, $text) = @_;
	if ($opt{'report'}) {
		my $line = report_line($data->{'privacy'} || {});
		print STDERR "privacy_filter: $line\n";
	}
	if ($opt{'json'}) {
		print JSON::PP->new->utf8->canonical->encode($data), "\n";
	}
	elsif (defined $text) {
		print $text;
		print "\n" if length($text) && substr($text, -1) ne "\n";
	}
	return;
}

sub run_text {
	my $policy = filter_policy();
	my $state = subs::privacy_filter_start($policy);
	my @parts;
	if (ref $opt{'file'} eq 'ARRAY' && @{ $opt{'file'} }) {
		push @parts, read_text_file($_) for @{ $opt{'file'} };
	}
	else {
		my @args = @ARGV;
		if (@args) { push @parts, read_text_file($_) for @args; }
		else {
			fail('no input on stdin; pass --file, a path, or piped text') if -t STDIN;
			push @parts, read_stdin();
		}
	}
	my $text = join("\n", @parts);
	my $out = subs::privacy_filter_apply($state, $text);
	$out = subs::privacy_filter_restore($out, $state) if $opt{'restore'};
	my $report = subs::privacy_filter_report($state);
	emit_result({ ok => JSON::PP::true, text => $out, privacy => $report }, $out);
	return;
}

sub check_select {
	my ($q) = @_;
	$q = defined $q ? "$q" : '';
	$q =~ s/^\s+|\s+$//g;
	$q =~ s/;\s*$//;
	fail('sql needs one SELECT query') unless length $q;
	fail('query is longer than 4000 characters') if length $q > 4000;
	my $scan = $q;
	$scan =~ s/'(?:''|[^'])*'/' '/g;
	$scan =~ s/"(?:""|[^"])*"/" "/g;
	fail('sql accepts one statement; remove the semicolon or the second statement') if $scan =~ /;/;
	fail('sql is read-only; only SELECT or WITH ... SELECT is allowed') unless $scan =~ /^\s*(?:select|with)\b/i;
	fail('sql is read-only; that statement or function is not allowed')
		if $scan =~ /\b(?:insert|update|delete|replace|drop|alter|create|attach|detach|pragma|vacuum|reindex|analyze|begin|commit|rollback|savepoint|release|load_extension|writefile|readfile|edit)\b/i;
	return $q;
}

sub run_sql {
	my $q = check_select($opt{'sql'});
	my $db = $opt{'db'};
	fail("database not found at $db") unless -f $db;
	my $max_rows = $opt{'max-rows'} =~ /^\d+$/ ? int($opt{'max-rows'}) : 195;
	$max_rows = 1 if $max_rows < 1;
	$max_rows = 1000 if $max_rows > 1000;
	my $dbh = eval {
		require JawnOS::DB;
		JawnOS::DB->new(dbfile => $db)->dbh;
	};
	fail('could not open the database read-only: ' . ($@ || 'unknown error')) unless $dbh;
	eval { $dbh->do('PRAGMA query_only = ON') };
	eval { $dbh->sqlite_busy_timeout(2000) } if $dbh->can('sqlite_busy_timeout');
	my $stmt = eval { $dbh->prepare($q) };
	fail('sql error: ' . ($@ || 'prepare failed')) unless $stmt;
	my $ran = eval { $stmt->execute };
	fail('sql error: ' . ($@ || 'execute failed')) unless $ran;

	my $policy = filter_policy();
	my $state = subs::privacy_filter_start($policy);
	my $cols = $stmt->{'NAME'} || [];
	my @out_cols = map {
		my $c = defined $_ ? "$_" : '';
		subs::privacy_filter_apply($state, $c);
	} @$cols;
	my @rows;
	my $more = 0;
	my $count = 0;
	while (my $row = $stmt->fetchrow_arrayref) {
		if ($count >= $max_rows) { $more = 1; last; }
		my @vals;
		for my $i (0 .. $#$row) {
			my $c = $cols->[$i] // '';
			my $raw = $row->[$i];
			my $v;
			if (subs::privacy_filter_column_secret($c)) {
				$v = '[redacted]';
			}
			elsif (!defined $raw) {
				$v = undef;
			}
			else {
				$v = "$raw";
				$v = subs::privacy_filter_apply($state, $v);
				$v = subs::privacy_filter_restore($v, $state) if $opt{'restore'};
			}
			if (defined $v) {
				$v =~ s/\x00//g;
				$v =~ s/\r?\n/ /g;
				$v = substr($v, 0, 500) . '...' if length($v) > 500;
			}
			push @vals, $v;
		}
		push @rows, \@vals;
		$count++;
	}
	eval { $stmt->finish };
	eval { $dbh->disconnect };
	my $report = subs::privacy_filter_report($state);
	if ($opt{'json'}) {
		my $data = {
			ok => JSON::PP::true,
			columns => [ @out_cols ],
			rows => [ map { [ map { defined $_ ? $_ : undef } @$_ ] } @rows ],
			row_count => $count,
			capped => ($more ? JSON::PP::true : JSON::PP::false),
			max_rows => $max_rows,
			privacy => $report,
		};
		emit_result($data, undef);
		return;
	}
	my @lines;
	if ($count) {
		push @lines, join(' | ', map { defined $_ ? "$_" : 'NULL' } @out_cols);
		for my $row (@rows) {
			push @lines, join(' | ', map { defined $_ ? "$_" : 'NULL' } @$row);
		}
	}
	my $out = @lines
		? join("\n", @lines) . "\n($count row" . ($count == 1 ? '' : 's') . ($more ? ' shown; capped at ' . $max_rows : '') . ')'
		: 'no rows';
	$out .= "\n(privacy filter: " . $report->{'replaced'} . ' value(s) replaced with placeholders)'
		if $report->{'replaced'};
	emit_result({ ok => JSON::PP::true, text => $out, privacy => $report, row_count => $count }, $out);
	return;
}

if (defined $opt{'sql'} && length $opt{'sql'}) { run_sql(); }
else { run_text(); }
exit 0;
