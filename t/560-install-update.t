# tests-for: scripts/install_update.pl installer/targets.json docs/install-updates.md
# covers:    One update surface per install method (windows, linux, mkosi, gou,
#            android, docker): the registry carries a check and a build step for
#            every target, the offline report names what is behind, the plan
#            dispatches the Windows workflow and the Android runtime builder,
#            and --build without --yes executes nothing.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP ();
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/install_update.pl";
my $registry_path = "$root/installer/targets.json";

ok(-f $script, 'the update runner exists');
ok(-f $registry_path, 'the target registry exists');
like(slurp($script), qr/'-sSL'/, 'the feed check follows the GitHub release redirect');

# The core archives (and the full core the native bins come from) must rewrite
# the old Termux prefix, or the APK's sshd embeds a shell path the app cannot run.
my $registry = slurp($registry_path);
foreach my $label ('arm64 core', 'x86_64 core', 'full core') {
	my ($step) = $registry =~ /"label":\s*"\Q$label\E"([\s\S]*?)"label"\s*:/;
	ok(defined $step, "the $label build step is readable");
	like($step // '', qr/--rewrite-prefix[\s\S]*?com\.termux\/files=.*?com\.jawnos\/files/,
		"$label rewrites the Termux prefix in the runtime");
}

# arm64 and x86_64 ELF files cannot share one staged prefix: the x86_64 core
# must read its own, or it would ship the arm64 binaries under an x86 name.
my ($x86_step) = $registry =~ /"label":\s*"x86_64 core"([\s\S]*?)"label"\s*:/;
like($x86_step // '', qr/"--from",\s*"\{\{x86_prefix\}\}"/,
	'the x86_64 core is packed from its own prefix');
like($x86_step // '', qr/"needs":\s*\[\s*"x86_prefix"\s*\]/,
	'the x86_64 core step requires --x86-prefix');
like(slurp($script), qr/'x86-prefix=s'/, 'the runner accepts --x86-prefix');

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub spew {
	my ($path, $text, $mode) = @_;
	make_path(dirname($path));
	open(my $fh, '>', $path) or die "write $path: $!\n";
	print {$fh} $text;
	close $fh;
	chmod($mode, $path) if defined $mode;
}

sub run_iu {
	my (@args) = @_;
	my $command = join ' ', map { "'$_'" } ($^X, $script, @args);
	my $out = qx{$command 2>&1};
	return ($? >> 8, $out);
}

sub decode_json {
	my ($text) = @_;
	my $data = eval { JSON::PP->new->decode($text) };
	return $data;
}

my @all = qw(android docker gou linux mkosi windows);

# --- the registry covers every install method --------------------------------

my $reg = decode_json(slurp($registry_path));
ok(ref $reg eq 'HASH' && ref $reg->{targets} eq 'ARRAY', 'the registry is a JSON object with targets');
is_deeply([sort map { $_->{name} } @{ $reg->{targets} }], [sort @all],
	'the six install methods are present');
for my $target (@{ $reg->{targets} }) {
	ok(@{ $target->{checks} || [] } > 0, "$target->{name} has a freshness check");
	ok(@{ $target->{build} || [] } > 0, "$target->{name} has a build step");
	ok(@{ $target->{publish} || [] } > 0, "$target->{name} has a publish step");
}

# --- the plan is the runbook ------------------------------------------------

my ($code, $out) = run_iu('--plan', '--json', '--root', $root);
is($code, 0, 'the plan exits 0') or diag($out);
my $plan = decode_json($out);
is_deeply([sort @{ $plan->{targets} || [] }], [sort @all], 'the plan names every target');

my ($win) = grep {
	($_->{target} || '') eq 'windows'
		&& ($_->{command} || '') =~ /gh workflow run windows-release\.yml/
} @{ $plan->{rows} || [] };
ok($win, 'the Windows plan dispatches the windows-release workflow');

my ($android) = grep {
	($_->{target} || '') eq 'android'
		&& ($_->{command} || '') =~ /runtime_build\.pl/
} @{ $plan->{rows} || [] };
ok($android, 'the Android plan invokes the runtime builder');

# --- a fixture tree: every check resolves offline ---------------------------

my $tmp = tempdir(CLEANUP => 1);
my $app = "$tmp/app";
make_path("$tmp/installer", "$tmp/releases", "$tmp/server",
	"$tmp/packaging/out", "$tmp/packaging/aur",
	"$tmp/desktop/mkosi/output", "$tmp/scripts",
	"$app/app/src/main/assets", "$app/tools");

spew("$tmp/VERSION", "0.1.10\n");
spew("$tmp/installer/targets.json", slurp($registry_path));
spew("$tmp/releases/windows_release.json", '{"version":"0.1.9"}' . "\n");
spew("$tmp/releases/desktop_release.json", '{"version":"0.1.9"}' . "\n");
spew("$tmp/releases/gou-0.1.9.img.zst", "image\n");
spew("$tmp/releases/jawnrt-aarch64-0.1.10.zip.json", '{"built":1796584148}' . "\n");
spew("$tmp/packaging/out/jawnos_0.1.9-1_all.deb", "deb\n");
spew("$tmp/packaging/aur/PKGBUILD", "pkgver=0.1.9\npkgrel=1\n");
spew("$tmp/packaging/render_deps.pl", "#!/usr/bin/perl\nprint \"ok\\n\"; exit 0;\n", 0755);
spew("$tmp/scripts/gou_image_build.sh", "TAILSCALE_VERSION=\"\${TAILSCALE_VERSION:-1.106.4}\"\n");
spew("$tmp/server/downloads.json", '{"app":{"versionName":"0.118.9"}}' . "\n");
spew("$app/app/build.gradle", "versionName \"0.118.9\"\n");
spew("$app/app/src/main/assets/jawnrt.json", JSON::PP->new->canonical->encode({
	abi => {
		aarch64 => { file => 'jawnrt-aarch64-0.1.10.zip', version => '0.1.10' },
		x86_64  => { file => 'jawnrt-x86_64-0.1.10.zip',  version => '0.1.10' },
	},
	parts => { aarch64 => {}, x86_64 => {} },
}) . "\n");
spew("$app/tools/build_tailscale_aar.sh", "TAG=\"\${TAILSCALE_ANDROID_TAG:-1.106.4-tag}\"\n");

my ($check_code, $check_out) = run_iu('--check', '--no-network', '--json', '--no-fail',
	'--root', $tmp, '--app-repo', $app,
	'--target', 'android,windows,linux,mkosi,gou');
is($check_code, 0, 'the fixture check exits 0 with --no-fail') or diag($check_out);
my $check = decode_json($check_out);
my %row = map { ($_->{target} . '|' . ($_->{label} || '')) => $_ } @{ $check->{rows} || [] };

is($row{'windows|Windows installer vs VERSION'}{status}, 'outdated',
	'Windows 0.1.9 is behind VERSION 0.1.10');
is($row{'linux|Linux .deb vs VERSION'}{status}, 'outdated',
	'the staged .deb is behind');
is($row{'linux|AUR pkgver vs VERSION'}{status}, 'outdated',
	'the AUR pkgver is behind');
is($row{'linux|packaging manifest'}{status}, 'ok',
	'the dependency check runs');
is($row{'mkosi|Desktop image vs VERSION'}{status}, 'outdated',
	'the desktop feed is behind');
is($row{'android|Android app vs source'}{status}, 'current',
	'the app feed matches the app source');
is($row{'android|arm64 vs x86_64 runtime'}{status}, 'current',
	'both runtimes carry the same version');
is($row{'android|libtailscale pin'}{status}, 'unknown',
	'the Tailscale check needs the network');
is($row{'android|runtime vs Termux stable'}{status}, 'unknown',
	'the Termux check needs the network');
is($row{'gou|gou image staged'}{status}, 'built',
	'a staged gou image is reported');

# A stale target is a non-zero check without --no-fail.
($check_code, $check_out) = run_iu('--check', '--no-network', '--json', '--root', $tmp,
	'--app-repo', $app, '--target', 'windows');
is($check_code, 1, 'an outdated target exits 1');
my $one = decode_json($check_out);
is($one->{rows}[0]{status}, 'outdated', 'and the row says outdated');

# An empty staged-glob is missing, not a crash (the .deb was unlinked).
unlink("$tmp/packaging/out/jawnos_0.1.9-1_all.deb");
my ($gone_code, $gone_out) = run_iu('--check', '--no-network', '--json', '--no-fail',
	'--root', $tmp, '--app-repo', $app, '--target', 'linux');
is($gone_code, 0, 'a check with no staged .deb still succeeds') or diag($gone_out);
my $gone = decode_json($gone_out);
my ($deb_row) = grep { ($_->{label} || '') eq 'Linux .deb vs VERSION' } @{ $gone->{rows} || [] };
is($deb_row->{status}, 'missing', 'an absent staged .deb is missing, not a crash');

# --build without --yes is a plan: nothing is executed or written.
my ($build_code, $build_out) = run_iu('--build', '--root', $tmp, '--app-repo', $app,
	'--target', 'linux');
is($build_code, 0, 'build without --yes exits 0') or diag($build_out);
like($build_out, qr/dry-run/, 'and says dry-run');
ok(!-e "$tmp/packaging/out/jawnos_0.1.10-1_all.deb", 'and writes no package');

done_testing();
