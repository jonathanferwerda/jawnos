# tests-for: scripts/mobile_build.pl
# covers:    mobile_build detects android/ changes on origin/working and ignores version bumps

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin ();
use Test::More;

my $script = "$FindBin::Bin/../scripts/mobile_build.pl";
my $tmp = tempdir(CLEANUP => 1);
my $root = "$tmp/repo";
my $origin = "$tmp/origin.git";
my $state_home = "$tmp/state";
make_path("$root/android/app/src/main/java/com/jawnos/app", $state_home);

sub spew {
	my ($path, $text) = @_;
	make_path($path =~ m{^(.*)/[^/]+$} ? $1 : '.');
	open(my $fh, '>', $path) or die "$path: $!\n";
	print $fh $text;
	close $fh;
}

sub git_root {
	my @cmd = @_;
	my $out = `cd "$root" && git @cmd 2>&1`;
	die "git @cmd: $out" if $? != 0;
	return $out;
}

spew("$root/android/app/build.gradle",
	"android {\n    defaultConfig {\n        versionCode 10\n        versionName \"1.2.3\"\n    }\n}\n");
spew("$root/android/app/src/main/java/com/jawnos/app/Demo.java", "class Demo {}\n");
spew("$root/android/app/src/main/assets/jawnrt.json", "{\"version\": \"1\"}\n");
spew("$root/android/AGENTS.md", "app docs\n");
system('git', 'init', '-q', '--bare', $origin) == 0 or die 'bare init failed';
&git_root('init', '-q', '-b', 'working');
&git_root('config', 'user.email', 'fixture@example.test');
&git_root('config', 'user.name', 'Test');
&git_root('config', 'commit.gpgsign', 'false');
&git_root('remote', 'add', 'origin', $origin);
&git_root('add', '-A');
&git_root('commit', '-qm', 'base');
&git_root('push', '-q', 'origin', 'HEAD:working');

sub dry_run {
	local $ENV{'XDG_STATE_HOME'} = $state_home;
	local $ENV{'JAWNOS_OLLAMA_URL'} = 'http://127.0.0.1:1/api/embed';
	my $out = `cd "$root" && perl "$script" --root "$root" --dry-run 2>&1`;
	return ($? >> 8, $out);
}

my ($rc, $out) = dry_run();
is($rc, 0, 'mobile_build --dry-run exits 0') or diag($out);
like($out, qr/engine inputs changed/, 'the engine inputs look new');
like($out, qr/app source changed \(([0-9a-f]{64})\)/, 'the app source hash is reported');
my ($hash1) = $out =~ /app source changed \(([0-9a-f]{64})\)/;
like($out, qr/dry-run: skipping app version commit\/land\/publish/,
	'and the dry run stops before build/land/publish');

# A version bump and its regenerated jawnrt.json pin must not change the app
# source hash (otherwise landing the automatic bump would trigger another
# build forever).
spew("$root/android/app/build.gradle",
	"android {\n    defaultConfig {\n        versionCode 11\n        versionName \"1.2.4\"\n    }\n}\n");
spew("$root/android/app/src/main/assets/jawnrt.json", "{\"version\": \"2\"}\n");
&git_root('add', 'android/app/build.gradle', 'android/app/src/main/assets/jawnrt.json');
&git_root('commit', '-qm', 'bump-version');
&git_root('push', '-q', 'origin', 'HEAD:working');
($rc, $out) = dry_run();
is($rc, 0, 'the version bump dry-run exits 0') or diag($out);
my ($hash2) = $out =~ /app source changed \(([0-9a-f]{64})\)/;
is($hash2, $hash1, 'a versionCode/versionName change and its jawnrt.json pin keep the app source hash');

# A real app source change does change it.
spew("$root/android/app/src/main/java/com/jawnos/app/Demo.java", "class Demo { int x = 1; }\n");
&git_root('add', 'android/app/src/main/java/com/jawnos/app/Demo.java');
&git_root('commit', '-qm', 'source-change');
&git_root('push', '-q', 'origin', 'HEAD:working');
($rc, $out) = dry_run();
is($rc, 0, 'the source-change dry-run exits 0') or diag($out);
my ($hash3) = $out =~ /app source changed \(([0-9a-f]{64})\)/;
isnt($hash3, $hash1, 'an app source change changes the app source hash');

done_testing();
