# tests-for: engine/crates/jawnql-wal/
# covers:    jawnql slice 2 (job 777, parent 702): the pure WAL-side group-commit
#            sequencer (batches by record count/bytes, one caller sync hook per
#            batch, metrics) and the idle/lazy checkpoint policy (due(now,state),
#            next wakeup, wakeup and idle-vs-lazy checkpoint accounting).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root  = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawnql-wal";
my $lib   = "$crate/src/lib.rs";
my $src   = "$crate/src/group_commit.rs";
my $test  = "$crate/tests/group_commit.rs";
my $cargo_toml = "$crate/Cargo.toml";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

for my $file ($lib, $src, $test, $cargo_toml) {
	ok(-f $file, 'exists: ' . ($file =~ s{^\Q$root/\E}{}r));
}

my $manifest = slurp($cargo_toml);
my $lib_text = slurp($lib);
my $source = slurp($src);

like($manifest, qr/^name = "jawnql-wal"$/m, 'crate name');
like($manifest, qr/\[dependencies\]\s*\n\s*jawnql-types = \{ path = "\.\.\/jawnql-types" \}\s*$/s,
	'no new dependencies beyond jawnql-types (no Cargo.lock change)');
unlike($manifest, qr/\bjawnql-(?:storage|txn|crypto|codec|page)\b/, 'no storage/txn/crypto dependency');

like($lib_text, qr/pub mod group_commit;/, 'lib exposes the group_commit module');
like($lib_text, qr/GroupCommitSequencer/, 'lib re-exports GroupCommitSequencer');
like($lib_text, qr/CheckpointTracker/, 'lib re-exports CheckpointTracker');

for my $sym (qw(GroupCommitBatch GroupCommitMetrics GroupCommitSequencer CheckpointPolicy CheckpointState CheckpointReason CheckpointMetrics CheckpointTracker)) {
	like($source, qr/pub (?:struct|enum) \Q$sym\E\b/, "group_commit defines $sym");
}

like($source, qr/pub fn enqueue\b/, 'sequencer queues record sizes');
like($source, qr/pub fn enqueue_many\b/, 'sequencer queues many record sizes');
like($source, qr/pub fn next_batch\b/, 'sequencer plans the next batch');
like($source, qr/pub fn flush_batch\b/, 'sequencer flushes one batch through the sync hook');
like($source, qr/pub fn flush_all\b/, 'sequencer can drain all batches');
like($source, qr/policy\.batch_len\(/, 'batching uses GroupCommitPolicy::batch_len');
like($source, qr/fsyncs: u64/, 'metrics count fsyncs');
like($source, qr/avg_batch_records/, 'metrics expose average batch records');
like($source, qr/avg_batch_bytes/, 'metrics expose average batch bytes');
like($source, qr/fn due\(/, 'checkpoint policy has a due(now, state) decision');
like($source, qr/fn next_wakeup_ms\(/, 'checkpoint policy reports the next wakeup');
like($source, qr/fn wake\(/, 'checkpoint tracker counts wakeups');
like($source, qr/idle_checkpoints/, 'metrics distinguish idle checkpoints');
like($source, qr/lazy_checkpoints/, 'metrics distinguish lazy checkpoints');
like($source, qr/CheckpointReason::DirtyBytes/, 'lazy dirty-byte threshold');
like($source, qr/CheckpointReason::DirtyPages/, 'lazy dirty-page threshold');
like($source, qr/CheckpointReason::WalBytes/, 'lazy WAL-byte threshold');

like(slurp($test), qr/one fsync per batch|fsyncs/, 'integration test asserts one fsync per batch');
like(slurp($test), qr/CheckpointReason::Idle/, 'integration test covers the idle checkpoint');
like(slurp($test), qr/CheckpointReason::WalBytes|DirtyPages|DirtyBytes/, 'integration test covers lazy checkpoints');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 1 unless length $cargo;
	my $manifest_path = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest_path' -p jawnql-wal 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-wal passes') or diag($out);
}

done_testing;
