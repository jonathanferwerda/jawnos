#!/usr/bin/env perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-acpi/Cargo.toml kernel/crates/j-acpi/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 8a: the host-testable, no_std, allocation-free
#            ACPI helpers in j-acpi (RSDP find/checksum for revision 0 RSDT and
#            revision 2 XSDT, RSDT/XSDT entry walk into a bounded list, MADT
#            local/IO APIC + ISO parse with bounded lists and an error enum,
#            and malformed-table refusals without panicking).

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
like(read_file($manifest), qr/"crates\/(?:j-acpi|\*)"/, 'j-acpi is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-acpi/Cargo.toml");
like($crate_manifest, qr/^name = "j-acpi"$/m, 'j-acpi manifest names j-acpi');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-acpi has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-acpi"\nversion = "0\.1\.0"/, 'the kernel lock records j-acpi');
my $lib = read_file("$root/kernel/crates/j-acpi/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-acpi is no_std outside tests');
like($lib, qr/pub const RSDP_SIG: \[u8; 8\] = \*b"RSDP    ";/, 'the RSDP signature is defined');
like($lib, qr/pub const RSDT_SIG: \[u8; 4\] = \*b"RSDT";/, 'the RSDT signature is defined');
like($lib, qr/pub const XSDT_SIG: \[u8; 4\] = \*b"XSDT";/, 'the XSDT signature is defined');
like($lib, qr/pub const MADT_SIG: \[u8; 4\] = \*b"APIC";/, 'the MADT signature is defined');
like($lib, qr/pub const MAX_TABLES: usize = 32;/, 'the SDT entry list is bounded');
like($lib, qr/pub const MAX_LOCAL_APICS: usize = 64;/, 'the local APIC list is bounded');
like($lib, qr/pub const MAX_IO_APICS: usize = 16;/, 'the I/O APIC list is bounded');
like($lib, qr/pub const MAX_ISOS: usize = 32;/, 'the ISO list is bounded');
like($lib, qr/pub enum AcpiError/, 'the error type is bounded');
for my $variant (qw(BadChecksum BadSignature TooSmall Truncated BadLength TooManyEntries NotFound UnsupportedRevision)) {
	like($lib, qr/^\t${variant},$/m, "AcpiError has $variant");
}
like($lib, qr/pub struct Rsdp \{/, 'the RSDP record exists');
like($lib, qr/pub fn find_rsdp\(/, 'find_rsdp is exported');
like($lib, qr/pub fn has_xsdt\(&self\)/, 'the XSDT accessor exists');
like($lib, qr/pub fn root_table\(&self\)/, 'the root-table accessor exists');
like($lib, qr/pub struct SdtEntry \{/, 'SDT entries exist');
like($lib, qr/pub struct SdtList \{/, 'the SDT list is bounded');
like($lib, qr/pub fn parse_sdt_table\(/, 'parse_sdt_table is exported');
like($lib, qr/pub fn read_sdt_header\(/, 'read_sdt_header is exported');
like($lib, qr/pub struct LocalApic \{/, 'local APIC entries exist');
like($lib, qr/pub fn enabled\(&self\)/, 'the enabled flag accessor exists');
like($lib, qr/pub fn online_capable\(&self\)/, 'the online-capable flag accessor exists');
like($lib, qr/pub struct IoApic \{/, 'I/O APIC entries exist');
like($lib, qr/pub struct Iso \{/, 'interrupt source override entries exist');
like($lib, qr/pub struct Madt \{/, 'the MADT record exists');
like($lib, qr/pub fn parse_madt\(/, 'parse_madt is exported');
like($lib, qr/pub fn local_apics\(&self\)/, 'the local APIC slice accessor exists');
like($lib, qr/pub fn io_apics\(&self\)/, 'the I/O APIC slice accessor exists');
like($lib, qr/pub fn isos\(&self\)/, 'the ISO slice accessor exists');
my ($prod) = split(/^#\[cfg\(test\)\]/m, $lib, 2);
unlike($prod, qr/\b(?:Vec|Box|String|alloc::)/, 'the parser itself never allocates (tests may use Vec)');
like($lib, qr/fn find_rsdp_v0_and_v2_by_signature_and_checksum/, 'the RSDP v0/v2 test is present');
like($lib, qr/fn bad_rsdp_checksum_signature_and_size_are_refused/, 'and the bad RSDP refusal test');
like($lib, qr/fn rsdt_and_xsdt_walk_into_bounded_entries/, 'and the RSDT/XSDT walk test');
like($lib, qr/fn sdt_walk_refuses_malformed_tables/, 'and the malformed SDT refusal test');
like($lib, qr/fn sdt_entry_header_reads_signature_length_and_checksum/, 'and the entry header test');
like($lib, qr/fn madt_bsp_and_one_ap_returns_both_apic_ids_and_flags/, 'and the MADT BSP+AP test');
like($lib, qr/fn madt_unknown_entry_types_are_skipped_by_length/, 'and the unknown-entry skip test');
like($lib, qr/fn malformed_madt_tables_are_refused_without_panic/, 'and the malformed MADT refusal test');
like($lib, qr/fn madt_local_apic_list_is_bounded/, 'and the bounded local APIC list test');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*ACPI RSDP\/RSDT\/MADT parser \(8a\)/s, 'the roadmap carries the 8a slice');
like($doc, qr/Parallel slice.*ACPI RSDP\/RSDT\/MADT parser \(8a\).*built/s, 'the roadmap records the 8a parser built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-acpi 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-acpi passes') or diag($out);
	like($out, qr/test result: ok\. 17 passed; 0 failed/, 'the j-acpi tests ran (9 MADT/RSDP + 5 hardware + 3 port I/O)');
	like($out, qr/find_rsdp_v0_and_v2_by_signature_and_checksum/, 'the RSDP find test is covered');
	like($out, qr/madt_bsp_and_one_ap_returns_both_apic_ids_and_flags/, 'and the MADT BSP+AP parse');
}

done_testing();
