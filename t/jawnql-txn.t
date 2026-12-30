# tests-for: engine/crates/jawnql-txn/ engine/crates/jawnql-txn/src/lib.rs engine/crates/jawnql-txn/src/durable.rs engine/crates/jawnql-txn/Cargo.toml engine/crates/jawnql-txn/tests/mvcc_group_commit.rs engine/crates/jawnql-txn/tests/durable_metrics_wakeup.rs engine/crates/jawnql-txn/tests/process_kill_recovery.rs
# covers:    jawnql slice 2 (job 702, docs/jawnql.md decisions 9 and 17):
#            part 1 in-memory MVCC snapshot reads, first-committer-wins write
#            conflicts, the serializable read-set validation option, tombstone
#            deletes, and group commit (one fsync per batch, sequential total
#            order); plus the WAL/storage-backed DurableTxnStore over
#            jawnql-storage (one page per batch, recovery on open, lazy/idle
#            checkpoint, commit_with_retry, torn-WAL and oversize handling),
#            the crate's unit tests, and tests/ integration coverage for MVCC
#            ordering, durable fsync/idle-wakeup metrics, and multi-process
#            SIGKILL crash/recovery generations.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-txn";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-txn"$/m, 'the crate manifest names jawnql-txn');
like($lib, qr/pub struct MvccStore/, 'MVCC version store is public');
like($lib, qr/pub enum Isolation \{/, 'isolation choices are defined');
like($lib, qr/Snapshot,/, 'snapshot isolation is defined');
like($lib, qr/Serializable,/, 'serializable option is defined');
like($lib, qr/pub fn visible_at\(/, 'snapshot visibility read is public');
like($lib, qr/TXN_WRITE_CONFLICT/, 'write-conflict stable code is carried');
like($lib, qr/TXN_SERIALIZATION_FAILURE/, 'serialization-failure stable code is carried');
like($lib, qr/pub struct GroupCommitter/, 'group committer is public');
like($lib, qr/pub fn flush</, 'group flush is public');
like($lib, qr/pub struct CommitMetrics/, 'commit metrics are public');
like($lib, qr/first-committer-wins/i, 'first-committer-wins policy is documented');
like($lib, qr/one fsync.*per batch|exactly once/i, 'one fsync per batch policy is documented');

my $durable = slurp("$crate/src/durable.rs");
like($durable, qr/pub struct DurableTxnStore/, 'the durable WAL-backed store is public');
like($durable, qr/pub fn open_or_create\(/, 'durable open/create recovers committed pages');
like($durable, qr/pub fn commit_txn\(/, 'durable single-transaction commit is public');
like($durable, qr/pub fn commit_with_retry/, 'the conflict retry API is public');
like($durable, qr/pub fn maybe_checkpoint\(/, 'the idle checkpoint trigger is public');
like($durable, qr/pub fn queue_commit\(/, 'queued group-commit submission is public');
like($durable, qr/pub fn flush\(/, 'durable group flush is public');
like($durable, qr/pub struct DurableMetrics/, 'durable fsync/batch/checkpoint metrics are public');
like($durable, qr/pub struct DurableOptions/, 'durable batch/checkpoint options are public');
like($durable, qr/TXN_BATCH_TOO_LARGE/, 'oversize batch has a stable code');
like($durable, qr/fn torn_wal_tail_keeps_only_completed_batches/, 'torn WAL recovery is pinned by a test');
like($durable, qr/one WAL append and one `fdatasync`|one `fdatasync` per batch/i,
	'one encrypted WAL append and one fsync per batch is documented');
like(slurp("$crate/Cargo.toml"), qr/^jawnql-storage = \{ path = "\.\.\/jawnql-storage" \}$/m,
	'jawnql-txn depends on the encrypted storage layer');
like(slurp("$crate/Cargo.toml"), qr/^jawnql-page = \{ path = "\.\.\/jawnql-page" \}$/m,
	'jawnql-txn depends on the page frame layer');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-txn 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-txn passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the txn crate unit tests passed');
}

done_testing();
