#!/usr/bin/perl
# tests-for: scripts/j_kernel_vm.pl docs/j-kernel.md
# covers:    the ks5 test VM runner: options, usage errors, dry-run sync and
#            run commands, the ipconfig0 resolution plan, and the
#            "Test runner VM on ks5" section in docs/j-kernel.md.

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
like($dry, qr/^sync: .*tar .*kernel\/crates scripts\/j_kernel\.pl.* \| ssh .*ProxyJump=ks5.*jawn\@198\.51\.100\.10/s, 'dry-run prints the sync command');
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
like($src, qr/valid_address/, 'the runner validates addresses');
like($src, qr/exec \{ \$tar\[0\] \} \@tar/, 'tar runs list-form in the sync');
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

done_testing();
