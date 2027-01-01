#!/usr/bin/perl
# tests-for: scripts/j_kernel_vm.pl scripts/j_kernel.pl docs/j-kernel.md
# covers:    the ks5 test VM runner: options, usage errors, dry-run sync,
#            upload and run commands, the ipconfig0 resolution plan, the
#            scenario modes (--seed-image, --blk-image, --handoff, --expect),
#            the --matrix plan and summary, and the "Test runner VM on ks5"
#            section in docs/j-kernel.md.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/j_kernel_vm.pl";
ok(-f $script, 'scripts/j_kernel_vm.pl exists');
my $src = read_file($script);
like($src, qr/#!\/usr\/bin\/perl\s*\n/, 'the runner has a perl shebang');
like($src, qr/host\s*=>\s*'ks5'/, 'the default Proxmox host is ks5');
like($src, qr/vmid\s*=>\s*104/, 'the default VM id is 104');
like($src, qr/vmuser\s*=>\s*'jawn'/, 'the default VM user is jawn');
like($src, qr/qm config/, 'the runner resolves the address from qm config');
like($src, qr/ipconfig0/, 'from the ipconfig0 line');
like($src, qr/ProxyJump/, 'it reaches the VM through ProxyJump on the host');
like($src, qr/j_kernel\.pl/, 'it runs scripts/j_kernel.pl in the VM');
like($src, qr/CARGO_TARGET_DIR/, 'with the VM rust toolchain and target dir');
like($src, qr/--dry-run/, 'dry-run is documented in the help');

my $perl = $^X;
my $help = `'$perl' '$script' --help 2>&1`;
is($? >> 8, 0, '--help exits 0');
like($help, qr/--selftest/, 'help names --selftest');
like($help, qr/--host NAME/, 'help names --host');
like($help, qr/--vmid N/, 'help names --vmid');
like($help, qr/--address ADDR/, 'help names --address');
like($help, qr/--no-sync/, 'help names --no-sync');
like($help, qr/--dry-run/, 'help names --dry-run');

my $bad = `'$perl' '$script' --not-an-option 2>&1`;
isnt($? >> 8, 0, 'an unknown option fails');

my $dry = `'$perl' '$script' --dry-run --address 198.51.100.10 2>&1`;
is($? >> 8, 0, 'dry-run with --address exits 0') or diag($dry);
like($dry, qr/^resolve: .*qm config 104/s, 'dry-run prints the resolve command without connecting', ) if $dry !~ /\Q198.51.100.10\E/;
like($dry, qr/^sync: .*tar .*kernel\/crates services scripts\/j_kernel\.pl.* \| ssh .*ProxyJump=ks5.*jawn\@198\.51\.100\.10/s, 'dry-run prints the sync command');
like($dry, qr/^run: ssh .*ProxyJump=ks5.*jawn\@198\.51\.100\.10.*cd jawnos.*CARGO_TARGET_DIR=.*j_kernel\.pl --selftest/sm, 'dry-run prints the selftest run command');

my $dry_run = `'$perl' '$script' --dry-run --address 198.51.100.10 --run --timeout 30 --no-sync --remote-dir jtest 2>&1`;
is($? >> 8, 0, 'dry-run with --run/--timeout/--no-sync exits 0') or diag($dry_run);
unlike($dry_run, qr/^sync: /m, '--no-sync omits the sync command');
like($dry_run, qr/j_kernel\.pl --run --timeout 30/, '--run and --timeout reach j_kernel.pl');
like($dry_run, qr/cd jtest/, '--remote-dir sets the remote working directory');

my $dry_resolve = `'$perl' '$script' --dry-run 2>&1`;
is($? >> 8, 0, 'dry-run without --address exits 0 without connecting') or diag($dry_resolve);
like($dry_resolve, qr/^resolve: .*qm config 104.*$/m, 'dry-run plans the qm config resolution');
like($dry_resolve, qr/jawn\@<vmbr1-address>/, 'the unresolved address is a placeholder');
unlike($dry_resolve, qr/^sync: .*198\./m, 'no real address is invented');

my $bad_vmid = `'$perl' '$script' --dry-run --address 198.51.100.10 --vmid 0 2>&1`;
isnt($? >> 8, 0, 'a zero VM id is refused');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/^## Test runner VM on ks5$/m, 'docs/j-kernel.md has the Test runner VM on ks5 section');
like($doc, qr/<a id="test-vm"><\/a>/, 'the test-vm anchor is present');
like($doc, qr/VM 104, `j-kernel-test`/, 'the docs name VM 104 j-kernel-test');
like($doc, qr/scripts\/j_kernel_vm\.pl/, 'the docs name the runner script');
like($doc, qr/vmbr1/, 'the docs describe the vmbr1 address');
like($doc, qr/x86_64-unknown-uefi/, 'the docs record the kernel Rust target on the VM');
like($doc, qr/passed=8 failed=0/, 'the docs record the smoke selftest result');
like($doc, qr/validates `--host`, `--vmuser`, `--address` and `--remote-dir` strictly/, 'the docs record the runner input validation');
like($doc, qr/runs tar and ssh list-form, never through a shell/, 'the docs record the list-form exec');

like($src, qr/valid_token/, 'the runner validates plain host/user/dir names');
like($src, qr/'kernel\/crates', 'services', 'scripts\/j_kernel\.pl'/, 'the sync carries kernel/crates, services (the net-service asm) and the runner');
like($src, qr/valid_address/, 'the runner validates addresses');
like($src, qr/exec \{ \$tar_argv->\[0\] \} \@\$tar_argv/, 'tar runs list-form in the sync and uploads');
unlike($src, qr/'sh',\s*'-c'/, 'the sync does not use sh -c shell interpolation');

for my $case (
	[ 'a host with shell metacharacters is refused', "--host 'ks5; id'" ],
	[ 'a host with a .. escape is refused', '--host ..ks5' ],
	[ 'a vmuser with a slash/whitespace is refused', "--vmuser 'jawn ../root'" ],
	[ 'an address with a shell metacharacter is refused', "--address '198.51.100.10; id'" ],
	[ 'an address with a .. escape is refused', '--address 198.51.100..10' ],
	[ 'a remote dir with a .. escape is refused', "--remote-dir '../etc'" ],
	[ 'an absolute remote dir is refused', "--remote-dir '/etc'" ],
	[ 'a remote dir with a leading dash is refused', '--remote-dir -rf .' ],
) {
	my ($label, $args) = @{$case};
	my $out = `'$perl' '$script' --dry-run --address 198.51.100.10 $args 2>&1`;
	isnt($? >> 8, 0, $label);
}

my $good = `'$perl' '$script' --dry-run --address 198.51.100.10 --host ks5 --vmuser jawn --remote-dir jawnos 2>&1`;
is($? >> 8, 0, 'plain host/user/dir values still pass validation') or diag($good);

# --- scenario modes, image uploads and the --matrix plan ---

my $dry_seed = `'$perl' '$script' --dry-run --address 198.51.100.10 --seed-image 2>&1`;
is($? >> 8, 0, 'dry-run with --seed-image exits 0') or diag($dry_seed);
like($dry_seed, qr/j_kernel\.pl --seed-image --timeout 60"/, '--seed-image reaches j_kernel.pl with the VM default timeout');

my $dry_blk = `'$perl' '$script' --dry-run --address 198.51.100.10 --blk-image 2>&1`;
is($? >> 8, 0, 'dry-run with a bare --blk-image exits 0') or diag($dry_blk);
like($dry_blk, qr/j_kernel\.pl --blk-image --timeout 60"/, 'a bare --blk-image reaches j_kernel.pl without a file');
unlike($dry_blk, qr/^upload: /m, 'a bare --blk-image uploads nothing');

my $img_dir = tempdir(CLEANUP => 1);
my $blk_img = "$img_dir/state.img";
my $slot_img = "$img_dir/slot.img";
for my $pair ([ $blk_img, 'JSTATE1' ], [ $slot_img, 'JRELOAD1' ]) {
	open my $fh, '>:raw', $pair->[0] or die "write $pair->[0]: $!";
	print $fh $pair->[1] . ("\0" x 128);
	close $fh;
}

my $dry_blk_file = `'$perl' '$script' --dry-run --address 198.51.100.10 --blk-image '$blk_img' 2>&1`;
is($? >> 8, 0, 'dry-run with --blk-image FILE exits 0') or diag($dry_blk_file);
like($dry_blk_file, qr/^upload: tar -C '\Q$img_dir\E' -cf - 'state\.img' \| ssh .*ProxyJump=ks5.*jawn\@198\.51\.100\.10.*j-input/sm,
	'dry-run plans the state image upload into j-input');
like($dry_blk_file, qr/j_kernel\.pl --blk-image j-input\/state\.img --timeout 60"/,
	'--blk-image FILE passes the uploaded remote path to j_kernel.pl');

my $dry_handoff = `'$perl' '$script' --dry-run --address 198.51.100.10 --handoff '$slot_img' --expect refused --timeout 30 2>&1`;
is($? >> 8, 0, 'dry-run with --handoff FILE --expect exits 0') or diag($dry_handoff);
like($dry_handoff, qr/^upload: tar -C '\Q$img_dir\E' -cf - 'slot\.img' \| ssh /sm, 'dry-run plans the slot image upload');
like($dry_handoff, qr/j_kernel\.pl --handoff j-input\/slot\.img --expect refused --timeout 30"/,
	'--handoff FILE --expect --timeout pass through to j_kernel.pl');

my $dry_matrix = `'$perl' '$script' --dry-run --address 198.51.100.10 --matrix 2>&1`;
is($? >> 8, 0, 'dry-run with --matrix exits 0') or diag($dry_matrix);
like($dry_matrix, qr/^matrix: plan: selftest, run, seed-image$/m, 'bare --matrix plans selftest, run and seed-image only');
like($dry_matrix, qr/^matrix: selftest: ssh .*j_kernel\.pl --selftest --timeout 60"/sm, 'matrix plans selftest');
like($dry_matrix, qr/^matrix: run: ssh .*j_kernel\.pl --run --timeout 60"/sm, 'matrix plans run');
like($dry_matrix, qr/^matrix: seed-image: ssh .*j_kernel\.pl --seed-image --timeout 60"/sm, 'matrix plans seed-image');
unlike($dry_matrix, qr/^upload: /m, 'bare --matrix uploads nothing');

my $dry_full = `'$perl' '$script' --dry-run --address 198.51.100.10 --matrix --blk-image '$blk_img' --handoff '$slot_img' --expect ready --timeout 25 2>&1`;
is($? >> 8, 0, 'dry-run with a full --matrix exits 0') or diag($dry_full);
like($dry_full, qr/^matrix: plan: selftest, run, seed-image, blk-image, handoff$/m,
	'--matrix adds blk-image and handoff when their paths are given');
like($dry_full, qr/^matrix: blk-image: ssh .*j_kernel\.pl --blk-image j-input\/state\.img --timeout 25"/sm,
	'matrix passes the uploaded state image to --blk-image');
like($dry_full, qr/^matrix: handoff: ssh .*j_kernel\.pl --handoff j-input\/slot\.img --expect ready --timeout 25"/sm,
	'matrix passes the uploaded slot image and --expect to --handoff');
like($dry_full, qr/^upload: .*'state\.img' \| ssh /m, 'matrix uploads the state image');
like($dry_full, qr/^upload: .*'slot\.img' \| ssh /m, 'matrix uploads the slot image');

like($help, qr/--seed-image/, 'help names --seed-image');
like($help, qr/--blk-image \[FILE\]/, 'help names --blk-image [FILE]');
like($help, qr/--handoff FILE/, 'help names --handoff FILE');
like($help, qr/--expect OUTCOME/, 'help names --expect');
like($help, qr/--matrix/, 'help names --matrix');
like($help, qr/--drivers/, 'help names --drivers');
like($help, qr/--timeout N\s+pass --timeout N to scripts\/j_kernel\.pl \(default 60 in the VM\)/, 'help names the VM default timeout');

like($src, qr/sub safe_flag_arg \{/, 'the runner validates every flag before passing it through');
like($src, qr/sub tar_pipe \{/, 'uploads share the list-form tar-over-ssh pipe');
like($src, qr/matrix: plan:/, 'the dry-run prints the matrix plan');
like($src, qr/scenarios passed/, 'the matrix prints a pass/fail summary');

my $krunner = read_file("$root/scripts/j_kernel.pl");
like($krunner, qr/\$blk_file = shift \@ARGV/, 'j_kernel.pl takes an optional FILE after --blk-image');
like($krunner, qr/handoff_path\(\$blk_file, '--blk-image'\)/, 'the --blk-image FILE is validated like --handoff');

my $sub_dir = "$img_dir/sub";
mkdir $sub_dir or die "mkdir $sub_dir: $!";
{
	open my $fh, '>:raw', "$sub_dir/state.img" or die "write sub state.img: $!";
	print $fh 'JSTATE1' . ("\0" x 128);
	close $fh;
}
for my $case (
	[ 'a missing --handoff file is refused', "--handoff '$img_dir/missing.img'" ],
	[ 'a --handoff path with a .. escape is refused', '--handoff ../slot.img' ],
	[ 'a --handoff path with a shell metacharacter is refused', "--handoff '$img_dir/slot;id.img'" ],
	[ 'a missing --blk-image file is refused', "--blk-image '$img_dir/missing.img'" ],
	[ 'two uploaded images with the same basename are refused', "--blk-image '$blk_img' --handoff '$sub_dir/state.img'" ],
	[ 'an unknown --expect is refused', "--handoff '$slot_img' --expect maybe" ],
	[ '--expect without --handoff is refused', '--expect ready' ],
) {
	my ($label, $args) = @{$case};
	my $out = `'$perl' '$script' --dry-run --address 198.51.100.10 $args 2>&1`;
	isnt($? >> 8, 0, $label);
}

# A fake ssh on PATH proves the --matrix summary and its exit code without a VM.
my $fakebin = tempdir(CLEANUP => 1);
my $fake_ssh = "$fakebin/ssh";
open my $fssh, '>', $fake_ssh or die "write fake ssh: $!";
print $fssh <<'FAKESSH';
#!/bin/sh
last=""
for a in "$@"; do last="$a"; done
case "$last" in
  *"scripts/j_kernel.pl"*)
    if [ -n "$FAKE_SSH_FAIL_RUN" ]; then
      case "$last" in *"--run --timeout"*) echo "J: boot"; exit 4 ;; esac
    fi
    echo "J: selftest done"
    exit 0
    ;;
esac
cat >/dev/null 2>&1
exit 0
FAKESSH
close $fssh;
chmod 0755, $fake_ssh;
my $env_path = "$fakebin:$ENV{'PATH'}";

my $live_ok = `PATH='$env_path' '$perl' '$script' --address 198.51.100.10 --matrix 2>&1`;
is($? >> 8, 0, '--matrix exits 0 when every scenario passes') or diag($live_ok);
like($live_ok, qr/^matrix: selftest ok$/m, 'matrix reports the selftest scenario');
like($live_ok, qr/^matrix: run ok$/m, 'matrix reports the run scenario');
like($live_ok, qr/^matrix: seed-image ok$/m, 'matrix reports the seed-image scenario');
like($live_ok, qr/^matrix: 3\/3 scenarios passed$/m, 'matrix prints the all-pass summary');

my $live_fail = `FAKE_SSH_FAIL_RUN=1 PATH='$env_path' '$perl' '$script' --address 198.51.100.10 --matrix 2>&1`;
isnt($? >> 8, 0, '--matrix exits non-zero when a scenario fails');
like($live_fail, qr/^matrix: selftest ok$/m, 'the passing scenarios still pass');
like($live_fail, qr/^matrix: run FAILED \(exit 4\)$/m, 'the failing scenario is reported with its exit code');
like($live_fail, qr/^matrix: seed-image ok$/m, 'later scenarios still run after a failure');
like($live_fail, qr/^matrix: 2\/3 scenarios passed$/m, 'matrix prints the pass/fail summary');
like($live_fail, qr/^matrix: failed: run$/m, 'matrix names the failed scenarios');

my $single_fail = `FAKE_SSH_FAIL_RUN=1 PATH='$env_path' '$perl' '$script' --address 198.51.100.10 --run 2>&1`;
is($? >> 8, 4, 'a single failing scenario returns the remote exit code');

done_testing();
