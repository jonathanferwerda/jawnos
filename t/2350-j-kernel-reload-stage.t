#!/usr/bin/perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-reload/Cargo.toml kernel/crates/j-reload/src/lib.rs kernel/crates/j-reload/examples/verify_slot.rs scripts/j_kernel_reload.pl docs/j-kernel.md
# covers:    J kernel hot reload H1: the j-reload slot descriptor/build id and
#            A/B slot verification crate, the j_kernel_reload.pl --stage and
#            --verify runner, refusal of corrupt/oversized/bad-magic images and
#            the Rust/Perl agreement on the slot format.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
my $script = "$root/scripts/j_kernel_reload.pl";

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub spew {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "cannot write $path: $!\n";
	print {$fh} $bytes;
	close $fh;
}

sub run_cmd {
	my (@cmd) = @_;
	my $pid = open my $fh, '-|', @cmd;
	die "cannot run @cmd: $!" unless defined $pid;
	local $/;
	my $out = <$fh>;
	close $fh;
	return (defined $out ? $out : '', $? >> 8);
}

# ---- static contract -------------------------------------------------------
my $workspace = read_file($manifest);
like($workspace, qr/members\s*=\s*\[\s*"crates\/\*"\s*\]/, 'j-reload joins the kernel workspace under the crates/* glob');
my $manifest_text = slurp("$root/kernel/crates/j-reload/Cargo.toml");
like($manifest_text, qr/^name = "j-reload"$/m, 'j-reload manifest names j-reload');
my $lib = slurp("$root/kernel/crates/j-reload/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-reload is no_std outside tests');
like($lib, qr/MAGIC: \[u8; 8\] = \*b"JRELOAD1"/, 'the slot descriptor magic is JRELOAD1');
like($lib, qr/pub const DESCRIPTOR_SIZE: usize = 128;/, 'the slot descriptor is 128 bytes');
like($lib, qr/IMAGE_MAGIC: \[u8; 2\] = \*b"MZ"/, 'the kernel image magic is MZ');
like($lib, qr/pub const MAX_IMAGE_BYTES: usize = 16 \* 1024 \* 1024;/, 'the image has a 16 MiB cap');
like($lib, qr/pub enum ReloadError/, 'a bounded error enum is exported');
like($lib, qr/pub enum Slot/, 'the A/B slot enum is exported');
like($lib, qr/pub struct SlotDescriptor/, 'the slot descriptor is exported');
like($lib, qr/pub fn checksum32\(/, 'the image checksum is exported');
like($lib, qr/pub fn build_id\(/, 'the build id is exported');
like($lib, qr/pub fn descriptor_encode\(/, 'descriptor encoding is exported');
like($lib, qr/pub fn descriptor_decode\(/, 'descriptor decoding is exported');
like($lib, qr/pub fn stage_image\(/, 'staging is exported');
like($lib, qr/pub fn verify_image\(/, 'image verification is exported');
like($lib, qr/pub fn pack_slot_image\(/, 'slot packing is exported');
like($lib, qr/pub fn verify_slot_image\(/, 'slot verification is exported');
like($lib, qr/fn build_id_and_checksum_pin_fnv_vectors/, 'a crate test pins the FNV vectors');
like($lib, qr/fn descriptor_round_trips_and_matches_staged_image/, 'a crate test pins the descriptor round trip');
like($lib, qr/fn stage_refuses_corrupt_or_oversize_images/, 'a crate test pins staging refusals');
like($lib, qr/fn verify_refuses_size_checksum_magic_and_descriptor_corruption/, 'a crate test pins verification refusals');
like($lib, qr/fn slot_pack_round_trips_and_refuses_bad_bytes/, 'a crate test pins bad slot bytes');
like($lib, qr/fn slot_a_and_b_are_distinct_and_round_trip/, 'a crate test pins the A/B slots');
my $script_text = slurp($script);
like($script_text, qr/'--stage'/, 'the runner exposes --stage');
like($script_text, qr/'--verify'/, 'the runner exposes --verify');
like($script_text, qr/x86_64-unknown-uefi/, 'the runner targets the UEFI kernel build');
like($script_text, qr/'j-boot'/, 'the runner builds j-boot');
like($script_text, qr/JRELOAD1/, 'the runner writes the JRELOAD1 descriptor');
my $doc = slurp("$root/docs/j-kernel.md");
like($doc, qr/<a id="hot-reload"><\/a>/, 'the hot-reload design anchor is present');
like($doc, qr/<a id="hot-reload-h1"><\/a>/, 'the H1 anchor is present');
like($doc, qr/H1 Build, verify and stage a J update image/, 'the H1 slice is listed');
like($doc, qr/H2 Warm handoff to the new kernel/, 'the H2 slice is listed');
like($doc, qr/H3 Live core swap/, 'the H3 slice is listed');
like($doc, qr/H4 Services reconnect/, 'the H4 slice is listed');
like($doc, qr/Hot reload H1.*built 2026-12-31/s, 'H1 is recorded built');

# ---- runner stage/verify and refusals (no cargo needed) --------------------
my $work = tempdir('j-kernel-reload-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $image = "MZ" . join('', map { chr((($_ * 7) % 251)) } 0 .. 520);
my $img_path = "$work/j-boot.fixture";
spew($img_path, $image);
my $slot_b = "$work/slot-b.jslot";
my ($out, $rc) = run_cmd($^X, $script, '--stage', '--image', $img_path, '--slot', 'b',
	'--version', '0.1.test', '--out', $slot_b, '--json');
is($rc, 0, 'runner --stage with a fixture image exits 0') or diag($out);
my $staged = eval { JSON::PP->new->decode($out) };
is(ref $staged eq 'HASH' ? $staged->{'ok'} : undef, 1, 'the stage reply is ok');
is(ref $staged eq 'HASH' ? $staged->{'slot'} : undef, 'b', 'the stage reply names slot b');
is(ref $staged eq 'HASH' ? $staged->{'slot_index'} : undef, 1, 'slot b is index 1');
is(ref $staged eq 'HASH' ? $staged->{'version'} : undef, '0.1.test', 'the stage reply carries the version');
like(ref $staged eq 'HASH' ? ($staged->{'build_id'} // '') : '', qr/\A[0-9a-f]{16}\z/, 'the stage reply carries a 16-hex build id');
like(ref $staged eq 'HASH' ? ($staged->{'checksum'} // '') : '', qr/\A[0-9a-f]{8}\z/, 'the stage reply carries an 8-hex checksum');
is(ref $staged eq 'HASH' ? $staged->{'image_len'} : undef, length($image), 'the stage reply counts the image bytes');
is(ref $staged eq 'HASH' ? $staged->{'magic'} : undef, 'JRELOAD1', 'the stage reply names the descriptor magic');
my $slot_bytes = slurp($slot_b);
is(length($slot_bytes), 128 + length($image), 'the slot file is the descriptor plus the image');
is(substr($slot_bytes, 0, 8), 'JRELOAD1', 'the slot file starts with the JRELOAD1 descriptor');
is(substr($slot_bytes, 128), $image, 'the slot file carries the image bytes verbatim');
is(ord(substr($slot_bytes, 12, 1)), 1, 'the descriptor names slot B');
is(substr($slot_bytes, 32, length('0.1.test')), '0.1.test', 'the descriptor carries the version text');

($out, $rc) = run_cmd($^X, $script, '--verify', '--slot-file', $slot_b, '--json');
is($rc, 0, 'runner --verify accepts the staged slot') or diag($out);
my $verified = eval { JSON::PP->new->decode($out) };
is(ref $verified eq 'HASH' ? $verified->{'verified'} : undef, 1, 'the verify reply is verified');
is(ref $verified eq 'HASH' ? $verified->{'build_id'} : undef, ref $staged eq 'HASH' ? $staged->{'build_id'} : undef,
	'the verify reply repeats the build id');

my $corrupt = $slot_bytes;
substr($corrupt, 128 + 10, 1, chr(ord(substr($corrupt, 128 + 10, 1)) ^ 0xff));
my $corrupt_path = "$work/slot-corrupt.jslot";
spew($corrupt_path, $corrupt);
($out, $rc) = run_cmd($^X, $script, '--verify', '--slot-file', $corrupt_path, '--json');
isnt($rc, 0, 'a corrupted image is refused');
my $bad = eval { JSON::PP->new->decode($out) };
is(ref $bad eq 'HASH' ? $bad->{'error'} : undef, 'JRELOAD_BAD_CHECKSUM', 'the corrupt image reports JRELOAD_BAD_CHECKSUM');

my $bad_magic = $slot_bytes;
substr($bad_magic, 0, 1, 'X');
my $bad_magic_path = "$work/slot-bad-magic.jslot";
spew($bad_magic_path, $bad_magic);
($out, $rc) = run_cmd($^X, $script, '--verify', '--slot-file', $bad_magic_path, '--json');
isnt($rc, 0, 'a corrupted descriptor magic is refused');
$bad = eval { JSON::PP->new->decode($out) };
is(ref $bad eq 'HASH' ? $bad->{'error'} : undef, 'JRELOAD_BAD_MAGIC', 'the bad descriptor reports JRELOAD_BAD_MAGIC');

my $big_path = "$work/big.bin";
spew($big_path, "MZ" . ('x' x 2048));
($out, $rc) = run_cmd($^X, $script, '--stage', '--image', $big_path, '--slot', 'a',
	'--version', '1.0', '--out', "$work/oversize.jslot", '--max-bytes', '1024', '--json');
isnt($rc, 0, 'an oversized image is refused');
$bad = eval { JSON::PP->new->decode($out) };
is(ref $bad eq 'HASH' ? $bad->{'error'} : undef, 'JRELOAD_TOO_LARGE', 'the oversized image reports JRELOAD_TOO_LARGE');

my $nomagic_path = "$work/not-kernel.bin";
spew($nomagic_path, 'ZZnot-a-kernel-image');
($out, $rc) = run_cmd($^X, $script, '--stage', '--image', $nomagic_path, '--slot', 'a',
	'--version', '1.0', '--out', "$work/nomagic.jslot", '--json');
isnt($rc, 0, 'an image without the MZ magic is refused');
$bad = eval { JSON::PP->new->decode($out) };
is(ref $bad eq 'HASH' ? $bad->{'error'} : undef, 'JRELOAD_BAD_MAGIC', 'the non-MZ image reports JRELOAD_BAD_MAGIC');

my $long_version = 'v' x 40;
($out, $rc) = run_cmd($^X, $script, '--stage', '--image', $img_path, '--slot', 'a',
	'--version', $long_version, '--out', "$work/badversion.jslot", '--json');
isnt($rc, 0, 'a too-long version text is refused');
$bad = eval { JSON::PP->new->decode($out) };
is(ref $bad eq 'HASH' ? $bad->{'error'} : undef, 'JRELOAD_BAD_VERSION_TEXT', 'the long version reports JRELOAD_BAD_VERSION_TEXT');

my $slot_a = "$work/slot-a.jslot";
($out, $rc) = run_cmd($^X, $script, '--stage', '--image', $img_path, '--slot', 'a',
	'--version', '0.1.test', '--out', $slot_a, '--json');
is($rc, 0, 'runner --stage into slot a exits 0') or diag($out);
my $slot_a_bytes = slurp($slot_a);
is(ord(substr($slot_a_bytes, 12, 1)), 0, 'the slot A descriptor names slot A');
isnt($slot_a_bytes, $slot_bytes, 'slot A and slot B slot files differ');
($out, $rc) = run_cmd($^X, $script, '--verify', '--slot-file', $slot_a, '--json');
is($rc, 0, 'runner --verify accepts slot A') or diag($out);

# ---- cargo: crate tests, a real j-boot stage and the Rust cross-check ------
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
	skip 'no cargo toolchain on this machine', 9 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my ($cout, $crc) = run_cmd($cargo, 'test', '--offline', '--manifest-path', $manifest, '-p', 'j-reload');
	is($crc, 0, 'cargo test -p j-reload passes') or diag($cout);
	like($cout, qr/test result: ok\. \d+ passed; 0 failed/, 'the j-reload unit tests passed');
	like($cout, qr/descriptor_round_trips_and_matches_staged_image/, 'the descriptor round-trip test ran');
	like($cout, qr/stage_refuses_corrupt_or_oversize_images/, 'the staging refusal test ran');

	my $real_slot = "$work/real-slot-a.jslot";
	my ($rout, $rrc) = run_cmd($^X, $script, '--stage', '--slot', 'a', '--version', 'real-test',
		'--out', $real_slot, '--json');
	is($rrc, 0, 'runner --stage builds j-boot and stages the real image') or diag($rout);
	my $rjson = eval { JSON::PP->new->decode($rout) };
	ok(ref $rjson eq 'HASH' && $rjson->{'ok'} && ($rjson->{'image_source'} // '') eq 'cargo:j-boot',
		'the real stage reports the cargo j-boot source');
	($rout, $rrc) = run_cmd($^X, $script, '--verify', '--slot-file', $real_slot, '--json');
	is($rrc, 0, 'runner --verify accepts the real staged slot') or diag($rout);

	my ($xout, $xrc) = run_cmd($cargo, 'run', '--offline', '--manifest-path', $manifest,
		'-p', 'j-reload', '--example', 'verify_slot', '--', $slot_b);
	is($xrc, 0, 'the Rust verify_slot example accepts the Perl-staged slot') or diag($xout);
	my $xjson = eval { JSON::PP->new->decode($xout) };
	ok(ref $xjson eq 'HASH' && $xjson->{'verified'} && ($xjson->{'slot'} // '') eq 'b'
		&& ($xjson->{'build_id'} // '') eq (ref $staged eq 'HASH' ? $staged->{'build_id'} : ''),
		'the Rust crate agrees with the Perl runner on slot, build id and verification');
}

done_testing();
