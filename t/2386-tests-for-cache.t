#!/usr/bin/perl
# tests-for: scripts/tests_for.pl
# covers:    the tests_for.pl header-index cache under <git-common-dir>/jawnos-cache -
#            written on the first run and reused, rebuilt when a t/*.t file changes
#            or is added, and ignored when it is corrupt or carries a blessed object

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Digest::SHA qw(sha1_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Storable qw(nstore retrieve);
use Symbol qw(gensym);
use Test::More;
use Time::HiRes ();

my $src_root = abs_path("$FindBin::Bin/..");
my $script   = "$src_root/scripts/tests_for.pl";

sub sh {
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my @cmd = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o . $e);
}

sub git { my ($dir, @a) = @_; return sh('git', '-C', $dir, @a); }

sub run_tests_for {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, "$dir/scripts/tests_for.pl", @args);
	chdir($old);
	return ($code, $out);
}

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/t", "$repo/lib");
copy($script, "$repo/scripts/tests_for.pl") or die "copy tests_for.pl: $!";
chmod 0755, "$repo/scripts/tests_for.pl";
write_file("$repo/t/one.t", "#!/usr/bin/perl\n# tests-for: lib/alpha.pm\nuse Test::More;\nok(1);\ndone_testing();\n");
write_file("$repo/t/two.t", "#!/usr/bin/perl\n# tests-for: lib/beta.pm\nuse Test::More;\nok(1);\ndone_testing();\n");
write_file("$repo/lib/alpha.pm", "package alpha;\n1;\n");
write_file("$repo/lib/beta.pm", "package beta;\n1;\n");
is((sh('git', '-C', $repo, 'init', '-q', '-b', 'working'))[0], 0, 'fixture repo initialised');
git($repo, 'config', 'user.email', 'test@example.com');
git($repo, 'config', 'user.name', 'tests_for cache test');
git($repo, 'add', '.');
is((git($repo, 'commit', '-q', '-m', 'base'))[0], 0, 'fixture committed');

sub sel {
	my ($dir, @files) = @_;
	my ($code, $out) = run_tests_for($dir, '--files', @files, '--json');
	my $doc = (split /\n/, $out)[-1] // '';
	my $j = eval { JSON::PP->new->utf8->decode($doc) };
	return ($code, ref $j eq 'HASH' ? $j : {});
}

my ($code, $sel) = sel($repo, 'lib/alpha.pm');
is($code, 0, 'cold selection succeeds');
is_deeply($sel->{'tests'}, ['t/one.t'], 'cold selection picks the claiming test');
my @cache = glob("$repo/.git/jawnos-cache/tests-for-*.sto");
is(scalar(@cache), 1, 'header cache written under the git common dir');

($code, $sel) = sel($repo, 'lib/beta.pm');
is($code, 0, 'warm selection succeeds');
is_deeply($sel->{'tests'}, ['t/two.t'], 'warm selection reads the cached index');

# a bulk selection (>24 paths) scans the test bodies through @test_files, which
# a cache hit must restore from the cached names
write_file("$repo/t/pads.t", "#!/usr/bin/perl\n# tests-for: lib/pad*.pm\nuse Test::More;\nok(1);\ndone_testing();\n");
write_file("$repo/lib/gamma.pm", "package gamma;\n1;\n");
write_file("$repo/t/body.t", "#!/usr/bin/perl\n# covers: mentions a path without a header claim\n# see lib/gamma.pm for the fixture\nuse Test::More;\nok(1);\ndone_testing();\n");
for my $i (0 .. 23) { write_file("$repo/lib/pad$i.pm", "package pad$i;\n1;\n") }
my @bulk = ('lib/gamma.pm', map { "lib/pad$_.pm" } 0 .. 23);
($code, $sel) = sel($repo, @bulk);
($code, $sel) = sel($repo, @bulk);
is($code, 0, 'a bulk selection over a warm cache succeeds');
ok((grep { $_ eq 't/body.t' } @{ $sel->{'tests'} || [] }),
	'a body-only claim survives the cached header index');
ok((grep { $_ eq 't/pads.t' } @{ $sel->{'tests'} || [] }), 'and the header claim is selected');
is($sel->{'full'}, 0, 'without forcing the full suite');

write_file("$repo/t/one.t", "#!/usr/bin/perl\n# tests-for: lib/alpha.pm lib/beta.pm\nuse Test::More;\nok(1);\ndone_testing();\n");
($code, $sel) = sel($repo, 'lib/beta.pm');
is_deeply($sel->{'tests'}, ['t/one.t', 't/two.t'], 'an edited test header is seen despite the cache');

write_file("$repo/t/three.t", "#!/usr/bin/perl\n# tests-for: lib/alpha.pm\nuse Test::More;\nok(1);\ndone_testing();\n");
($code, $sel) = sel($repo, 'lib/alpha.pm');
is_deeply($sel->{'tests'}, ['t/one.t', 't/three.t'], 'a new test file joins the cached index');

my $cpath = (glob("$repo/.git/jawnos-cache/tests-for-*.sto"))[0];
write_file($cpath, "not a storable cache");
($code, $sel) = sel($repo, 'lib/alpha.pm');
is($code, 0, 'a corrupt header cache does not break selection');
is_deeply($sel->{'tests'}, ['t/one.t', 't/three.t'], 'and is rebuilt from the test headers');

{
	my $src = read_file("$repo/scripts/tests_for.pl");
	my $ver = sha1_hex($src);
	my %sigs;
	for my $f (sort glob("$repo/t/*.t")) {
		my @st = Time::HiRes::stat($f);
		(my $rel = $f) =~ s{^\Q$repo\E/+}{};
		$sigs{$rel} = sprintf('%.6f:%d:%d', $st[9], $st[7], $st[1]);
	}
	nstore({ version => $ver, root => $repo, sigs => \%sigs,
		rows => [ [ 't/one.t', 'lib/alpha.pm', '', 0, bless({}, 'Foreign::Thing') ] ] }, $cpath);
	($code, $sel) = sel($repo, 'lib/alpha.pm');
	is($code, 0, 'selection ignores an object-carrying cache');
	is_deeply($sel->{'tests'}, ['t/one.t', 't/three.t'], 'and decodes the headers as plain data');
	my $back = eval { retrieve($cpath) };
	my $row = ref $back eq 'HASH' && ref $back->{'rows'} eq 'ARRAY' ? $back->{'rows'}[0] : undef;
	ok(!(ref $row eq 'ARRAY' && ref $row->[4]), 'the rebuilt cache carries no blessed object');
}

unlink $cpath;
($code, $sel) = sel($repo, 'lib/one-not-here.pm');
is($code, 0, 'a miss with no cache still exits 0');
ok(-f $cpath || scalar(glob("$repo/.git/jawnos-cache/tests-for-*.sto")), 'cache written again');

done_testing();
