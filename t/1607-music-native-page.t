# tests-for: public/js/music.js t/fixtures/music-native-page-harness.js
# covers:    The page-half state machine of the native desktop picture, run
#            without Qt. The marked `// ---- the native picture (desktop
#            shell)` block is extracted from public/js/music.js and executed in
#            node against fake DOM, media, timers and the shell bridge. It
#            proves a failed/timed-out/missing-port/zero-rect show denies native
#            and asks for the MSE relay exactly once, the shell failure callback
#            accepts an object or a bare string and clears both classes, a
#            paused restore/seek does not show the window while resume does, a
#            changed stream id on the same sink port rebuilds the host, a native
#            state reply is consumed, and a dropped rect/behind frame is re-sent
#            by the poll heartbeat. t/535 covers the MSE overlay and t/1606
#            covers the source contract; this test does not repeat them.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP;
use JawnOSTest;

my $root = root();
my $js   = read_file("$root/public/js/music.js");

# The implementation is one marked region so a node harness can run exactly it.
# t/535 does the same for the MSE block; this is the native-picture sibling.
my ($native) = $js =~ m!(// ---- the native picture \(desktop shell\).*?)(?=// ---- the native video embed \(desktop shell\))!s;
ok(defined $native && length $native, 'the native-picture block is present and marked');
$native = '' unless defined $native;

# The block must carry the state-machine entry points the harness drives.
for my $fn (qw(
	musicNativeVideoShow musicNativeVideoHide musicNativeVideoFallback
	musicNativeVideoFailed musicNativeVideoStartError
	musicNativeVideoStateReply musicNativeVideoSync musicNativeVideoPoll
)) {
	like($native, qr/\bfunction \Q$fn\E\b/, "the native block defines $fn");
}

# The bridge entry points the shell calls are still exposed from the block.
like($native, qr/window\.musicNativeVideoFailed = musicNativeVideoFailed;/,
	'the shell failure callback is exposed');
like($native, qr/window\.musicNativeVideoClock = musicNativeVideoClock;/,
	'the native clock is exposed');

my $node = qx{command -v node 2>/dev/null};
chomp $node;

SKIP: {
	skip 'node is not installed', 1 unless $node;

	my $fixture = "$root/t/fixtures/music-native-page-harness.js";
	ok(-f $fixture, 'the native-page harness fixture is present');

	my $out = '';
	my $ok = open(my $fh, '-|', $node, $fixture, "$root/public/js/music.js");
	if ($ok) {
		local $/;
		$out = <$fh>;
		close $fh;
	}
	my $rc = $? >> 8;

	my $report = eval { JSON::PP->new->decode($out) };
	if (!$report || ref $report->{cases} ne 'ARRAY') {
		fail('the native-page harness returned its JSON report');
		diag("node exit $rc");
		diag($out);
		last SKIP;
	}

	my @cases = @{ $report->{cases} };
	cmp_ok(scalar @cases, '>=', 15, 'the harness ran the native state-machine cases');
	for my $case (@cases) {
		ok($case->{ok} ? 1 : 0, $case->{name});
		diag($case->{detail}) if !$case->{ok} && defined $case->{detail} && length $case->{detail};
	}
	is($rc, 0, 'the native-page harness exited cleanly');
}

done_testing();
