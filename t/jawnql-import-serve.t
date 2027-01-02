#!/usr/bin/perl
# tests-for: engine/crates/jawnql-cli/src/import.rs engine/crates/jawnql-cli/tests/import_bundle.rs
# covers:    job 00001355 (jawnql usability gap): `jawnql import-bundle` writes
#            the jawnql-txn DurableTxnStore format, so a real `jawnqld` opens the
#            imported store (no TXN_CORRUPT) and serves its rows and typed values
#            through DBD::JawnQL / JawnOS::DB, and keeps accepting writes.
#            Skipped when the staged perl/jawnql/jawnql and jawnqld are absent.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP qw(decode_json);
use POSIX qw(WNOHANG);
use Test::More;
use Time::HiRes qw(time sleep);

my $root     = abs_path("$FindBin::Bin/..");
my $daemon   = "$root/perl/jawnql/jawnqld";
my $cli      = "$root/perl/jawnql/jawnql";
my $importer = "$root/scripts/jawnql_import_sqlite.pl";

plan skip_all => 'no staged perl/jawnql/jawnqld and perl/jawnql/jawnql (run perl scripts/build_jawnql.pl --build)'
	unless -x $daemon && -x $cli;

for my $mod (qw(DBI DBD::SQLite DBD::JawnQL)) {
	eval "require $mod";
	plan skip_all => "$mod is not installed" if $@;
}
require JawnOS::DB;

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub wait_for {
	my ($cond, $timeout) = @_;
	my $deadline = time() + $timeout;
	while (time() < $deadline) {
		return 1 if $cond->();
		sleep 0.05;
	}
	return 0;
}

sub start_daemon {
	my ($dir, $tag, $db, $key, $sock) = @_;
	my $err = "$dir/$tag.err";
	my $out = "$dir/$tag.out";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open STDOUT, '>', $out or exit 127;
		open STDERR, '>', $err or exit 127;
		exec($daemon, '--db', $db, '--key-hex', $key, '--socket', $sock,
			'--device-class', 'leaf', '--json');
		exit 127;
	}
	return ($pid, $err, $out);
}

sub stop_daemon {
	my ($pid) = @_;
	kill 'TERM', $pid;
	my $deadline = time() + 10;
	while (time() < $deadline) {
		my $r = waitpid($pid, WNOHANG);
		return 1 if $r == $pid || $r == -1;
		sleep 0.05;
	}
	kill 'KILL', $pid;
	waitpid($pid, 0);
	return 0;
}

my $dir     = tempdir(CLEANUP => 1);
my $fixture = "$dir/fixture.db";
my $sql     = DBI->connect("dbi:SQLite:dbname=$fixture", '', '', { RaiseError => 1, PrintError => 0 });
$sql->do('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, qty INTEGER, price REAL, data BLOB)');
$sql->do('CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT) WITHOUT ROWID');
my $ins = $sql->prepare('INSERT INTO items (id, name, qty, price, data) VALUES (?,?,?,?,?)');
$ins->execute(7, 'plum', -3, 0.1, pack('H*', '00ff'));
$ins->execute(9, 'plain', 42, 2.5, undef);
$sql->do("INSERT INTO kv (k, v) VALUES ('a','alpha')");
$sql->disconnect;

my $key    = '11' x 32;
my $bundle = "$dir/bundle";
my $store  = "$dir/store.jawnql";

my $out = `'$^X' '$importer' --source '$fixture' --dest '$bundle' --json 2>&1`;
is($? >> 8, 0, 'jawnql_import_sqlite.pl writes the migration bundle') or diag $out;

$out = `'$cli' import-bundle --bundle '$bundle' --db '$store' --key-hex '$key' --json 2>&1`;
is($? >> 8, 0, 'import-bundle imports into the durable transaction store') or diag $out;
my $report = eval { decode_json($out) } || {};
ok($report->{'ok'} ? 1 : 0, 'the import report is ok') or diag $out;
is($report->{'rows'}, 3, 'the report counts the three imported rows');

$out = `'$cli' doctor --db '$store' --key-hex '$key' --json 2>&1`;
is($? >> 8, 0, 'jawnql doctor passes on the imported store') or diag $out;
my $doctor = eval { decode_json($out) } || {};
ok(!$doctor->{'first_failure'}, 'doctor reports no first failure') or diag $out;

my $sock = "$dir/jawnqld.sock";
my ($pid, $err, $daemon_out) = start_daemon($dir, 'imported', $store, $key, $sock);
my $ready = wait_for(sub {
	my $r = waitpid($pid, WNOHANG);
	die "jawnqld exited before ready: " . slurp($err) if $r == $pid;
	return slurp($err) =~ /"ok":true/;
}, 20);
ok($ready, 'jawnqld opens the imported store and writes its ready line') or diag slurp($err);

SKIP: {
	skip 'the daemon did not open the imported store', 12 unless $ready;

	my $backend = DBD::JawnQL::Backend->new(socket => $sock);
	my $db = JawnOS::DB->new(engine => 'jawnql', backend => $backend);

	my $r = eval { $db->query('SELECT id, name, qty, price, data FROM items ORDER BY id') };
	ok(!$@, 'JawnOS::DB queries the imported items table') or diag $@;
	my @row = $r ? map { [@$_] } @{ $r->arrays } : ();
	is(scalar @row, 2, 'two imported rows come back');
	is("$row[0][0]", '7', 'the first row id is the imported integer');
	is("$row[0][1]", 'plum', 'the first row text is intact');
	is("$row[0][2]", '-3', 'the first row integer is the imported value');
	is("$row[0][3]", '0.1', 'the first row real is the imported value');
	is("$row[0][4]", '{"$bytes":"00ff"}', 'the BLOB cell is served as its tagged hex text');
	is("$row[1][1]", 'plain', 'the second row text is intact');

	my $kv = eval { $db->query('SELECT k, v FROM kv') };
	ok(!$@, 'JawnOS::DB queries the WITHOUT ROWID imported table') or diag $@;
	my @kv = $kv ? map { [@$_] } @{ $kv->arrays } : ();
	is(scalar @kv, 1, 'the WITHOUT ROWID row comes back');

	my $insert = eval { $db->insert('items', { id => 11, name => 'new', qty => 1, price => 0.5 }) };
	ok(!$@, 'JawnOS::DB inserts into the imported store') or diag $@;
	my $after = eval { $db->query('SELECT id, name FROM items WHERE id = 11') };
	my @after = $after ? map { [@$_] } @{ $after->arrays } : ();
	is(scalar @after, 1, 'the inserted row reads back from the imported store');

	is(stop_daemon($pid), 1, 'the daemon stops on SIGTERM');
}

ok(!(-e $daemon_out && slurp($daemon_out) =~ /\S/), 'jawnqld wrote nothing to stdout while serving');

done_testing();
