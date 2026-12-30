# tests-for: scripts/app_build.pl
# covers:    app_build.pl links the gitignored build inputs from the primary checkout into a worktree

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin ();
use Test::More;

my $tmp = tempdir(CLEANUP => 1);
my $primary = "$tmp/jawnos";
my $wt = "$tmp/wt";
my $sdk = "$tmp/sdk";
make_path("$primary/scripts", "$primary/android/app/libs", "$primary/releases/native-bins", $sdk);

sub spew {
	my ($path, $text) = @_;
	make_path(dirname($path));
	open(my $fh, '>', $path) or die "$path: $!\n";
	print $fh $text;
	close $fh;
}

my $script = "$FindBin::Bin/../scripts/app_build.pl";
open(my $in, '<', $script) or die "$script: $!\n";
my $source = do { local $/; <$in> };
close $in;
spew("$primary/scripts/app_build.pl", $source);
spew("$primary/android/app/build.gradle",
	"android {\n    defaultConfig {\n        versionCode 10\n        versionName \"1.2.3\"\n    }\n}\n");
sub git {
	my @cmd = @_;
	my $out = `cd "$primary" && git @cmd 2>&1`;
	die "git @cmd: $out" if $? != 0;
	return $out;
}
&git('init -q');
&git('config user.email fixture@example.test');
&git('config user.name Test');
&git('config commit.gpgsign false');
&git('add -A');
&git('commit -qm base');
spew("$primary/android/keystore.properties", "storeFile=/tmp/fake.jks\n");
spew("$primary/android/app/libs/libtailscale.aar", "aar\n");
spew("$primary/releases/native-bins/runtime-bins.txt", "core\tbin/perl\tfile\n");
my $worktree_out = `cd "$primary" && git worktree add -q "$wt" HEAD 2>&1`;
is($? >> 8, 0, 'a linked worktree is created') or diag($worktree_out);

my $out = `cd "$wt" && ANDROID_SDK_ROOT="$sdk" perl scripts/app_build.pl --no-build --debug 2>&1`;
is($? >> 8, 0, 'app_build --no-build runs in the worktree') or diag($out);

ok(-l "$wt/android/keystore.properties", 'keystore.properties is linked into the worktree');
is(abs_path("$wt/android/keystore.properties"), abs_path("$primary/android/keystore.properties"),
	'and points at the primary keystore properties');
ok(-l "$wt/android/app/libs/libtailscale.aar", 'libtailscale.aar is linked into the worktree');
is(abs_path("$wt/android/app/libs/libtailscale.aar"), abs_path("$primary/android/app/libs/libtailscale.aar"),
	'and points at the primary AAR');
ok(-l "$wt/releases/native-bins", 'releases/native-bins is linked into the worktree');
is(abs_path("$wt/releases/native-bins"), abs_path("$primary/releases/native-bins"),
	'and points at the primary native bins');

open(my $g, '<', "$wt/android/app/build.gradle") or die $!;
my $gradle = do { local $/; <$g> };
close $g;
like($gradle, qr/versionCode 11\b/, 'the worktree build.gradle is bumped');
like($gradle, qr/versionName "1\.2\.4"/, 'and its versionName is bumped');
ok(-f "$wt/android/local.properties", 'local.properties is written in the worktree');

done_testing();
