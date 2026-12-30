# tests-for: engine/crates/jawnql-wal/ engine/crates/jawnql-wal/src/lib.rs
# covers:    the jawnql redo WAL format (docs/jawnql-format.md 8.1-8.3):
#            record frame header and AAD, record types, canonical TLV payloads,
#            torn-tail scan, committed-transaction recovery planning, group
#            commit batching and the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-wal";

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
like($cargo_toml, qr/^name = "jawnql-wal"$/m, 'the crate manifest names jawnql-wal');
like($lib, qr/pub const WAL_MAGIC: &\[u8; 8\] = b"JAWNQLWL";/, 'WAL boot magic matches the spec');
like($lib, qr/pub const RECORD_HEADER_LEN: usize = 24;/, 'record header is 24 bytes');
like($lib, qr/b"jawnql-wal-v1"/, 'WAL AAD uses the spec domain prefix');
like($lib, qr/pub enum RecordType \{/, 'record type registry is defined');
like($lib, qr/Commit = 4,/, 'commit has record type id 4');
like($lib, qr/pub fn wal_aad\(/, 'WAL AAD builder is public');
like($lib, qr/pub fn encode_frame\(/, 'record frame encoder is public');
like($lib, qr/pub fn decode_frame\(/, 'record frame decoder is public');
like($lib, qr/pub fn scan_frames\(/, 'torn-tail scanner is public');
like($lib, qr/pub fn decode_payload\(/, 'TLV payload decoder is public');
like($lib, qr/pub fn plan_recovery\(/, 'recovery planner is public');
like($lib, qr/pub struct GroupCommitPolicy/, 'group commit policy is defined');
like($lib, qr/"WAL_CORRUPT"/, 'stable WAL_CORRUPT code is carried');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-wal 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-wal passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the WAL crate unit tests passed');
}

done_testing();
