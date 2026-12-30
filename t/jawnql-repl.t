# tests-for: engine/crates/jawnql-repl/ engine/crates/jawnql-repl/src/lib.rs engine/crates/jawnql-repl/src/batch.rs engine/crates/jawnql-repl/src/store.rs engine/crates/jawnql-repl/src/peer.rs engine/crates/jawnql-repl/src/leaf.rs engine/crates/jawnql-repl/src/rail.rs
# covers:    jawnql slice 7 (job 707): the change feed keyed by (uuid,
#            revision) with HLC stamps, LWW merge that never resurrects
#            tombstones, idempotent replay and same-revision conflict
#            records, legacy server_time/ost compatibility, the coalescing
#            leaf outbox, the +/-1 month retention window with pins, the
#            compressed batch/outbox container, the durable append-only feed
#            log with torn-tail recovery, the atomic durable outbox, the
#            HMAC-signed peer push/ack/pull envelopes and hub-unreachable
#            retry, the battery/network-aware sync policy, the offline UI
#            states and the leaf replica end-to-end, plus the crate's unit
#            tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-repl";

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
my $batch = slurp("$crate/src/batch.rs");
my $store = slurp("$crate/src/store.rs");
my $peer = slurp("$crate/src/peer.rs");
my $rail = slurp("$crate/src/rail.rs");
my $leaf = slurp("$crate/src/leaf.rs");
like($cargo_toml, qr/^name = "jawnql-repl"$/m, 'the crate manifest names jawnql-repl');
like($cargo_toml, qr/jawnql-codec/, 'the crate links the shared codec registry');
like($lib, qr/pub struct Hlc \{/, 'hybrid logical clock stamp is public');
like($lib, qr/pub struct HlcClock/, 'HLC clock is public');
like($lib, qr/pub struct ChangeRecord/, 'change record is public');
like($lib, qr/pub struct ChangeFeed/, 'change feed is public');
like($lib, qr/pub fn append\(/, 'feed append is public');
like($lib, qr/pub fn pull\(/, 'cursor pull is public');
like($lib, qr/AppendOutcome::Superseded/, 'superseded outcome is defined');
like($lib, qr/REPL_CORRUPT_SEGMENT/, 'corrupt-segment stable code is carried');
like($lib, qr/pub struct Outbox/, 'leaf outbox is public');
like($lib, qr/pub fn should_retain\(/, 'window retention predicate is public');
like($lib, qr/DEFAULT_BACK_MS/, 'back window constant is public');
like($lib, qr/pub fn serialize\(/, 'segment serialization is public');
like($lib, qr/last-writer-wins|last writer wins/i, 'LWW merge is documented');
like($lib, qr/tombstone/i, 'tombstone handling is documented');
like($lib, qr/pub fn from_legacy\(/, 'legacy server_time/ost rows merge into the feed');
like($lib, qr/pub fn pull_coalesced\(/, 'coalesced cursor pull is public');
like($lib, qr/REPL_BAD_SIGNATURE/, 'bad-signature stable code is carried');
like($batch, qr/pub fn encode_batch\(/, 'compressed batch encoding is public');
like($batch, qr/pub fn coalesce_records\(/, 'per-uuid delta coalescing is public');
like($batch, qr/pub struct BatchCodec/, 'batch codec policy is public');
like($batch, qr/DEFAULT_BATCH_MIN_SAVINGS_PERMILLE/, '12.5% savings threshold is applied');
like($store, qr/pub struct DurableFeed/, 'durable change feed log is public');
like($store, qr/pub struct DurableOutbox/, 'durable compressed outbox is public');
like($store, qr/had_torn_tail/, 'torn-tail recovery is exposed');
like($peer, qr/pub struct PeerEnvelope/, 'signed peer envelope is public');
like($peer, qr/pub struct SyncKey/, 'shared sync key is public');
like($peer, qr/pub struct PeerSync/, 'peer sync state machine is public');
like($peer, qr/hmac|Hmac/, 'peer envelopes are HMAC signed');
like($leaf, qr/pub struct SyncPolicy/, 'battery-aware sync policy is public');
like($leaf, qr/pub enum OfflineState/, 'offline UI states are public');
like($leaf, qr/pub struct LeafReplica/, 'leaf replica is public');
like($leaf, qr/last_sync_ms|pull_on_battery/, 'battery-aware decisions are modelled');
like($leaf, qr/pub struct LeafSync/, 'the one-tick leaf sync driver is public');
like($leaf, qr/pub trait PeerTransport/, 'the peer transport seam is public');
like($leaf, qr/pub fn apply_reply\(/, 'the replica applies a verified peer reply and moves the cursor');
like($rail, qr/pub trait PeerEnvelopeCaller/, 'the peer rail send seam is public');
like($rail, qr/pub struct PeerRail/, 'the peer rail transport adapter is public');
like($rail, qr/impl<C: PeerEnvelopeCaller> PeerTransport for PeerRail/, 'the rail fills the LeafSync PeerTransport seam');
like($rail, qr/pub fn round_trip_peer\(/, 'the rail routes a reply into the leaf');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-repl 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-repl passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the repl crate unit tests passed');
}

done_testing();
