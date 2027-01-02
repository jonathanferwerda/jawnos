#!/usr/bin/perl
# tests-for: lib/JawnOS/DB.pm engine/crates/jawnql-service/src/ir_query.rs
# covers:    job 00001352 — the JawnOS::DB typed select() builder (and the SQL
#            subset) over a real jawnqld: a where() on a column the select list
#            does not name (app) resolves, because both plans scan every column
#            and project afterwards (the shape the SQL-lowered plan has); the
#            old narrowed scan failed with SVC_UNSUPPORTED: IR plan: no such
#            column: app.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use Time::HiRes ();
use JSON::PP ();
use DBI ();
use DBD::JawnQL ();
use JawnOS::DB ();

my $root = "$FindBin::Bin/..";

sub find_tool {
	my ($name) = @_;
	for my $e (qw(JAWNQLD_BIN JAWNQLD)) {
		return $ENV{$e} if defined $ENV{$e} && length $ENV{$e};
	}
	my @dirs;
	push @dirs, $ENV{'CARGO_TARGET_DIR'} if defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'};
	for my $c ("$root/perl/jawnql/$name", "$root/engine/target/release/$name", "$root/engine/target/debug/$name",
		(map { ("$_/release/$name", "$_/debug/$name") } @dirs)) {
		return $c if -f $c && -x $c;
	}
	return undef;
}

my $jawnqld = find_tool('jawnqld');
plan skip_all => 'no jawnqld binary on this host (build it with scripts/build_jawnql.pl or cargo build -p jawnql-service)'
	unless defined $jawnqld;

my $dir = tempdir('jawnql-select-builder-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $key = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
my $sock = "$dir/select.sock";
my $out = "$dir/daemon.out";
my $err = "$dir/daemon.err";
my $pid = fork();
plan skip_all => "fork failed: $!" unless defined $pid;
if (!$pid) {
	open STDOUT, '>', $out or exit 127;
	open STDERR, '>', $err or exit 127;
	exec($jawnqld, '--db', "$dir/select.jawnql", '--key-hex', $key, '--socket', $sock,
		'--device-class', 'leaf', '--json');
	exit 127;
}
my $deadline = Time::HiRes::time() + 8;
my $ready = 0;
while (Time::HiRes::time() < $deadline) {
	if (-S $sock) { $ready = 1; last }
	my $alive = waitpid($pid, 1);
	last if $alive == $pid || $alive == -1;
	Time::HiRes::sleep(0.05);
}
if (!$ready) {
	kill 'TERM', $pid;
	waitpid($pid, 0);
	my $text = '';
	if (open my $fh, '<', $err) { local $/; $text = <$fh> // ''; close $fh }
	$text =~ s/\s+/ /g;
	plan skip_all => 'jawnqld did not bind the socket: ' . substr($text, 0, 200);
}

END {
	local $?;
	if ($pid) {
		kill 'TERM', $pid;
		waitpid($pid, 0);
	}
}

my $backend = DBD::JawnQL::Backend->new(socket => $sock);
my $db = JawnOS::DB->new(engine => 'jawnql', backend => $backend);

sub rows_of {
	my ($res) = @_;
	return [ map { [ @$_ ] } @{ $res->arrays } ];
}

$db->insert('settings', { setting => 'pos', value => 'person', app => 'phone', id => 1 });
$db->insert('settings', { setting => 'mab', value => 'vendor', app => 'work', id => 2 });

# --- the raw SQL subset works (the path that already resolved app) -----------
my $raw = $db->query('SELECT setting, value FROM settings WHERE setting = ? ORDER BY setting', 'pos');
is_deeply(rows_of($raw), [ [ 'pos', 'person' ] ], 'the raw SQL subset returns the inserted row');

# --- the typed select builder filters on a column it does not select ---------
my $sel = eval {
	$db->select('settings', [ 'setting', 'value' ], { app => 'phone' }, { order_by => 'setting' });
};
ok(!$@, 'select() with a where on a column outside the select list runs') or diag "select() died: $@";
is_deeply(rows_of($sel), [ [ 'pos', 'person' ] ], 'the builder returns the row filtered by app');

my $work = eval { $db->select('settings', [ 'setting', 'value' ], { app => 'work' }) };
ok(!$@, 'select() with a second where value runs') or diag "select() died: $@";
is_deeply(rows_of($work), [ [ 'mab', 'vendor' ] ], 'the builder filters by the other app value');

my $named = eval { $db->select('settings', [ 'setting' ], { setting => 'pos' }) };
ok(!$@, 'select() with a where on a selected column still runs') or diag "select() died: $@";
is_deeply(rows_of($named), [ [ 'pos' ] ], 'the selected-column where returns the row');

# --- star builder (no select list) still scans every column ------------------
my $star = eval { $db->select('settings', undef, { app => 'phone' }) };
ok(!$@, 'select() without a column list runs') or diag "select() died: $@";
my @star_cols = sort @{ $star->columns || [] };
is_deeply(\@star_cols, [ 'app', 'id', 'setting', 'value' ], 'the star builder returns every column');

# --- order_by and limit through the builder ---------------------------------
my $ordered = eval {
	$db->from('settings')->select([ 'setting', 'value' ])->where({ app => { '!=' => 'nobody' } })
		->order_by('setting DESC')->limit(2)->run;
};
ok(!$@, 'select() with an operator where, order_by and limit runs') or diag "select() died: $@";
is_deeply(rows_of($ordered), [ [ 'pos', 'person' ], [ 'mab', 'vendor' ] ], 'order_by DESC and limit apply to the builder rows');

done_testing();
