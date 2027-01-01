#!/usr/bin/perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-state/Cargo.toml kernel/crates/j-state/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 2b: the writable state-partition journal
#            (j-state) over the j-block seam: superblock commit point,
#            append-only checksummed commit records, recovery replaying the
#            committed prefix and discarding an uncommitted/torn tail, and
#            deterministic power-cut tests at every block boundary.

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
my $workspace = read_file($manifest);
like($workspace, qr/members\s*=\s*\[\s*"crates\/\*"\s*\]/, 'the kernel workspace uses the crates/* member glob');

my $state_manifest = read_file("$root/kernel/crates/j-state/Cargo.toml");
like($state_manifest, qr/^name = "j-state"$/m, 'j-state manifest names j-state');
like($state_manifest, qr/j-block = \{ path = "\.\.\/j-block" \}/, 'j-state builds on the j-block seam');

my $lib = read_file("$root/kernel/crates/j-state/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-state is no_std outside tests');
like($lib, qr/MAGIC: \[u8; 8\] = \*b"JSTATE1\\0"/, 'the state journal magic is JSTATE1');
like($lib, qr/pub const VERSION: u32 = 1;/, 'the journal version is pinned');
like($lib, qr/pub enum StateError/, 'a bounded error enum is exported');
like($lib, qr/pub struct Header/, 'the superblock header is exported');
like($lib, qr/pub struct Recovery/, 'recovery reports what replayed');
like($lib, qr/pub fn format\(/, 'format writes the empty superblock');
like($lib, qr/pub fn append\(/, 'append writes one commit record');
like($lib, qr/pub fn recover</, 'recovery replays committed records');
like($lib, qr/pub fn header\(/, 'the header reader is exported');
like($lib, qr/pub const MAX_PAYLOAD/, 'the payload is bounded to one block');
like($lib, qr/fn checksum\(bytes: &\[u8\]\) -> u32/, 'with an FNV-1a checksum');
like($lib, qr/fn format_writes_an_empty_committed_header/, 'a crate test pins the empty format');
like($lib, qr/fn append_commits_sequential_records_and_replay_reads_them/, 'a crate test pins sequential commits and replay');
like($lib, qr/fn append_refuses_oversize_payload_and_full_device/, 'a crate test pins oversize/no-space refusal');
like($lib, qr/fn recovery_discards_an_uncommitted_tail/, 'a crate test pins the uncommitted tail discard');
like($lib, qr/fn power_cut_at_every_block_boundary_replays_committed_prefix/, 'a crate test simulates a power cut at every block boundary');
like($lib, qr/fn corrupt_record_checksum_and_sequence_are_refused/, 'a crate test refuses corrupt records');
like($lib, qr/fn bad_superblock_magic_version_size_and_checksum_are_refused/, 'a crate test refuses bad superblocks');
like($lib, qr/fn header_counts_must_match_the_replayed_records/, 'a crate test checks header/record consistency');
like(read_file("$root/docs/j-kernel.md"), qr/Parallel slice.*Writable state-partition journal.*built/s,
	'the roadmap records the parallel journal slice built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-state 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-state passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed; 0 failed/, 'the j-state unit tests passed');
	like($out, qr/power_cut_at_every_block_boundary_replays_committed_prefix/, 'the power-cut boundary test ran');
	like($out, qr/corrupt_record_checksum_and_sequence_are_refused/, 'the corrupt-record refusal ran');
}

done_testing();
