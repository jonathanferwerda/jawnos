# tests-for: engine/crates/jawnql-crypto/ engine/crates/jawnql-crypto/src/lib.rs engine/crates/jawnql-crypto/Cargo.toml
# covers:    the jawnql cryptography crate (key/nonce/tag sizes, AEAD
#            seal/open, page and superblock AAD construction, DEK wrap),
#            and the crate's unit tests. Like the web/video/audio engine
#            wrappers (t/2105, t/510, t/332), the cargo tests run here so
#            they gate every landing that touches this crate;
#            t/jawnql-workspace.t pins that every jawnql member has such
#            a wrapper.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-crypto";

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
like($cargo_toml, qr/^name = "jawnql-crypto"$/m, 'the crate manifest names jawnql-crypto');
like($cargo_toml, qr/jawnql-types = \{ path = "\.\.\/jawnql-types" \}/, 'crypto depends on jawnql-types');
like($lib, qr/pub const KEY_LEN: usize = 32;/, 'key length is 32 bytes');
like($lib, qr/pub const NONCE_LEN: usize = 12;/, 'nonce length is 12 bytes');
like($lib, qr/pub const TAG_LEN: usize = 16;/, 'tag length is 16 bytes');
like($lib, qr/pub fn seal\(/, 'AEAD seal is public');
like($lib, qr/pub fn open\(/, 'AEAD open is public');
like($lib, qr/pub fn page_aad\(/, 'page AAD construction is public');
like($lib, qr/pub fn dek_wrap_aad\(/, 'DEK wrap AAD construction is public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-crypto 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-crypto passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the crypto crate unit tests passed');
}

done_testing();
