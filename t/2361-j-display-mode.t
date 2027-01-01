# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-display/Cargo.toml kernel/crates/j-display/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 5a: the host-testable, no_std, allocation-free
#            display helpers in j-display (EDID 128-byte base-block parser with
#            a bounded mode list and preferred flag; bounded damage-region rect
#            list with add, clamp, coalesce, count and clear).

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
like(read_file($manifest), qr/"crates\/(?:j-display|\*)"/, 'j-display is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-display/Cargo.toml");
like($crate_manifest, qr/^name = "j-display"$/m, 'j-display manifest names j-display');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-display has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-display"\nversion = "0\.1\.0"/, 'the kernel lock records j-display');
my $lib = read_file("$root/kernel/crates/j-display/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-display is no_std outside tests');
like($lib, qr/pub const EDID_BLOCK_LEN: usize = 128;/, 'the EDID base block is 128 bytes');
like($lib, qr/pub const MAX_MODES: usize = 32;/, 'the mode list is bounded');
like($lib, qr/pub const MAX_DAMAGE_RECTS: usize = 16;/, 'the damage list is bounded');
like($lib, qr/pub enum DisplayError/, 'the error type is bounded');
for my $variant (qw(Truncated BadHeader ZeroTiming OutOfRange Full)) {
	like($lib, qr/^\t${variant},$/m, "DisplayError has $variant");
}
like($lib, qr/pub struct Mode \{/, 'a mode carries width/height/refresh/preferred');
like($lib, qr/pub struct ModeList/, 'the mode list is bounded');
like($lib, qr/pub fn parse_edid\(/, 'parse_edid is exported');
like($lib, qr/pub fn preferred\(&self\)/, 'the preferred mode accessor exists');
like($lib, qr/pub fn manufacturer_chars\(&self\)/, 'manufacturer decoding exists');
like($lib, qr/pub struct Rect \{/, 'damage rectangles exist');
like($lib, qr/pub struct DamageRegion \{/, 'the damage region is bounded');
like($lib, qr/pub fn add_clamped\(/, 'damage add_clamped exists');
like($lib, qr/pub fn clamp_all\(/, 'damage clamp_all exists');
like($lib, qr/pub fn coalesce\(&mut self\)/, 'damage coalesce exists');
like($lib, qr/pub fn clear\(&mut self\)/, 'damage clear exists');
unlike($lib, qr/\b(?:Vec|Box|String|alloc::)/, 'the crate never allocates');
like($lib, qr/fn good_1080p_preferred_mode_parses/, 'the 1080p preferred-mode test is present');
like($lib, qr/fn bad_header_and_truncated_block_are_refused/, 'and the bad-header/truncated test');
like($lib, qr/fn zero_timing_descriptor_is_refused/, 'and the zero-timing refusal test');
like($lib, qr/fn damage_add_clamp_coalesce_count_clear/, 'and the damage add/clamp/coalesce/count/clear test');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*Display mode.*damage-region helpers \(5a\)/s, 'the roadmap carries the 5a slice');
like($doc, qr/Parallel slice.*Display mode.*damage-region helpers \(5a\).*built/s, 'the roadmap records the 5a helpers built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-display 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-display passes') or diag($out);
	like($out, qr/test result: ok\. 14 passed; 0 failed/, 'the j-display tests ran');
	like($out, qr/good_1080p_preferred_mode_parses/, 'the EDID 1080p parse is covered');
	like($out, qr/damage_coalesces_overlapping_and_adjacent_rects/, 'and damage coalescing');
}

done_testing();
