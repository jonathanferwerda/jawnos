# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-grant/Cargo.toml kernel/crates/j-grant/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 3b: the host-testable device-capability grant table
#            (MMIO/DMA windows, IRQ, clock, power grants; overlap and duplicate
#            refusal, service revocation, full-table refusal, deterministic walk).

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
like(read_file($manifest), qr/"crates\/(?:j-grant|\*)"/, 'j-grant is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-grant/Cargo.toml");
like($crate_manifest, qr/^name = "j-grant"$/m, 'j-grant manifest names j-grant');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-grant has no dependencies');
my $lib = read_file("$root/kernel/crates/j-grant/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-grant is no_std outside tests');
like($lib, qr/pub const MAX_GRANTS: usize = 64;/, 'the grant table is bounded');
like($lib, qr/pub enum GrantKind/, 'the grant kinds are exported');
like($lib, qr/Mmio \{ base: u64, len: u64 \}/, 'including MMIO windows');
like($lib, qr/Dma \{ base: u64, len: u64 \}/, 'and DMA windows');
like($lib, qr/Irq\(u16\)/, 'plus IRQ numbers');
like($lib, qr/pub fn grant\(/, 'grant is exported');
like($lib, qr/pub fn revoke\(/, 'revoke is exported');
like($lib, qr/pub fn revoke_service\(/, 'revoke_service is exported');
like($lib, qr/pub fn permit\(/, 'permit is exported');
like($lib, qr/fn overlapping_windows_refused/, 'the overlap test is present');
like($lib, qr/fn revoke_service_frees_everything/, 'and the service revocation test');
like(read_file("$root/docs/j-kernel.md"), qr/Parallel slice.*Device-capability grant.*built/s,
	'the roadmap records the parallel grant slice built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-grant 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-grant passes') or diag($out);
	like($out, qr/test result: ok\. 7 passed; 0 failed/, 'the j-grant tests ran');
	like($out, qr/overlapping_windows_refused/, 'overlap refusal is covered');
	like($out, qr/full_table_refused_then_freed/, 'and the full-table refusal');
}

done_testing();
