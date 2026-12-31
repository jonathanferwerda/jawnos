#!/usr/bin/perl
# jawnql_query.pl - read-only SQL query CLI for JawnOS scripts (jawnql slice 9,
# job 00000955).
#
# Replaces the read-only `sqlite3 -readonly ... "SQL"` calls in house scripts
# and tools. It prefers the jawnql query path when one is configured and falls
# back to the DBI / DBD::SQLite read-only handle, so SQLite stays the default
# until the engine row-export query command is wired (docs/jawnql.md, slice 9).
#
# The jawnql leg is the existing one-JSON-line row-export wire used by the
# dual-read tooling: send {"sql":"..."} on stdin and read
# {"columns":[...],"rows":[[[type,value],...],...]} (or plain values) on
# stdout. Set JAWNQL_QUERY_CMD (or --jawnql-cmd) to a command that speaks it;
# trailing --db PATH --json is appended. A {"pending":1,...} or {"error":...}
# answer falls back to SQLite in auto mode and is an error under --backend jawnql.
#
# Usage:
#   perl scripts/jawnql_query.pl [--db PATH] [--backend auto|jawnql|sqlite]
#        [--jawnql-cmd CMD] [--json] [--header] [--separator SEP]
#        [--timeout SEC] SQL [SQL...]
#
# Output matches the sqlite3 CLI basics: one row per line, columns joined by
# --separator (default "|"), NULL as an empty field, no header unless --header.
# Only read statements are accepted (SELECT/WITH/EXPLAIN/VALUES and read-only
# PRAGMA); a write statement is refused before any backend runs.

use strict;
use warnings;
use File::Basename qw(dirname);
use File::Spec ();
use Getopt::Long qw(GetOptionsFromArray);
use JSON::PP ();

# The rows and JSON this CLI prints are UTF-8 text; declare it so the output
# audit sees a text CLI (no double encoding: JSON::PP->new encodes characters).
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $root = dirname(dirname(File::Spec->rel2abs(__FILE__)));

sub usage {
	print STDERR <<'TEXT';
usage: jawnql_query.pl [--db PATH] [--backend auto|jawnql|sqlite] [--jawnql-cmd CMD]
                       [--json] [--header] [--separator SEP] [--timeout SEC] SQL
Read-only SQL query for JawnOS scripts (jawnql first when JAWNQL_QUERY_CMD is set,
DBI/SQLite read-only fallback). SQL may also arrive on stdin.
TEXT
}

# Strip leading whitespace and SQL comments.
sub _strip_leading {
	my ($sql) = @_;
	$sql = '' unless defined $sql;
	my $changed = 1;
	while ($changed) {
		$changed = 0;
		if ($sql =~ s/^\s+//) { $changed = 1 }
		if ($sql =~ s/^--[^\n]*(?:\n|\z)//) { $changed = 1 }
		if ($sql =~ s{^/\*.*?\*/}{}s) { $changed = 1 }
	}
	return $sql;
}

# Refuse a statement that could write or run several statements. Strings and
# quoted identifiers are skipped so a ';' inside a value is not a separator.
sub readonly_statement {
	my ($input) = @_;
	my $sql = _strip_leading($input);
	return (0, 'empty statement') unless length $sql;
	my $scan = $sql;
	$scan =~ s/'[^']*'//g;
	$scan =~ s/"(?:[^"]|"")*"//g;
	$scan =~ s/`[^`]*`//g;
	$scan =~ s/\[[^\]]*\]//g;
	$scan =~ s/--[^\n]*//g;
	$scan =~ s{/\*.*?\*/}{}gs;
	if ($scan =~ /;\s*\S/) {
		return (0, 'only one statement is allowed');
	}
	$scan =~ s/;\s*\z//;
	my ($head) = $scan =~ /^\s*([A-Za-z]+)/;
	$head = lc($head // '');
	return (0, 'only a read statement is allowed')
		unless $head eq 'select' || $head eq 'with' || $head eq 'explain'
			|| $head eq 'values' || $head eq 'pragma';
	if ($head eq 'pragma' && $scan =~ /=/) {
		return (0, 'a writing pragma is not allowed');
	}
	return (1, undef);
}

sub _unwrap_cell {
	my ($cell) = @_;
	return undef unless defined $cell;
	if (ref $cell eq 'ARRAY' && @{$cell} == 2 && !ref $cell->[1] && !ref $cell->[0]) {
		my ($type, $value) = @{$cell};
		return undef if defined $type && lc $type eq 'null';
		return $value;
	}
	if (ref $cell) {
		return JSON::PP->new->canonical->encode($cell);
	}
	return $cell;
}

# Run the jawnql query command. Returns (columns, rows) on success, or undef
# when the command is absent, answers pending/error, or returns no row set.
sub jawnql_query_cmd {
	my ($cmd, $db, $sql) = @_;
	return undef unless defined $cmd && length $cmd;
	my @argv = ref $cmd eq 'ARRAY'
		? @{$cmd}
		: do {
			require Text::ParseWords;
			Text::ParseWords::shellwords($cmd);
		};
	return undef unless @argv;
	require IPC::Open3;
	require Symbol;
	my $err = Symbol::gensym();
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @argv, '--db', $db, '--json') };
	return undef unless $pid;
	my $payload = JSON::PP->new->canonical->encode({ sql => $sql }) . "\n";
	print {$in} $payload;
	close $in;
	local $/;
	my $body = <$out>;
	my $errbody = <$err>;
	close $out;
	close $err;
	waitpid($pid, 0);
	my $rc = $? >> 8;
	return undef unless $rc == 0;
	$body =~ s/^\s+|\s+\z//g;
	return undef unless defined $body && length $body;
	my $doc = eval { JSON::PP->new->decode($body) };
	return undef unless ref $doc eq 'HASH';
	return undef if $doc->{'pending'} || defined $doc->{'error'} || ref $doc->{'rows'} ne 'ARRAY';
	my $cols = ref $doc->{'columns'} eq 'ARRAY' ? [ @{$doc->{'columns'}} ] : [];
	my @rows;
	for my $row (@{$doc->{'rows'}}) {
		my @cells = ref $row eq 'ARRAY' ? @{$row} : ($row);
		push @rows, [ map { _unwrap_cell($_) } @cells ];
	}
	return ($cols, \@rows);
}

sub sqlite_query {
	my ($db, $sql, $timeout) = @_;
	require DBI;
	my $dbh = DBI->connect('dbi:SQLite:dbname=' . $db, '', '', {
		RaiseError => 1,
		PrintError => 0,
		AutoCommit => 1,
		sqlite_busy_timeout => (defined $timeout ? $timeout : 10) * 1000,
	});
	$dbh->do('PRAGMA query_only=1');
	my $sth = $dbh->prepare($sql);
	$sth->execute;
	my $cols = [ @{ $sth->{'NAME'} || [] } ];
	my @rows;
	while (my $row = $sth->fetchrow_arrayref) {
		push @rows, [ @{$row} ];
	}
	$sth->finish;
	$dbh->disconnect;
	return ($cols, \@rows);
}

sub _format_value {
	my ($value) = @_;
	return '' unless defined $value;
	return $value;
}

sub main {
	my (@argv) = @_;
	my %opt = (
		backend => 'auto',
		json => 0,
		header => 0,
		separator => '|',
		timeout => 10,
	);
	my $ok = GetOptionsFromArray(\@argv, \%opt,
		'db=s' => \$opt{'db'},
		'backend=s' => \$opt{'backend'},
		'jawnql-cmd=s' => \$opt{'jawnql_cmd'},
		'json' => \$opt{'json'},
		'header' => \$opt{'header'},
		'separator=s' => \$opt{'separator'},
		'timeout=i' => \$opt{'timeout'},
		'help|h' => \$opt{'help'},
	);
	usage() unless $ok;
	if ($opt{'help'}) { usage(); return 0; }
	$opt{'backend'} = lc($opt{'backend'} // 'auto');
	unless ($opt{'backend'} =~ /^(?:auto|jawnql|sqlite)$/) {
		print STDERR "jawnql_query.pl: unknown backend '$opt{'backend'}'\n";
		return 2;
	}
	$opt{'db'} = $ENV{'JAWNOS_DB'} if !defined $opt{'db'} && defined $ENV{'JAWNOS_DB'};
	$opt{'db'} = "$root/database/jawnos.db" unless defined $opt{'db'} && length $opt{'db'};
	my $db = $opt{'db'};
	unless (-r $db) {
		print STDERR "jawnql_query.pl: no readable database: $db\n";
		return 1;
	}
	my $sql = join ' ', @argv;
	if (!length $sql) {
		local $/;
		$sql = <STDIN> // '';
	}
	my ($readonly, $why) = readonly_statement($sql);
	unless ($readonly) {
		print STDERR "jawnql_query.pl: refused: $why\n";
		return 1;
	}

	my ($cols, $rows, $used);
	if ($opt{'backend'} eq 'jawnql' || $opt{'backend'} eq 'auto') {
		my $cmd = defined $opt{'jawnql_cmd'} && length $opt{'jawnql_cmd'}
			? $opt{'jawnql_cmd'}
			: ($ENV{'JAWNQL_QUERY_CMD'} // undef);
		my ($got_cols, $got_rows) = jawnql_query_cmd($cmd, $db, $sql);
		if (defined $got_rows) {
			$cols = $got_cols;
			$rows = $got_rows;
			$used = 'jawnql';
		}
		elsif ($opt{'backend'} eq 'jawnql') {
			print STDERR "jawnql_query.pl: jawnql query command unavailable or pending for $db\n";
			return 1;
		}
	}
	if (!defined $rows) {
		my @got = eval { sqlite_query($db, $sql, $opt{'timeout'}) };
		if ($@) {
			my $err = $@;
			$err =~ s/\s+\z//;
			print STDERR "jawnql_query.pl: $err\n";
			return 1;
		}
		($cols, $rows) = @got;
		$used = 'sqlite';
	}

	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({
			backend => $used,
			columns => $cols,
			rows => $rows,
		}), "\n";
		return 0;
	}
	if ($opt{'header'}) {
		print join($opt{'separator'}, @{$cols}), "\n";
	}
	for my $row (@{$rows}) {
		print join($opt{'separator'}, map { _format_value($_) } @{$row}), "\n";
	}
	return 0;
}

exit(main(@ARGV)) unless caller;
1;
