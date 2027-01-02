# tests-for: scripts/table_boot.pl docs/jkeyboard-roadmap.md docs/j-kernel.md docs/firmware-bench-checklist.md
# covers:    jkeyboard Slice 5: the table boot/diagnosis drill. table_boot.pl
#            leaves a reporter marker, sends the HID Ctrl+Alt+Delete reboot and
#            the UEFI/GRUB boot-menu keys through jkeyboard.pl with dry-run,
#            validation and no passphrase surface; the roadmap carries the
#            exact table boot keys (F9/Esc/F10, Boot000E Manjaro, USB entries)
#            and the J kernel/JawnOS install runbook; docs/j-kernel.md slice 8
#            points at it; the firmware bench checklist has the Pico HID
#            matrix.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JSON::PP ();

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };
my $boot  = $read->('scripts/table_boot.pl');
my $road  = $read->('docs/jkeyboard-roadmap.md');
my $jk    = $read->('docs/j-kernel.md');
my $bench = $read->('docs/firmware-bench-checklist.md');

# --- table_boot.pl ----------------------------------------------------------
ok(length $boot > 2500, 'scripts/table_boot.pl exists');
like($boot, qr/^#!/m, 'the boot script has a shebang');
like($boot, qr/'combo', 'ctrl\+alt\+delete'/, 'the reboot is the HID Ctrl+Alt+Delete chord');
like($boot, qr/jkeyboard\.pl/, 'boot actions go through jkeyboard.pl');
like($boot, qr/'key', \$k/, 'each boot-menu key is a jkeyboard key action');
like($boot, qr/'perl', 'scripts\/remote_machine\.pl', 'ssh', \$machine/, 'the marker goes through remote_machine.pl ssh');
like($boot, qr/never asks for, stores or sends a\s+#?\s*LUKS passphrase/is, 'the passphrase boundary is stated');
unlike($boot, qr/passphrase\s*=>|GetOptions\([^)]*passphrase/s, 'no passphrase option exists');
unlike($boot, qr/readline|STDIN|Term::ReadKey/, 'the script never prompts for a passphrase');
like($boot, qr/marker must be 1-120 safe characters/, 'the marker is validated');
ok(index($boot, '\A[A-Za-z0-9 _.,:\/+()-]+\z') >= 0, 'the marker character set is strict');
like($boot, qr/bad boot-menu key/, 'boot-menu keys are validated');
like($boot, qr/at most 12 boot-menu keys/, 'the boot-menu key list is bounded');
like($boot, qr/--dry-run/, 'dry-run is supported');
like($boot, qr/bad --machine/, 'the machine name is validated');
like($boot, qr/--chip is required/, 'the chip is required and shape-checked');
like($boot, qr/system\('perl', 'scripts\/remote_machine\.pl'/, 'the marker ssh uses list-form exec');
ok(index($boot, 'exec(@run)') >= 0, 'HID commands use list-form exec, never a shell');
{
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, '-c', "$root/scripts/table_boot.pl");
	close $in;
	local $/;
	my $text = (<$out> // '') . (<$err> // '');
	waitpid($pid, 0);
	is($? >> 8, 0, 'table_boot.pl compiles') or diag($text);
}
{
	my $json = qx{$^X "$root/scripts/table_boot.pl" --chip TESTCHIP --marker jkernel-install --reboot --boot-menu-keys f9,down,enter --wait-after-reboot 8 --dry-run 2>/dev/null};
	my $data = eval { JSON::PP->new->decode($json) };
	ok(ref $data eq 'HASH' && $data->{'ok'}, 'dry-run prints JSON ok') or diag($json);
	my @steps = map { $_->{'step'} } @{ $data->{'steps'} || [] };
	is_deeply(\@steps, [qw(marker reboot wait_after_reboot boot_menu_key boot_menu_key boot_menu_key)], 'the planned steps are ordered');
	my ($reboot) = grep { $_->{'step'} eq 'reboot' } @{ $data->{'steps'} || [] };
	is_deeply($reboot->{'argv'} // [], [qw(perl scripts/jkeyboard.pl --chip TESTCHIP --edt microcontroller combo ctrl+alt+delete)], 'the reboot step is the HID chord');
	my ($wait) = grep { $_->{'step'} eq 'wait_after_reboot' } @{ $data->{'steps'} || [] };
	is_deeply($wait->{'argv'} // [], [qw(sleep 8)], 'the wait step sleeps the requested seconds');
}
{
	my $rc = system("$^X", "$root/scripts/table_boot.pl", '--chip', 'TESTCHIP', '--marker', 'bad;command', '--dry-run');
	ok($rc != 0, 'an unsafe marker exits non-zero');
}
{
	my $rc = system("$^X", "$root/scripts/table_boot.pl", '--chip', 'TESTCHIP', '--boot-menu-keys', 'f9,bad;key', '--dry-run');
	ok($rc != 0, 'an unsafe boot-menu key exits non-zero');
}

# --- runbook and docs -------------------------------------------------------
like($road, qr/### Runbook — table boot, diagnosis and J kernel\/JawnOS install/, 'the roadmap carries the runbook');
like($road, qr/`Esc` Startup Menu, `F9` Boot Menu.*`F10` BIOS Setup/s, 'the firmware keys are recorded');
like($road, qr/Boot000E Manjaro/, 'the current Manjaro boot entry is recorded');
like($road, qr/Boot000C.*Boot000D USB/s, 'the USB boot entries are recorded');
like($road, qr/`F9` opens the HP boot menu/, 'the boot menu path is recorded');
like($road, qr/perl scripts\/table_boot\.pl --chip <chip> --marker .*--reboot.*--boot-menu-keys f9/s, 'the marker/reboot/menu command is recorded');
like($road, qr/perl scripts\/table_report_install\.pl --machine table/, 'the reporter install step is recorded');
like($road, qr/perl scripts\/jkeyboard\.pl --chip <chip> arm/, 'the arm step is recorded');
like($road, qr/return to Manjaro|Return to Manjaro/i, 'the return to Manjaro path is recorded');
like($road, qr/never type a LUKS passphrase/i, 'the runbook forbids passphrase storage/typing');
like($road, qr/perl\/kernel\/jawn-kernel\.efi/, 'the J EFI image step is recorded');
like($road, qr/desktop\/mkosi/, 'the JawnOS live image step is recorded');
like($road, qr/UART bridge/, 'the pre-OS console gap is recorded');
like($jk, qr/docs\/jkeyboard-roadmap\.md.*Runbook|Runbook.*docs\/jkeyboard-roadmap\.md/s, 'docs/j-kernel.md slice 8 points at the runbook');
like($jk, qr/F9\/Esc\/F10/, 'the j-kernel pointer names the boot keys');
like($bench, qr/## 9\. Pico 2 W HID and serial relay \(jkeyboard\)/, 'the bench checklist has the Pico HID section');
like($bench, qr/2e8a:f00c/, 'the bench checklist names the armed composite id');
like($bench, qr/`REL_WHEEL` only/, 'the bench checklist records the wheel check');
like($bench, qr/Table condition shows the boot id/, 'the bench checklist records the serial relay card');
like($bench, qr/not_armed/, 'the bench checklist records the unarmed refusal');

done_testing();
