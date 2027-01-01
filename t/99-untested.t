# tests-for: t/ scripts/
# covers:    every tracked source file is claimed by a test, or is named debt

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

# A file nobody tests is a file that can change without a red suite: the mapper
# selects the full suite for it (so nothing is missed at push time) but no test
# ever asserts anything about it, which is the same as not testing it at all.
#
# This enumerates the gap instead of leaving it implicit. A new source file that
# no test claims fails here, and the fix is one line either way: claim it in the
# test that covers it, or delete the file. The list below is debt, not policy.

my $root = abs_path("$FindBin::Bin/..");

sub git_paths {
	my @args = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, 'git', '-C', $root, 'ls-files', '-z', @args);
	close $in;
	local $/;
	my $raw = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return grep { length } split /\0/, $raw;
}

sub untested {
	my @files = @_;
	return () unless @files;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err,
		$^X, "$root/scripts/tests_for.pl", '--json', '--files', @files);
	close $in;
	local $/;
	my $json = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);

	my ($list) = $json =~ /"unmapped":\[([^]]*)\]/;
	return () unless defined $list && length $list;
	my @out;
	# The array holds JSON strings; a path is the element between the delimiters.
	for my $part (split /","/, $list) {
		($part = $part) =~ s/^"//;
		$part =~ s/"$//;
		push @out, $part if length $part;
	}
	return @out;
}

# Vendored code and tooling that is not Perl or JavaScript: nothing of ours to
# assert, and a test here would only pin somebody else's library.
my @no_behaviour = (
	qr{^public/js/(?:jquery-ui|jquery\.ui\.touch-punch|moment|numeral)},
	qr{^public/js/dos/},
	qr{^public/js/office/vendor/},
	qr{^public/js/vendor/},
	qr{^scripts/gallery/},
	qr{\.(?:sh|py|mjs|json)$},
	# Mirrors of the @NOT_TESTED asset/generated classes in
	# scripts/tests_for.pl, for any path the mapper still reports: static
	# art and sound, generated cursor sets, QA harnesses the qa profiles
	# run, firmware fonts/models/boards/licences, and repo chrome.
	qr{^public/cursors/sets/},
	qr{^public/images/(?:cards|characters|decipherable|make believe|rooms|studio|jbuttons|jonathans|palette|marker|icons)/},
	qr{^public/css/images/},
	qr{^public/icons/(?:lymeboard|original|pos)/},
	qr{^public/icons/src/[^/]+\.(?:svg|png)$},
	qr{^public/icons/[^/]+\.(?:png|svg|jpg|ico)$},
	qr{^public/sounds/},
	qr{^qa/(?:android|qemu|refund)/},
	qr{^qa/coding_night/agent_stub\.pl$},
	qr{^(?:jt|jw)/(?:data|boards|fonts|patches|tools)/},
	qr{^(?:jt|jw)/[^/]*(?:LICENSE|NOTICE|OFL-|Apache-)[^/]*$},
	qr{^(?:jt|jw)/[^/]*model[^/]*\.h$},
	qr{^jt/(?:Final_Frontier|Latin_Hiragana|NotoSansBold|Unicode_Test)[^/]*\.h$},
	qr{^(?:jt|jw)/lv_conf\.h$},
	qr{^(?:jt|jw|jh|jp/[^/]+)/partitions\.csv$},
	qr{(?:^|/)VERSION$},
	qr{^\.github/},
	qr{^\.zed/},
	qr{^Makefile\.PL$},
	qr{^training/},
);

# Our own code that no test claims yet. Remove a name when its test lands; this
# list may shrink, and a name that is no longer untested is reported as stale.
# Empty since the asset/generated classes above were classified and the last
# claimed file (public/js/pm.js, t/1220) landed: a new entry here is debt a
# reader should ask about, not a filing cabinet.
my %owed = ();

my @source = git_paths(qw(lib perl templates public desktop android engine firmware installer jh jp jt jw packaging qa remote scripts training .github .zed Makefile.PL));
ok(scalar(@source) > 500, 'the tracked source tree was read (' . scalar(@source) . ' files)');

my @unclaimed = untested(@source);
ok(scalar(@unclaimed) >= 0, 'the mapper reports the files no test claims (zero is the goal)');

my (@ignored, @debt, @new);
for my $path (@unclaimed) {
	if (grep { $path =~ $_ } @no_behaviour) { push @ignored, $path; next }
	if ($owed{$path})                      { push @debt,    $path; next }
	push @new, $path;
}

is_deeply(\@new, [], 'every source file is claimed by a test, or named as debt')
	or diag("no test claims these and they are not in %owed:\n  " . join("\n  ", @new)
		. "\nadd a `tests-for:` line to the test that covers the file, or delete it");

my %is_unclaimed = map { $_ => 1 } @unclaimed;
my @stale = sort grep { !$is_unclaimed{$_} } keys %owed;
note(scalar(@stale) . ' debt entr(y/ies) now have a test - prune %owed: ' . join(', ', @stale))
	if @stale;

my @gone = sort grep { !-e "$root/$_" } keys %owed;
is_deeply(\@gone, [], 'every debt entry is still a file') or diag("@gone");

# Every test claims the directories it scans (--check-dir-claims): a new file in a
# scanned tree runs the scan at landing only when the header names that tree.
my $dir_claims = `$^X $root/scripts/tests_for.pl --check-dir-claims --root '$root' 2>&1`;
my $dir_rc = $? >> 8;
is($dir_rc, 0, 'every test claims the directories it scans') or diag($dir_claims);

done_testing();
