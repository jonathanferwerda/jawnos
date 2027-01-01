# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-input/Cargo.toml kernel/crates/j-input/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice 5b: the host-testable, no_std, allocation-free
#            input event queue, keymap and pointer-state helpers in j-input
#            (bounded FIFO with overflow drop count and sync boundary; PC
#            set-1 scancode-to-ASCII keymap with shift/ctrl/alt state; pointer
#            motion clamped to a screen extent with an 8-button mask; capability
#            seam with attenuated OP_READ/OP_INJECT tokens).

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
like(read_file($manifest), qr/"crates\/(?:j-input|\*)"/, 'j-input is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-input/Cargo.toml");
like($crate_manifest, qr/^name = "j-input"$/m, 'j-input manifest names j-input');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-input has no dependencies');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-input"\nversion = "0\.1\.0"/, 'the kernel lock records j-input');
my $lib = read_file("$root/kernel/crates/j-input/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-input is no_std outside tests');
like($lib, qr/pub const MAX_EVENTS: usize = 64;/, 'the event queue is bounded');
like($lib, qr/pub const MAX_CAPS: usize = 8;/, 'the capability table is bounded');
like($lib, qr/pub const KEY_TABLE_LEN: usize = 128;/, 'the keymap table is bounded');
like($lib, qr/pub const OP_READ: u32 = 1 << 0;/, 'the read right exists');
like($lib, qr/pub const OP_INJECT: u32 = 1 << 1;/, 'the inject right exists');
like($lib, qr/pub const OP_GRANT: u32 = 1 << 2;/, 'the owner-only grant right exists');
like($lib, qr/pub const SC_LSHIFT: u8 = 0x2A;/, 'modifier scancodes are named');
like($lib, qr/pub enum InputError/, 'the error type is bounded');
for my $variant (qw(QueueFull Empty UnknownKey CapabilityDenied OutOfBounds CapTableFull ZeroExtent)) {
	like($lib, qr/^\t${variant},$/m, "InputError has $variant");
}
like($lib, qr/pub enum Axis \{/, 'wheel axes exist');
like($lib, qr/pub enum InputEvent \{/, 'input events exist');
for my $variant (qw(KeyPress KeyRelease PointerMotion PointerButton Wheel Sync)) {
	like($lib, qr/^\t${variant}[({,]?/m, "InputEvent has $variant");
}
like($lib, qr/pub struct InputCap \{/, 'capability tokens exist');
like($lib, qr/pub struct InputQueue \{/, 'the bounded event queue exists');
like($lib, qr/pub fn push\(&mut self, event: InputEvent\)/, 'push is exported');
like($lib, qr/pub fn pop\(&mut self\) -> Result<InputEvent, InputError>/, 'pop is exported');
like($lib, qr/pub fn peek\(&self\)/, 'peek is exported');
like($lib, qr/pub fn dropped\(&self\) -> u64/, 'the drop counter is exposed');
like($lib, qr/pub fn iter\(&self\)/, 'FIFO iteration is exported');
like($lib, qr/pub fn open_owner\(/, 'owner capability registration is exported');
like($lib, qr/pub fn attenuate\(/, 'capability attenuation is exported');
like($lib, qr/pub fn revoke\(/, 'revocation is exported');
like($lib, qr/pub fn inject\(/, 'the capability-gated inject seam is exported');
like($lib, qr/pub fn read\(&mut self, cap: InputCap\)/, 'the capability-gated read seam is exported');
like($lib, qr/pub struct Modifiers \{/, 'modifier state exists');
like($lib, qr/pub struct Keymap \{/, 'the keymap exists');
like($lib, qr/pub const fn pc_set1\(\) -> Keymap/, 'the built-in PC set-1 layout exists');
like($lib, qr/pub fn key_event\(/, 'key event translation is exported');
like($lib, qr/pub fn apply_event\(/, 'event application is exported');
like($lib, qr/pub fn map\(/, 'explicit-modifier mapping is exported');
like($lib, qr/pub struct PointerState \{/, 'pointer state exists');
like($lib, qr/pub fn move_by\(/, 'clamped relative motion is exported');
like($lib, qr/pub fn set_position\(/, 'absolute position refusal is exported');
like($lib, qr/pub fn button\(/, 'button mask updates are exported');
like($lib, qr/pub fn handle\(/, 'pointer event handling is exported');
unlike($lib, qr/\b(?:Vec|Box|String|alloc::)/, 'the crate never allocates');
like($lib, qr/fn queue_push_pop_order_and_wrap/, 'the queue order/wrap test is present');
like($lib, qr/fn overflow_is_counted_and_reported/, 'the overflow count test is present');
like($lib, qr/fn modifiers_and_key_translation/, 'the modifier/keymap test is present');
like($lib, qr/fn pointer_clamps_to_extent_and_buttons/, 'the pointer clamp/button test is present');
like($lib, qr/fn capability_read_cannot_inject_and_wrong_token_refused/, 'the read-vs-inject/wrong-token test is present');
like($lib, qr/fn capability_attenuation_and_revoke/, 'the attenuation/revoke test is present');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*Input event queue and keymap crate \(5b\)/s, 'the roadmap carries the 5b slice');
like($doc, qr/Input event queue and keymap crate \(5b\).{0,800}\*\*Status:\*\* built/s, 'the roadmap records the 5b crate built');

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
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-input 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-input passes') or diag($out);
	like($out, qr/test result: ok\. 10 passed; 0 failed/, 'the j-input tests ran');
	like($out, qr/modifiers_and_key_translation/, 'keymap translation and modifiers are covered');
	like($out, qr/capability_read_cannot_inject_and_wrong_token_refused/, 'and capability read-vs-inject separation');
}

done_testing();
