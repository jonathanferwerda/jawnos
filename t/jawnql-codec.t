# tests-for: engine/crates/jawnql-codec/ engine/crates/jawnql-codec/src/lib.rs engine/crates/jawnql-codec/src/jdoc.rs engine/crates/jawnql-codec/src/jdoc_ops.rs engine/crates/jawnql-codec/Cargo.toml
# covers:    the jawnql value compression / JDoc codec crate (codec ids and
#            threshold selection in lib.rs, the JDoc v1 encode/decode and
#            JSON1 helpers in jdoc.rs / jdoc_ops.rs), and the crate's unit
#            tests. Like the web/video/audio engine wrappers (t/2105,
#            t/510, t/332), the cargo tests run here so they gate every
#            landing that touches this crate; t/jawnql-workspace.t pins
#            that every jawnql member has such a wrapper.
#            (t/jawnql-jdoc.t additionally pins the JDoc API surface in
#            Perl terms; it does not run cargo.)

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-codec";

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
like($cargo_toml, qr/^name = "jawnql-codec"$/m, 'the crate manifest names jawnql-codec');
like($cargo_toml, qr/jawnql-types = \{ path = "\.\.\/jawnql-types" \}/, 'codec depends on jawnql-types');
like($lib, qr/pub const CODEC_NONE: u8 = 0;/, 'codec id 0 is none');
like($lib, qr/pub const CODEC_LZ4: u8 = 1;/, 'codec id 1 is lz4');
like($lib, qr/pub const CODEC_ZSTD: u8 = 2;/, 'codec id 2 is zstd');
like($lib, qr/pub fn meets_threshold\(/, 'compression threshold decision is public');
like($lib, qr/pub fn compress_with\(/, 'parameterised compression is public');
like($lib, qr/pub fn decompress_with\(/, 'parameterised decompression is public');
like($lib, qr/pub mod jdoc;/, 'the JDoc module is public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-codec 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-codec passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the codec crate unit tests passed');
}

done_testing();
