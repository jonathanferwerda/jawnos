# tests-for: engine/crates/jawnql-page/ engine/crates/jawnql-page/src/lib.rs
# covers:    the jawnql fixed-block page format (docs/jawnql-format.md 3.2,
#            3.3, 4.1): 8 KiB frame header, 32-byte payload header, page-type
#            registry, page AAD prefix and field order, cell pointer array and
#            overflow pointers, and the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-page";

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
like($cargo_toml, qr/^name = "jawnql-page"$/m, 'the crate manifest names jawnql-page');
like($lib, qr/pub const DEFAULT_PAGE_SIZE: usize = 8192;/, 'default page size is 8 KiB');
like($lib, qr/pub const MIN_PAGE_SIZE: usize = 4096;/, 'minimum page size is 4 KiB');
like($lib, qr/pub const PAYLOAD_HEADER_LEN: usize = 32;/, 'payload header is 32 bytes');
like($lib, qr/pub const FRAME_HEADER_LEN: usize = 16;/, 'frame header is 16 bytes');
like($lib, qr/b"jawnql-page-v1"/, 'page AAD uses the spec domain prefix');
like($lib, qr/pub enum PageType \{/, 'page type registry is defined');
like($lib, qr/BtreeLeaf = 2,/, 'btree_leaf has registry id 2');
like($lib, qr/pub fn page_aad\(/, 'page_aad builder is public');
like($lib, qr/pub fn encode_frame\(/, 'frame encoder is public');
like($lib, qr/pub fn decode_payload\(/, 'payload decoder is public');
like($lib, qr/pub struct OverflowPointer/, 'overflow pointer is defined');
like($lib, qr/pub fn check_type_match\(/, 'page swap/type check is defined');
like($lib, qr/"PAGE_CORRUPT"/, 'stable PAGE_CORRUPT code is carried');
like($lib, qr/"PAGE_SWAP"/, 'stable PAGE_SWAP code is carried');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-page 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-page passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the page crate unit tests passed');
}

done_testing();
