# tests-for: engine/crates/jawnql-service engine/crates/jawnql-service/src/lib.rs
# covers:    jawnql slice 6 part 1 (job 768, child of 706): length-prefixed
#            binary framing with incremental decoding, per-process session
#            tokens stored as hashes only, the ServiceHandler embedded-mode
#            seam, error frames for auth/handler refusals, and the status
#            metrics surface, plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-service";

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
like($cargo_toml, qr/^name = "jawnql-service"$/m, 'the crate manifest names jawnql-service');
like($lib, qr/pub enum Opcode/, 'wire opcodes are defined');
like($lib, qr/pub struct Frame \{/, 'frame type is public');
like($lib, qr/MAX_PAYLOAD/, 'payload cap is defined');
like($lib, qr/SVC_FRAME_TOO_LARGE/, 'oversize stable code is carried');
like($lib, qr/SVC_UNAUTHORIZED/, 'unauthorized stable code is carried');
like($lib, qr/SVC_UNKNOWN_OPCODE/, 'unknown-opcode stable code is carried');
like($lib, qr/pub struct FrameDecoder/, 'incremental decoder is public');
like($lib, qr/pub struct SessionRegistry/, 'session registry is public');
like($lib, qr/token_hash/, 'tokens are stored as hashes');
like($lib, qr/pub trait ServiceHandler/, 'embedded-mode handler seam is public');
like($lib, qr/pub struct StatusMetrics/, 'status metrics surface is public');
like($lib, qr/pub fn handle\(/, 'request handling is public');
like($lib, qr/never leaves the key holder|never the database DEK/, 'key isolation is documented');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-service 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-service passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the service crate unit tests passed');
}

done_testing();
