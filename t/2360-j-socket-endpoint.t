#!/usr/bin/perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-socket/Cargo.toml kernel/crates/j-socket/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 4b: the host-testable capability-gated socket endpoint
#            table (bound endpoints behind attenuated capability token + ops masks,
#            bounded receive ring with counted drops, send frame builder, close
#            revocation, cross-endpoint isolation and table/port/token refusals).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
like(read_file($manifest), qr/"crates\/(?:j-socket|\*)"/, 'j-socket is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-socket/Cargo.toml");
like($crate_manifest, qr/^name = "j-socket"$/m, 'j-socket manifest names j-socket');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-socket has no dependencies');
my $lib = read_file("$root/kernel/crates/j-socket/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-socket is no_std outside tests');
like($lib, qr/pub const MAX_ENDPOINTS: usize = 16;/, 'the endpoint table is bounded');
like($lib, qr/pub const MAX_DATAGRAMS: usize = 4;/, 'each receive ring is bounded');
like($lib, qr/pub const MAX_PAYLOAD: usize = 256;/, 'the payload is bounded');
like($lib, qr/pub const OP_SEND: u32 = 0x1;/, 'the operation mask names send');
like($lib, qr/pub const OP_RECV: u32 = 0x2;/, 'recv');
like($lib, qr/pub const OP_CLOSE: u32 = 0x4;/, 'and close');
like($lib, qr/pub enum SocketError/, 'a bounded error enum is exported');
like($lib, qr/pub enum Proto/, 'the protocols are exported');
like($lib, qr/pub struct Cap/, 'the attenuated endpoint capability is exported');
like($lib, qr/pub struct SocketTable/, 'the endpoint table is exported');
like($lib, qr/pub fn bind\(/, 'bind is exported');
like($lib, qr/pub fn deliver\(/, 'deliver is exported');
like($lib, qr/pub fn recv\(/, 'recv is exported');
like($lib, qr/pub fn send\(/, 'send is exported');
like($lib, qr/pub fn close\(/, 'close is exported');
like($lib, qr/pub fn dropped\(/, 'the dropped-datagram counter is exported');
like($lib, qr/fn bind_deliver_recv_send_round_trip/, 'a crate test pins the round trip');
like($lib, qr/fn cross_endpoint_capability_isolation_is_enforced/, 'a crate test pins cross-endpoint isolation');
like($lib, qr/fn capability_operation_mask_is_enforced/, 'a crate test pins the operation mask');
like($lib, qr/fn overflow_is_counted_and_reported/, 'a crate test pins the counted overflow drop');
like($lib, qr/fn close_revokes_endpoint_and_refuses_later_calls/, 'a crate test pins close revocation');
like($lib, qr/fn table_full_port_in_use_and_duplicate_token_are_refused/, 'a crate test pins table/port/token refusals');
like($lib, qr/fn buffer_too_small_and_payload_too_large_are_refused/, 'a crate test pins buffer and payload bounds');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Capability-gated socket endpoint table \(4b\)/, 'the 4b section heading is present');
like($doc, qr/4b.*built 2027-01-01/s, '4b is recorded built');

sub find_exe {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{'HOME'}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-socket 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-socket passes') or diag($out);
	like($out, qr/test result: ok\. 7 passed; 0 failed/, 'the seven j-socket tests passed');
	like($out, qr/bind_deliver_recv_send_round_trip/, 'the round-trip test ran');
	like($out, qr/cross_endpoint_capability_isolation_is_enforced/, 'the isolation test ran');
	like($out, qr/overflow_is_counted_and_reported/, 'the overflow test ran');
	like($out, qr/close_revokes_endpoint_and_refuses_later_calls/, 'the close test ran');
}

done_testing();
