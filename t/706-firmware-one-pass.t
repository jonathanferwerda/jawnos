# tests-for: scripts/stage_firmware.pl scripts/fw_bump.pl
# covers:    A firmware change takes its patch bump before the build, so one
#            build/stage serves both the branch and the landing. The lander's
#            fw_bump --sync keeps a patch the branch already bumped; the stage
#            command can now do that bump itself (--bump) and stay on one board
#            (--target). The bump must see an uncommitted edit, because the
#            agent bumps and stages before it commits.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();

sub run {
	my ($script, @args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub git {
	my ($dir, @args) = @_;
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, 'git', '-C', $dir, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout . $stderr);
}

my $tree = tempdir(CLEANUP => 1);
make_path("$tree/scripts", "$tree/jw/.pio/build/watch");
write_file("$tree/scripts/stage_firmware.pl", read_file("$root/scripts/stage_firmware.pl"));
write_file("$tree/scripts/fw_bump.pl", read_file("$root/scripts/fw_bump.pl"));
write_file("$tree/VERSION", "0.1.5\n");
write_file("$tree/jw/VERSION", "0.1.9\n");
write_file("$tree/jw/jw_01_globals.ino", "// watch\n");
write_file("$tree/jw/.pio/build/watch/firmware.bin", "watch build\n");

git($tree, 'init', '-q');
git($tree, 'config', 'user.email', 'qa-test@example.invalid');
git($tree, 'config', 'user.name', 'qa test');
git($tree, 'add', '.');
git($tree, 'commit', '-qm', 'base');

# --- the bump runs before the build, on an uncommitted edit ------------------
write_file("$tree/jw/jw_01_globals.ino", "// watch, edited\n");
my ($rc, $out, $err) = run("$tree/scripts/stage_firmware.pl",
	'--root', $tree, '--bump', '--from', 'HEAD', '--target', 'watch');
is($rc, 0, 'the one-pass bump+stage runs') or diag($err);
like($out, qr/watch .*v0\.1\.10/, 'the image is staged under the bumped version');
is(read_file("$tree/jw/VERSION"), "0.1.10\n", 'the patch moved before the build');

my $meta = JSON::PP->new->decode(scalar read_file("$tree/jw/build/watch/firmware.bin.json"));
is($meta->{'version'}, '0.1.10', 'the sidecar names the built version');
is(read_file("$tree/jw/build/watch/firmware.bin"), "watch build\n", 'and the build itself is staged');

# --- the lander keeps the branch's bump, so no second build ------------------
git($tree, 'add', '.');
git($tree, 'commit', '-qm', 'watch change, bumped before the build');
my ($src, $sout) = run("$tree/scripts/fw_bump.pl",
	'--root', $tree, '--sync', '--from', 'HEAD~1', '--house', '0.1.6');
is($src, 0, 'the landing sync runs') or diag($sout);
is(read_file("$tree/jw/VERSION"), "0.1.10\n", 'and does not bump it a second time');

done_testing();
