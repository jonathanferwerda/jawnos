#!/usr/bin/perl
# tests-for: engine/crates/jawnql-repl/ engine/crates/jawnql-repl/src/lib.rs engine/crates/jawnql-repl/src/peer.rs engine/crates/jawnql-repl/src/leaf.rs engine/crates/jawnql-repl/src/batch.rs engine/crates/jawnql-repl/src/store.rs lib/JawnOS/Domain/Sync.pm docs/jawnql.md t/jawnql-slice7-rail.t
# covers:    the landed slice 7 remainder integration contract: the HMAC-signed
#            JQPEER1 PeerEnvelope push/ack/pull rail and the LeafSync one-tick
#            driver in jawnql-repl (run with cargo test -p jawnql-repl in a
#            per-worktree CARGO_TARGET_DIR), the OfflineState vocabulary
#            (synced/offline/pending/conflict) derived by
#            lib/JawnOS/Domain/Sync.pm sync_offline_state, and the slice 6/7
#            remainder notes in docs/jawnql.md.

use strict;
use warnings;
use utf8;
no warnings 'once';

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawnql-repl";

# 1. jawnql-repl: the signed peer rail (JQPEER1) and the leaf one-tick driver.
my $peer = read_file("$crate/src/peer.rs");
my $leaf = read_file("$crate/src/leaf.rs");
my $lib  = read_file("$crate/src/lib.rs");

like( $peer, qr/pub const PEER_MAGIC: &\[u8; 8\] = b"JQPEER1\\0";/, 'JQPEER1 peer envelope magic' );
like( $peer, qr/pub struct PeerEnvelope \{/, 'PeerEnvelope is public' );
like( $peer, qr/pub fn push\(/, 'Push envelope builder is public' );
like( $peer, qr/pub fn push_ack\(/, 'PushAck envelope builder is public' );
like( $peer, qr/pub fn pull\(/, 'Pull envelope builder is public' );
like( $peer, qr/pub fn pull_response\(/, 'PullResponse envelope builder is public' );
like( $peer, qr/pub fn encode\(/, 'signed envelope encoding is public' );
like( $peer, qr/pub fn decode\(/, 'envelope verification/decoding is public' );
like( $peer, qr/Hmac|hmac/, 'envelopes are HMAC-SHA256 signed' );
like( $peer, qr/pub struct PeerSync \{/, 'PeerSync state machine is public' );
like( $peer, qr/pub fn build_push\(/, 'PeerSync builds the Push envelope' );
like( $peer, qr/pub fn build_pull\(/, 'PeerSync builds the Pull envelope' );
like( $peer, qr/pub fn respond_pull\(/, 'hub Pull answers are built' );
like( $peer, qr/pub fn handle_push_ack\(/, 'PushAck drains the outbox push' );
like( $peer, qr/pub fn apply_pull_response\(/, 'PullResponse applies to the leaf feed' );
like( $peer, qr/pub struct PeerSyncHandler \{/, 'PeerSyncHandler rail adapter is public' );
like( $peer, qr/pub fn handle_request\(/, 'rail requests are handled byte-in/byte-out' );
like( $peer, qr/pub fn handle_peer_reply\(/, 'rail replies are routed to the leaf side' );

like( $leaf, qr/pub enum OfflineState \{/, 'OfflineState is public' );
like( $leaf, qr/OfflineState::Synced => "synced"/, 'the OfflineState vocabulary code synced' );
like( $leaf, qr/OfflineState::Offline \{ \.\. \} => "offline"/, 'the OfflineState vocabulary code offline' );
like( $leaf, qr/OfflineState::Pending \{ \.\. \} => "pending"/, 'the OfflineState vocabulary code pending' );
like( $leaf, qr/OfflineState::Conflict \{ \.\. \} => "conflict"/, 'the OfflineState vocabulary code conflict' );
like( $leaf, qr/pub fn offline_state\(/, 'the OfflineState derivation is public' );
like( $leaf, qr/pub fn apply_reply\(/, 'LeafReplica applies a verified peer reply' );
like( $leaf, qr/pub const REPL_OFFLINE/, 'the transport-failure code is public' );
like( $leaf, qr/pub trait PeerTransport \{/, 'the PeerTransport send seam is public' );
like( $leaf, qr/pub struct LeafSync \{/, 'the LeafSync one-tick driver is public' );
like( $leaf, qr/pub fn tick\b/, 'LeafSync::tick drives push/pull per tick' );

like( $lib, qr/pub mod peer;/, 'lib exposes the peer module' );
like( $lib, qr/pub mod leaf;/, 'lib exposes the leaf module' );
like( $lib, qr/pub mod store;/, 'lib exposes the durable store module' );

# 2. The Perl sync rail speaks the same OfflineState vocabulary through
#    sync_offline_state: conflicts win over offline over pending over synced.
require JawnOS::Domain::Sync;
ok( defined &subs::sync_offline_state, 'Domain::Sync defines sync_offline_state' );

{
	package FakeRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class; }
	sub hashes { return $_[0]->{'rows'}; }
}

my $now = 1798645413883;
my @machines;
my $saved_hub = '';
my %braked;
my $conflicts = 0;

sub state_for {
	my ($opts) = @_;
	local *subs::signatorial_designer = sub { 'self' };
	local *subs::device_identity_shunned = sub { 0 };
	local *subs::rightNow = sub { $now };
	local *subs::setting_grabber = sub { $saved_hub };
	local *subs::db_select = sub { FakeRows->new(\@machines) };
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		if ( defined $sql && $sql =~ /from sync_log\s+where scope = \?/i ) {
			return FakeRows->new([ { c => $conflicts } ]);
		}
		if ( defined $sql && $sql =~ /from cache\s+where context = \? and uuid = \?/i ) {
			my $peer = $args[1];
			return FakeRows->new([ $braked{$peer} ? { server_time => $now + 60000 } : () ]);
		}
		return FakeRows->new([]);
	};
	return subs::sync_offline_state($opts);
}

@machines = ( { signatorial => 'hub1', connection => 'active' } );
$saved_hub = 'hub1';
my $st = state_for();
is( $st->{'code'}, 'synced', 'a live saved hub with nothing waiting is synced' );

@machines = ( { signatorial => 'hub1', connection => 'inactive' } );
$st = state_for();
is( $st->{'code'}, 'offline', 'an inactive saved hub is offline' );

@machines = ( { signatorial => 'hub1', connection => 'active' }, { signatorial => 'phone', connection => 'active' } );
$saved_hub = 'hub1';
%braked = ( phone => 1 );
$st = state_for();
is( $st->{'code'}, 'pending', 'a backed-off active peer is pending' );

$conflicts = 2;
$st = state_for();
is( $st->{'code'}, 'conflict', 'recorded conflicts win over pending/offline' );
conflicts_reset();
sub conflicts_reset { $conflicts = 0; %braked = (); }

my $sync = read_file('lib/JawnOS/Domain/Sync.pm');
like( $sync, qr/sub sync_offline_state\b/, 'Sync.pm defines the state derivation' );
like( $sync, qr/\$code = 'synced'/, 'Sync.pm carries the synced vocabulary code' );
like( $sync, qr/\$code = 'offline'/, 'Sync.pm carries the offline vocabulary code' );
like( $sync, qr/\$code = 'pending'/, 'Sync.pm carries the pending vocabulary code' );
like( $sync, qr/\$code = 'conflict'/, 'Sync.pm carries the conflict vocabulary code' );
like( $sync, qr/sub sync_offline_state_html\b/, 'Sync.pm renders the panel badge' );
like( $sync, qr/sub sync_jawnql_peer_envelope_send\b/, 'Sync.pm defines the outbound peer envelope sender' );
like( $sync, qr{/manager/jawnql/peer_envelope}, 'the sender posts to the signed-peer route' );

# 3. The slice 6/7 remainder notes stay current in docs/jawnql.md.
my $doc = read_file('docs/jawnql.md');
like( $doc, qr/PeerSyncHandler/, 'docs carry the PeerSyncHandler rail adapter note' );
like( $doc, qr/JQPEER1/, 'docs carry the JQPEER1 envelope note' );
like( $doc, qr/LeafSync::tick/, 'docs carry the LeafSync one-tick driver note' );
like( $doc, qr/OfflineState/, 'docs carry the OfflineState contract' );
like( $doc, qr/sync_offline_state/, 'docs carry the Perl OfflineState state derivation' );
like( $doc, qr/00000852/, 'docs record the durable segment storage landing' );
like( $doc, qr/put_segment|segment API/, 'docs name the storage segment API' );
like( $doc, qr/00000853/, 'docs record the OfflineState WebUI badge landing' );
like( $doc, qr/00000854/, 'docs record this rail integration pin' );
like( $doc, qr/sync_jawnql_peer_envelope_send/, 'docs record the outbound leaf peer envelope sender' );

# 4. Run the crate tests in a per-worktree target dir so the pin exercises the
#    real PeerEnvelope/LeafSync code without sharing a stale build cache.
my $cargo = $ENV{'CARGO'} || '';
if ( !length $cargo ) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ( $ENV{'PATH'} || '' );
	$cargo = $on_path ? 'cargo'
		: ( -x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '' );
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = "$root/engine/target/slice7-rail";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-repl 2>&1`;
	is( $? >> 8, 0, 'cargo test --offline -p jawnql-repl passes in the per-worktree target dir' ) or diag($out);
	like( $out, qr/test result: ok\. \d+ passed/, 'the repl crate tests passed (PeerEnvelope rail + LeafSync driver)' );
}

done_testing();
