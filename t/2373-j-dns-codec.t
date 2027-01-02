# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-dns/Cargo.toml kernel/crates/j-dns/src/lib.rs docs/house-dns.md
# covers:    the j-dns house DNS wire codec crate (job 00001324, docs/house-dns.md):
#            no_std, no-dependency, allocation-free header, question, QNAME
#            compression (backward-only with a jump cap), and A/AAAA/PTR/SRV/
#            TXT/OPT records, with the host tests passing under cargo test -p j-dns.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
like(read_file($manifest), qr/"crates\/(?:j-dns|\*)"/, 'j-dns is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-dns/Cargo.toml");
like($crate_manifest, qr/^name = "j-dns"$/m, 'j-dns manifest names j-dns');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-dns has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-dns"\nversion = "0\.1\.0"/, 'the kernel lock records j-dns');
my $lib = read_file("$root/kernel/crates/j-dns/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(any\(test, feature = "std"\)\), no_std\)\]/, 'j-dns is no_std outside tests and the std feature');
like($lib, qr/pub const HOUSE_ZONE: &str = "house\.internal";/, 'the dedicated house zone is pinned');
like($lib, qr/pub const HEADER_LEN: usize = 12;/, 'the header is 12 bytes');
like($lib, qr/pub const MAX_LABEL_LEN: usize = 63;/, 'a label is at most 63 bytes');
like($lib, qr/pub const MAX_NAME_LEN: usize = 255;/, 'a wire name is at most 255 bytes');
like($lib, qr/pub const MAX_POINTER_JUMPS: usize = 8;/, 'the compression pointer jump cap is pinned');
like($lib, qr/pub const TYPE_OPT: u16 = 41;/, 'the OPT type is 41');
like($lib, qr/pub enum DnsError/, 'the error type is bounded');
for my $variant (qw(TooSmall Truncated BadPointer PointerLoop BadLabel NameTooLong BadLength BufferTooSmall BadEdnsVersion)) {
	like($lib, qr/^\t${variant},$/m, "DnsError has $variant");
}
like($lib, qr/pub fn parse_name\(/, 'parse_name is exported');
like($lib, qr/pub fn write_name\(/, 'write_name is exported');
like($lib, qr/pub fn parse_question\(/, 'parse_question is exported');
like($lib, qr/pub fn write_question\(/, 'write_question is exported');
like($lib, qr/pub fn parse_record/, 'parse_record is exported');
like($lib, qr/pub fn write_record\(/, 'write_record is exported');
like($lib, qr/pub fn build_query\(/, 'build_query is exported');
like($lib, qr/pub fn name_eq_ignore_case\(/, 'case-insensitive name matching is exported');
like($lib, qr/pub struct Header/, 'the header is exported');
like($lib, qr/pub enum RecordView/, 'the record view is exported');

# Security: compression pointers are backward-only and jump-capped, and no name
# is trusted past the DNS limits.
like($lib, qr/if ptr >= pos \{\s*return Err\(DnsError::BadPointer\);/, 'a forward or self pointer is refused');
like($lib, qr/if jumps > MAX_POINTER_JUMPS \{\s*return Err\(DnsError::PointerLoop\);/, 'the pointer chain is jump-capped');
unlike($lib, qr/\bstd::|\balloc::/, 'there is no std or alloc use outside tests');

my $doc = read_file("$root/docs/house-dns.md");
like($doc, qr/house\.internal/, 'the design note names the dedicated house zone');
like($doc, qr/Owner decisions/, 'the owner decisions are recorded');
like($doc, qr/no DNS at all/i, 'the no-guest-DNS decision is recorded');
like($doc, qr/non-roster client/i, 'and a non-roster client is refused');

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
	skip 'no cargo toolchain on this machine', 4 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-dns 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-dns passes') or diag($out);
	like($out, qr/test result: ok\. 22 passed; 0 failed/, 'the j-dns tests ran');
	like($out, qr/name_refuses_forward_pointer/, 'forward pointer refusal is covered');
	like($out, qr/record_opt_edns0_and_refusals/, 'and the EDNS0 refusals');
}

done_testing();
