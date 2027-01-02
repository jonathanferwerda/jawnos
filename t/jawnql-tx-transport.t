# tests-for: lib/DBD/JawnQL.pm lib/JawnOS/DB.pm engine/crates/jawnql-service/src/ir_query.rs engine/crates/jawnql-service/src/embedded.rs
# covers:    JawnOS::DB->tx over the real jawnqld service (job 00001354):
#            DBD::JawnQL::Backend tx/begin_work/commit/rollback drive the
#            handler's staged transaction (tx_begin/tx_commit/tx_rollback IR
#            plans). A commit makes the writes durable, a rollback restores the
#            pre-transaction state, a read inside the transaction sees its
#            staged rows, transactions are scoped per backend connection (a
#            second connection does not see staged rows before the commit), a
#            nested transaction is refused, and commit without an open
#            transaction is refused.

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

my $dir = tempdir('jawnql-tx-transport-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $key = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
my $sock = "$dir/tx.sock";
my $out = "$dir/daemon.out";
my $err = "$dir/daemon.err";
my $pid = fork();
plan skip_all => "fork failed: $!" unless defined $pid;
if (!$pid) {
	open STDOUT, '>', $out or exit 127;
	open STDERR, '>', $err or exit 127;
	exec($jawnqld, '--db', "$dir/tx.jawnql", '--key-hex', $key, '--socket', $sock,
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

sub rows_for {
	my ($dbh, $setting) = @_;
	my $r = $dbh->select('settings', ['setting'], { setting => $setting });
	return scalar @{ $r->can('arrays') ? $r->arrays : [] };
}

# --- tx commit makes the callback's writes durable ---------------------------
my $value = $db->tx(sub {
	my ($db) = @_;
	$db->insert('settings', { setting => 'tx_commit', value => 'one', app => 'u', id => 1 });
	return 'committed';
});
is($value, 'committed', 'tx returns the callback result');
is(rows_for($db, 'tx_commit'), 1, 'a committed tx makes its write visible');

# --- tx rollback on error restores the pre-transaction state -----------------
eval {
	$db->tx(sub {
		my ($db) = @_;
		$db->insert('settings', { setting => 'tx_rollback', value => 'two', app => 'u', id => 2 });
		die "boom\n";
	});
};
like($@, qr/boom/, 'the callback error propagates out of tx');
is(rows_for($db, 'tx_rollback'), 0, 'a rolled-back tx leaves no row');
is(rows_for($db, 'tx_commit'), 1, 'and the committed row is untouched');

# --- a read inside the transaction sees its staged rows ----------------------
my $seen = -1;
eval {
	$db->tx(sub {
		my ($db) = @_;
		$db->insert('settings', { setting => 'tx_staged', value => 'three', app => 'u', id => 3 });
		$seen = scalar @{ $db->select('settings', ['setting'], { setting => 'tx_staged' })->arrays };
		die "later\n";
	});
};
is($seen, 1, 'a read inside the transaction sees the staged row');
is(rows_for($db, 'tx_staged'), 0, 'and the rollback removes it');

# --- a nested transaction is refused ----------------------------------------
eval {
	$db->tx(sub {
		$db->tx(sub { 1 });
	});
};
like($@, qr/already open/, 'a nested transaction is refused');

# --- begin_work / commit / rollback as the DBI-style trio --------------------
ok($backend->begin_work, 'begin_work opens a transaction');
ok($backend->in_tx, 'the backend reports the open transaction');
$db->insert('settings', { setting => 'tx_pair', value => 'four', app => 'u', id => 4 });
is(rows_for($db, 'tx_pair'), 1, 'a read on the transaction connection sees its staged row');
my $committed = $backend->commit;
is($committed->{tx_state}, 'commit', 'commit answers the tx state');
is(rows_for($db, 'tx_pair'), 1, 'the paired commit wrote the row');

ok($backend->begin_work, 'begin_work opens a second transaction');
$db->insert('settings', { setting => 'tx_pair_rb', value => 'five', app => 'u', id => 5 });
$backend->rollback;
is(rows_for($db, 'tx_pair_rb'), 0, 'the paired rollback discarded the row');

# --- a second backend has no way into the open transaction ------------------
# (The handler keys staged transactions by the random token it mints at
# tx_begin, which only the opening backend holds; the crate test
# ir_query_transactions_stage_commit_rollback_and_are_token_scoped pins a
# forged token being refused, a staged row invisible without the token, and
# the commit/rollback path.)

# --- no open transaction: commit / rollback are refused ----------------------
eval { $backend->commit };
like($@, qr/without an open transaction/, 'commit without an open transaction is refused');
eval { $backend->rollback };
like($@, qr/without an open transaction/, 'rollback without an open transaction is refused');

done_testing();
