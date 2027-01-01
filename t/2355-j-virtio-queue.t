# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-virtio/Cargo.toml kernel/crates/j-virtio/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 3c: the host-testable virtio split virtqueue
#            (layout, descriptor chains, publish, used reclaim, full/ring
#            refusal, loop detection).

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
like(read_file($manifest), qr/"crates\/(?:j-virtio|\*)"/, 'j-virtio is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-virtio/Cargo.toml");
like($crate_manifest, qr/^name = "j-virtio"$/m, 'j-virtio manifest names j-virtio');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-virtio has no dependencies');
my $lib = read_file("$root/kernel/crates/j-virtio/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-virtio is no_std outside tests');
like($lib, qr/pub const DESC_SIZE: usize = 16;/, 'descriptors are 16 bytes');
like($lib, qr/pub const DESC_F_NEXT: u16 = 1;/, 'the NEXT flag is exported');
like($lib, qr/pub const DESC_F_WRITE: u16 = 2;/, 'the WRITE flag is exported');
like($lib, qr/pub fn required_bytes/, 'required_bytes is exported');
like($lib, qr/pub fn add_chain\(/, 'add_chain is exported');
like($lib, qr/pub fn publish\(/, 'publish is exported');
like($lib, qr/pub fn pop_used\(/, 'pop_used is exported');
like($lib, qr/fn chain_builds_next_links/, 'the chain test is present');
like($lib, qr/fn pop_used_detects_loop/, 'and the loop detection test');
like(read_file("$root/docs/j-kernel.md"), qr/Parallel slice.*Virtio split virtqueue.*built/s,
	'the roadmap records the parallel virtqueue slice built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-virtio 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-virtio passes') or diag($out);
	like($out, qr/test result: ok\. 8 passed; 0 failed/, 'the j-virtio tests ran');
	like($out, qr/chain_builds_next_links/, 'chain building is covered');
	like($out, qr/pop_used_reclaims_chain/, 'and used-entry reclaim');
}

done_testing();
