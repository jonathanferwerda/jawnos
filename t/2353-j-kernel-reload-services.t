# tests-for: kernel/crates/j-core/src/services.rs kernel/crates/j-core/src/handoff_boot.rs kernel/crates/j-core/src/selftest.rs kernel/crates/j-core/src/lib.rs scripts/j_kernel_reload.pl lib/JawnOS/Domain/Process.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc.pm public/js/manager/monitor.js templates/monitor/monitor.html.ep perl/help/topics_mail.pl docs/j-kernel.md
# covers:    J kernel hot reload H4: the privileged services reconnect table and
#            ServiceBlock handed to the new core, the one-command
#            scripts/j_kernel_reload.pl --apply trigger (stage, hand off, ready
#            marker or rollback, record), and Process Monitor / help showing
#            the J kernel build id and last reload result.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
my $script = "$root/scripts/j_kernel.pl";
my $stager = "$root/scripts/j_kernel_reload.pl";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub slurp_raw {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return defined $bytes ? $bytes : '';
}

sub spew_raw {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "cannot write $path: $!\n";
	print {$fh} $bytes;
	close $fh;
}

sub last_json {
	my ($out) = @_;
	my ($line) = reverse grep { /^\{/ } split /\n/, ($out // '');
	return $line ? (eval { JSON::PP->new->decode($line) } || {}) : {};
}

# --- static contract -------------------------------------------------------
my $services = read_file("$root/kernel/crates/j-core/src/services.rs");
like($services, qr/SERVICE_MAGIC: \[u8; 8\] = \*b"JSVC1\\0\\0\\0"/, 'the services block magic is JSVC1');
like($services, qr/SERVICE_MAGIC_U64: u64 = 0x0000_0031_4356_534A;/, 'the services magic u64 is pinned');
like($services, qr/pub const SERVICE_VERSION: u64 = 1;/, 'the services block version is 1');
like($services, qr/pub const MAX_SERVICES: usize = 8;/, 'the services table is bounded at eight');
like($services, qr/pub const NAME_LEN: usize = 16;/, 'names are 16 bytes');
like($services, qr/pub const ENTRY_BYTES: usize = NAME_LEN \+ 24;/, 'an entry is 40 bytes');
like($services, qr/pub const SERVICE_BLOCK_CHECKSUM_OFFSET: usize = 48 \+ MAX_SERVICES \* ENTRY_BYTES;/, 'the checksum offset is pinned');
like($services, qr/pub const STATE_RECONNECTED: u64 = 1;/, 'reconnected state exists');
like($services, qr/pub const STATE_RESTARTED: u64 = 2;/, 'restarted state exists');
like($services, qr/pub const NO_HANDLE: u64 = u64::MAX;/, 'the no-handle sentinel does not collide with capability slot 0');
for my $name (qw(jawnql-state jawnql-service media-router display compositor driver-blk driver-net driver-input)) {
	like($services, qr/"\Q$name\E"/, "the known services include $name");
}
like($services, qr/pub struct ServiceEntry \{/, 'the service entry is exported');
like($services, qr/pub struct ServiceBlock \{/, 'the service block is exported');
like($services, qr/pub fn endpoint_live\(/, 'endpoint liveness is checked against the IPC table');
like($services, qr/pub fn build_with\(/, 'the block builder is exported');
like($services, qr/pub fn prepare_handoff\(/, 'handoff preparation is exported');
like($services, qr/pub unsafe fn write_block\(/, 'writing the block to reserved memory is exported');
like($services, qr/pub fn read_block\(/, 'validating the block from memory is exported');
like($services, qr/pub fn verify_bytes\(/, 'buffer verification is exported');
like($services, qr/pub fn selftest\(/, 'the services selftest is exported');
like($services, qr/crate::ring3::ipc\(\)/, 'the handoff preparation uses the live IPC table');
like($services, qr/create_endpoint\(1\)/, 'the stateful jawnql-state endpoint is bootstrapped');
like($services, qr/create_endpoint\(2\)/, 'and the media-router endpoint');
unlike($services, qr/\b(?:Vec|Box|String|alloc::)/, 'the services module never allocates');

my $handoff = read_file("$root/kernel/crates/j-core/src/handoff_boot.rs");
like($handoff, qr/pub services_ptr: u64,/, 'WarmParams carries the services pointer');
like($handoff, qr/qword ptr \[r15 \+ 48\]/, 'the warm entry reads the services pointer at +48');
like($handoff, qr/0x000000314356534A/, 'the warm entry checks the services magic');
like($handoff, qr/\.asciz "J: warm services reconnected="/, 'the warm entry prints the reconnected count');
like($handoff, qr/\.asciz "J: warm refused services\\n"/, 'and refuses a bad services block');
like($handoff, qr/"J: services reconnected=\{\} restarted=\{\}"/, 'A reports the services outcome');
like($handoff, qr/crate::services::prepare_handoff\(\)/, 'A prepares the services block');
like($handoff, qr/crate::services::write_block\(/, 'and writes it to reserved memory');

my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod services;$/m, 'j-core exports the services module');
my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
like($selftest, qr/report\.record\("services", crate::services::selftest\(\)\)/, 'the services selftest record is wired into run_all');

my $reload = read_file($stager);
like($reload, qr/'--apply'/, 'the reload runner exposes --apply');
like($reload, qr/JRELOAD_BAD_EXPECT/, 'it validates the expected outcome');
like($reload, qr/JRELOAD_BAD_TIMEOUT/, 'and the timeout');
like($reload, qr/'--handoff', \$out, '--expect', \$expect, '--timeout', \$timeout/, 'it hands off through j_kernel.pl in list form');
like($reload, qr/J: warm boot build/, 'it parses the new build id');
like($reload, qr/J: swap rolled back/, 'and the rollback outcome');
like($reload, qr/J: services reconnected=/, 'and the services reconnect counts');
like($reload, qr/JAWNOS_KERNEL_RELOAD_RECORD/, 'the record path can be overridden');
like($reload, qr/kernel-reload\.json/, 'with a default record beside the kernel target');
like($reload, qr/JRELOAD_BAD_PATH/, 'slot and record paths are allowlisted');

my $domain = read_file("$root/lib/JawnOS/Domain/Process.pm");
like($domain, qr/sub process_kernel_status \{/, 'the Process domain reports the kernel status');
like($domain, qr/JAWNOS_KERNEL_RELOAD_RECORD/, 'from the reload record');
like($domain, qr/decode_json/, 'parsed without crashing on malformed JSON');
like($domain, qr/\\A\(\?:ready\|rolled-back\|refused\|failed\)\\z/, 'the result is sanitized to the known outcomes');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/process_jpn_lease_record process_kernel_status\)/, 'the Loader maps the new domain sub');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc.pm");
like($controller, qr/\$health->\{'kernel'\} = &subs::process_kernel_status\(\);/, 'Process Monitor data carries the kernel status');
my $js = read_file("$root/public/js/manager/monitor.js");
like($js, qr/var k = h\.kernel \|\| \{\};/, 'the Monitor JS reads the kernel health item');
like($js, qr/data-h="kernel"/, 'and writes the kernel cell');
like($js, qr/'J kernel build '/, 'with a build tooltip');
like($js, qr/services reconnected /, 'naming the services reconnected');
my $tpl = read_file("$root/templates/monitor/monitor.html.ep");
like($tpl, qr/<b>kernel<\/b><span data-h="kernel">/, 'the Monitor template has the kernel health item');
my $help = read_file("$root/perl/help/topics_mail.pl");
like($help, qr/kernel build id and the last reload result/, 'the process_monitor help topic describes the kernel build id and reload result');
like($help, qr/j_kernel_reload\.pl --apply/, 'and the one-command reload trigger');
like($help, qr/Read the kernel health item/, 'with a step for it');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/H4 Services reconnect and the one-command reload trigger.*built/s, 'the H4 slice is recorded built');
like($doc, qr/Hot reload H4 — Services reconnect and the one-command reload trigger/, 'the H4 section heading is present');
like($doc, qr/Hot reload H4.*\*\*Status:\*\* built/s, 'the H4 section records built status');
like($doc, qr/JSVC1/, 'the docs name the services magic');
like($doc, qr/j_kernel_reload\.pl --apply/, 'the docs name the one-command trigger');
like($doc, qr/J: swap rolled back/, 'the docs document the rollback path');

# --- Process Monitor status from the reload record -------------------------
require "$root/lib/JawnOS/Domain/Process.pm";
{
	my $tmp = tempdir(CLEANUP => 1);
	my $rec = "$tmp/record.json";
	local $ENV{'JAWNOS_KERNEL_RELOAD_RECORD'} = $rec;
	my $absent = subs::process_kernel_status();
	is($absent->{'present'}, 0, 'a missing reload record reports absent');
	is($absent->{'result'}, 'none', 'with no reload result');
	open my $fh, '>', $rec or die "write $rec: $!";
	print {$fh} JSON::PP->new->canonical(1)->encode({
		at => 1798831227000, build_id => '0123456789abcdef', version => 'warm-b',
		result => 'ready', services_reconnected => 2, services_restarted => 6,
	});
	close $fh;
	my $got = subs::process_kernel_status();
	is($got->{'present'}, 1, 'a reload record reports present');
	is($got->{'build_id'}, '0123456789abcdef', 'and carries the kernel build id');
	is($got->{'version'}, 'warm-b', 'and the version');
	is($got->{'result'}, 'ready', 'and the last reload result');
	is($got->{'services_reconnected'}, 2, 'and the services reconnected');
	is($got->{'services_restarted'}, 6, 'and the services restarted');
	open $fh, '>', $rec or die "write $rec: $!";
	print {$fh} '{not json';
	close $fh;
	my $bad = subs::process_kernel_status();
	is($bad->{'present'}, 0, 'a malformed record reports absent without dying');
	open $fh, '>', $rec or die "write $rec: $!";
	print {$fh} JSON::PP->new->encode({ build_id => 'not-hex', result => 'bogus' });
	close $fh;
	my $san = subs::process_kernel_status();
	is($san->{'present'}, 1, 'a record with a bad field is still read');
	is($san->{'build_id'}, '', 'a non-hex build id is cleared');
	is($san->{'result'}, 'failed', 'an unknown result is reported failed');
}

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
my $rustc = $ENV{'RUSTC'} || find_exe('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_exe('qemu-system-x86_64', '/usr/bin');
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path ('/usr/share/ovmf/OVMF.fd', '/usr/share/OVMF/OVMF.fd', '/usr/share/qemu/OVMF.fd') {
		if (-f $path) { $ovmf = $path; last; }
	}
}
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 32 if length $why;
	my $tmp = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	# Build the staged kernel B with its own build tag so its build id differs.
	local $ENV{'CARGO_TARGET_DIR'} = "$tmp/target-b";
	local $ENV{'J_BUILD_TAG'} = 'warm-b';
	my $build_b = `'$cargo' build --offline --manifest-path '$manifest' -p j-boot --target x86_64-unknown-uefi --release 2>&1`;
	is($? >> 8, 0, 'the staged kernel B builds with the warm-b build tag') or diag($build_b);
	my $b_efi = "$tmp/target-b/x86_64-unknown-uefi/release/j-boot.efi";
	like(-f $b_efi ? 'yes' : 'no', qr/^yes$/, 'the kernel B image exists');
	# Kernel A is built once into a shared target directory for the runs below.
	local $ENV{'CARGO_TARGET_DIR'} = "$tmp/target-a";
	delete $ENV{'J_BUILD_TAG'};
	my $prebuild = `'$^X' '$script' --build 2>&1`;
	is($? >> 8, 0, 'kernel A builds') or diag($prebuild);

	# 1. One-command apply: stage, hand off, new kernel ready, services reconnect.
	my $slot1 = "$tmp/valid.slot";
	my $rec1 = "$tmp/rec1.json";
	my $apply1 = `'$^X' '$stager' --apply --image '$b_efi' --version warm-b --slot b --out '$slot1' --record '$rec1' --json --timeout 40 2>&1`;
	is($? >> 8, 0, 'the one-command apply exits 0 on a ready swap') or diag($apply1);
	my $r1 = last_json($apply1);
	is(($r1->{'ok'} ? 1 : 0), 1, 'the apply result reports ok');
	is($r1->{'observed'}, 'ready', 'observed outcome is ready');
	like($r1->{'build_id'} || '', qr/^[0-9a-f]{16}$/, 'the apply reports the new build id');
	is($r1->{'warm_build_id'}, $r1->{'build_id'}, 'kernel B printed the same build id');
	is($r1->{'services'}{'reconnected'}, 2, 'two stateful services reconnected');
	is($r1->{'services'}{'restarted'}, 6, 'the other six services restarted');
	like(slurp($rec1), qr/"result":"ready"/, 'the reload record records the ready result');
	like(slurp($rec1), qr/"services_reconnected":2,"services_restarted":6/, 'and the services reconnect counts');

	# The underlying QEMU transcript names the reconnected/restarted services.
	my $direct = `'$^X' '$script' --handoff '$slot1' --expect ready --timeout 40 2>&1`;
	is($? >> 8, 0, 'the staged slot hands off directly') or diag($direct);
	like($direct, qr/^J: services reconnected=2 restarted=6$/m, 'A reports two services reconnected and six restarted');
	like($direct, qr/^J: swap state abi=1 caps=2 threads=1 ready=1$/m, 'the swap state includes the kept endpoints');
	like($direct, qr/^J: warm services reconnected=0000000000000002 restarted=0000000000000006$/m, 'the new core receives the services reconnect block');
	like($direct, qr/^J: warm ready$/m, 'and reports ready');

	# 2. Stalled new core: apply with --expect rolled-back reports the rollback.
	my $b_bytes = slurp_raw($b_efi);
	my $at = index($b_bytes, "JWARM01\0");
	ok($at >= 0, 'kernel B carries the warm record');
	my $stalled = $b_bytes;
	substr($stalled, $at + 16, 4, pack('V', 1));
	my $stall_efi = "$tmp/stalled.efi";
	spew_raw($stall_efi, $stalled);
	my $slot2 = "$tmp/stall.slot";
	my $rec2 = "$tmp/rec2.json";
	my $apply2 = `'$^X' '$stager' --apply --image '$stall_efi' --version warm-stall --slot b --out '$slot2' --record '$rec2' --expect rolled-back --json --timeout 40 2>&1`;
	is($? >> 8, 0, 'apply --expect rolled-back exits 0 after a rollback') or diag($apply2);
	my $r2 = last_json($apply2);
	is($r2->{'observed'}, 'rolled-back', 'the rollback is reported');
	is(($r2->{'ok'} ? 1 : 0), 1, 'the rolled-back expectation is met');
	like(slurp($rec2), qr/"result":"rolled-back"/, 'the record keeps the rollback result');
	is($r2->{'services'}{'reconnected'}, 2, 'the services block was still built on rollback');
	is($r2->{'services'}{'restarted'}, 6, 'with six restarted');

	# 3. An image without a warm record is refused before the switch.
	my $nowarm_img = 'MZ';
	for my $i (0..599) { $nowarm_img .= chr((($i * 7 + 3) & 0xFF)); }
	my $nowarm_efi = "$tmp/nowarm.efi";
	spew_raw($nowarm_efi, $nowarm_img);
	my $slot3 = "$tmp/nowarm.slot";
	my $rec3 = "$tmp/rec3.json";
	my $apply3 = `'$^X' '$stager' --apply --image '$nowarm_efi' --version no-warm --slot a --out '$slot3' --record '$rec3' --expect refused --json --timeout 40 2>&1`;
	is($? >> 8, 0, 'apply --expect refused exits 0 on a refusal') or diag($apply3);
	my $r3 = last_json($apply3);
	is($r3->{'observed'}, 'refused', 'the refusal is reported');
	is($r3->{'refusal'}, 'JWARM_MISSING', 'naming the missing warm record');
	like(slurp($rec3), qr/"result":"refused"/, 'the record keeps the refusal result');

	# 4. A default apply (expect ready) exits non-zero when the swap is refused.
	my $slot4 = "$tmp/nowarm2.slot";
	my $rec4 = "$tmp/rec4.json";
	my $apply4 = `'$^X' '$stager' --apply --image '$nowarm_efi' --version no-warm --slot a --out '$slot4' --record '$rec4' --json --timeout 40 2>&1`;
	is(($? >> 8) != 0 ? 1 : 0, 1, 'a default apply exits non-zero when the expected ready did not happen');
	my $r4 = last_json($apply4);
	is($r4->{'observed'}, 'refused', 'and reports the observed refusal');
	is(($r4->{'ok'} ? 1 : 0), 0, 'with ok false');
}

done_testing();
