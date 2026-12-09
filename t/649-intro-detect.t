# tests-for: scripts/intro_detect.pl
# suite: slots 2
# covers:    finding the repeated opening-title audio a season's episodes share.
#            Two ~30s clips carry an 8s passage from one song at 2s and 12s,
#            with different music around it; the detector must report each clip's
#            window within a second of the true shared passage. Also pins the
#            no-intro, single-file, sealed-file, bad-usage and no-tools answers.
#
# The fixtures are assembled with ffmpeg from tracks already tracked under
# public/sounds. Synthetic lavfi tones (sine/chirp/chord/noise) fingerprint too
# alike under ffmpeg's chromaprint muxer to tell "same passage" from "different
# passage" at the Hamming threshold this detector uses, so real music is the
# reliable source here. That also matches the detector's real job.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

sub has_cmd {
	my $name = shift;
	for my $dir (split /:/, $ENV{PATH} // '') {
		next unless length $dir;
		return 1 if -x "$dir/$name";
	}
	return 0;
}

sub ffmpeg_muxer {
	my ($cmd) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $cmd, '-hide_banner', '-muxers');
	close $in;
	local $/;
	my $text = <$out> // '';
	<$err>;
	waitpid($pid, 0);
	return $text;
}

my $ffmpeg = has_cmd('ffmpeg');
my $fpcalc = has_cmd('fpcalc');
plan skip_all => 'ffmpeg is required to build the fixture clips' unless $ffmpeg;
plan skip_all => 'no chromaprint support (need fpcalc or the ffmpeg chromaprint muxer)'
	unless $fpcalc || ($ffmpeg && ffmpeg_muxer('ffmpeg') =~ /chromaprint/);

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/intro_detect.pl";
my $hero   = "$root/public/sounds/alarms/the-hero-always-gets-the-squirrel.mp3";
my $bros   = "$root/public/sounds/alarms/bros-and-monks.mp3";
my $gel    = "$root/public/sounds/alarms/music-to-gel-your-hair-to.mp3";
plan skip_all => 'fixture music is missing' unless -f $hero && -f $bros && -f $gel;

my $tmp = tempdir(CLEANUP => 1);

sub build {
	my @args = @_;
	system('ffmpeg', '-v', 'error', @args);
	my $rc = $? >> 8;
	BAIL_OUT("ffmpeg failed ($rc): @args") if $rc;
}

sub run_script {
	my @args = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub decode {
	my $text = shift;
	my $doc = eval { JSON::PP->new->decode($text) };
	return $doc;
}

# --- fixtures ---------------------------------------------------------------
# A: hero 0-2, gel 0-8 (shared, starts at 2s), hero 2-22
# B: bros 0-12, gel 0-8 (shared, starts at 12s), bros 12-22
make_path("$tmp/pos/a", "$tmp/pos/b", "$tmp/neg", "$tmp/one", "$tmp/seal");
build(
	'-i', $hero, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:2,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:8,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=2:22,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/pos/a/ep1.mp4",
);
build(
	'-i', $bros, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:12,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:8,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=12:22,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/pos/b/ep2.mp4",
);
# two unrelated songs: no shared intro
build('-i', $hero, '-t', '30', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/neg/a.mp4");
build('-i', $bros, '-t', '30', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/neg/b.mp4");
copy("$tmp/pos/a/ep1.mp4", "$tmp/one/only.mp4");
copy("$tmp/pos/a/ep1.mp4", "$tmp/seal/sealed.enc");

# --- the shared passage is found at its offset in each clip ------------------
{
	my ($rc, $out) = run_script('--json', '--min', '5', "$tmp/pos");
	is($rc, 0, 'a run with an intro exits 0');
	my $doc = decode($out);
	ok($doc, 'the report is JSON') or diag($out);
	is($doc->{ok}, 1, 'ok is 1');
	is(scalar @{ $doc->{episodes} || [] }, 2, 'one window per episode');
	ok(defined $doc->{series}, 'a series median is reported');

	my ($e1) = grep { $_->{file} =~ m{/a/ep1\.mp4$} } @{ $doc->{episodes} };
	my ($e2) = grep { $_->{file} =~ m{/b/ep2\.mp4$} } @{ $doc->{episodes} };
	ok($e1 && $e2, 'both clips are reported');
	if ($e1 && $e2) {
		cmp_ok(abs($e1->{start} - 2),  '<=', 1, 'episode 1 starts at the shared passage');
		cmp_ok(abs($e1->{end}   - 10), '<=', 1, 'episode 1 ends at the shared passage');
		cmp_ok(abs($e2->{start} - 12), '<=', 1, 'episode 2 starts at the shared passage');
		cmp_ok(abs($e2->{end}   - 20), '<=', 1, 'episode 2 ends at the shared passage');
	}
}

# --- a short opening is found at the default minimum -------------------------
# The Music player draws Skip Intro only for a window longer than six seconds,
# but the old fifteen-second default dropped a ten-second title sequence
# before the player ever saw it. These runs pass no --min, so the default is the
# contract under test: a ten-second opening is kept, a six-second sting is not.
make_path("$tmp/short/a", "$tmp/short/b", "$tmp/sting/a", "$tmp/sting/b");
build(
	'-i', $hero, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:2,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:10,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=2:18,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/short/a/ep1.mp4",
);
build(
	'-i', $bros, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:8,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:10,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=8:24,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/short/b/ep2.mp4",
);
build(
	'-i', $hero, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:2,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:6,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=2:20,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/sting/a/ep1.mp4",
);
build(
	'-i', $bros, '-i', $gel, '-filter_complex',
	'[0:a]atrim=0:8,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:6,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=8:24,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/sting/b/ep2.mp4",
);
{
	my ($rc, $out) = run_script('--json', "$tmp/short");
	is($rc, 0, 'a short intro at the default minimum exits 0');
	my $doc = decode($out);
	ok($doc, 'the short-intro report is JSON') or diag($out);
	is(scalar @{ $doc->{episodes} || [] }, 2, 'a ten-second opening is kept');
	my ($e1) = grep { $_->{file} =~ m{/a/ep1\.mp4$} } @{ $doc->{episodes} || [] };
	my ($e2) = grep { $_->{file} =~ m{/b/ep2\.mp4$} } @{ $doc->{episodes} || [] };
	ok($e1 && $e2, 'both short-form clips are reported');
	if ($e1 && $e2) {
		cmp_ok(abs($e1->{start} - 2), '<=', 1, 'the short opening starts at its offset');
		cmp_ok(abs(($e1->{end} - $e1->{start}) - 10), '<=', 2, 'and keeps its ten-second length');
		cmp_ok(abs($e2->{start} - 8), '<=', 1, 'in the second episode too');
		cmp_ok(abs(($e2->{end} - $e2->{start}) - 10), '<=', 2, 'with the same length');
	}
}
{
	my ($rc, $out) = run_script('--json', "$tmp/sting");
	is($rc, 0, 'a six-second sting exits 0');
	my $doc = decode($out);
	is(scalar @{ $doc->{episodes} || [] }, 0, 'a sting below the default floor is not an intro');
}

# --- a long form and a short form are kept apart ----------------------------
# The Simpsons has a long and a short opening. Four episodes: two share a 20 s
# passage, two share only its first 8 s. Each episode's own window must keep its
# own length; a global median would stretch the 8 s episodes to 14 s.
make_path("$tmp/variants/long_a", "$tmp/variants/long_b", "$tmp/variants/short_a", "$tmp/variants/short_b");
build(
	'-i', $bros, '-i', $hero, '-filter_complex',
	'[0:a]atrim=0:2,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:20,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=2:12,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/variants/long_a/ep1.mp4",
);
build(
	'-i', $gel, '-i', $hero, '-filter_complex',
	'[0:a]atrim=0:5,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:20,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=5:15,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/variants/long_b/ep2.mp4",
);
build(
	'-i', $bros, '-i', $hero, '-filter_complex',
	'[0:a]atrim=0:10,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:8,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=10:20,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/variants/short_a/ep3.mp4",
);
build(
	'-i', $gel, '-i', $hero, '-filter_complex',
	'[0:a]atrim=0:12,asetpts=PTS-STARTPTS[p0];[1:a]atrim=0:8,asetpts=PTS-STARTPTS[p1];'
		. '[0:a]atrim=12:22,asetpts=PTS-STARTPTS[p2];[p0][p1][p2]concat=n=3:v=0:a=1[o]',
	'-map', '[o]', '-ac', '1', '-ar', '44100', '-c:a', 'aac', '-y', "$tmp/variants/short_b/ep4.mp4",
);
{
	my ($rc, $out) = run_script('--json', '--min', '5', "$tmp/variants");
	is($rc, 0, 'a season with two intro lengths exits 0');
	my $doc = decode($out);
	ok($doc, 'the variant report is JSON') or diag($out);
	is(scalar @{ $doc->{episodes} || [] }, 4, 'one window per episode');
	my ($la) = grep { $_->{file} =~ m{/long_a/} } @{ $doc->{episodes} };
	my ($lb) = grep { $_->{file} =~ m{/long_b/} } @{ $doc->{episodes} };
	my ($sa) = grep { $_->{file} =~ m{/short_a/} } @{ $doc->{episodes} };
	my ($sb) = grep { $_->{file} =~ m{/short_b/} } @{ $doc->{episodes} };
	ok($la && $lb && $sa && $sb, 'all four clips are reported');
	if ($la && $lb && $sa && $sb) {
		cmp_ok(abs(($la->{end} - $la->{start}) - 20), '<=', 2, 'the long form keeps its 20-second length');
		cmp_ok(abs(($lb->{end} - $lb->{start}) - 20), '<=', 2, 'in both long-form episodes');
		cmp_ok(abs(($sa->{end} - $sa->{start}) - 8), '<=', 2, 'the short form keeps its 8-second length');
		cmp_ok(abs(($sb->{end} - $sb->{start}) - 8), '<=', 2, 'in both short-form episodes');
		cmp_ok(abs($la->{start} - 2), '<=', 1.5, 'the long form starts after its cold open');
		cmp_ok(abs($lb->{start} - 5), '<=', 1.5, 'in the second long-form episode');
		cmp_ok(abs($sa->{start} - 10), '<=', 1.5, 'the short form starts at its own offset');
		cmp_ok(abs($sb->{start} - 12), '<=', 1.5, 'in the second short-form episode');
	}
	my @variants = @{ $doc->{variants} || [] };
	is(scalar @variants, 2, 'two intro lengths are reported');
	my ($short) = grep { abs($_->{duration} - 8) <= 2 } @variants;
	my ($long) = grep { abs($_->{duration} - 20) <= 2 } @variants;
	ok($short && $long, 'the short and long lengths are named separately');
	is($short->{episodes}, 2, 'the short length covers its two episodes') if $short;
	is($long->{episodes}, 2, 'the long length covers its two episodes') if $long;
}

# --- without a repeated passage there is no intro ---------------------------
{
	my ($rc, $out) = run_script('--json', '--min', '5', "$tmp/neg");
	is($rc, 0, 'a run with no intro exits 0');
	my $doc = decode($out);
	is($doc->{ok}, 1, 'ok is 1');
	is(scalar @{ $doc->{episodes} }, 0, 'no episodes are reported');
	ok(!defined $doc->{series}, 'series is null');
}

# --- one file cannot share anything -----------------------------------------
{
	my ($rc, $out) = run_script('--json', "$tmp/one/only.mp4");
	is($rc, 0, 'a single file exits 0');
	my $doc = decode($out);
	is($doc->{ok}, 1, 'ok is 1');
	is($doc->{scanned}, 1, 'the one file was scanned');
	is(scalar @{ $doc->{episodes} }, 0, 'a single file reports no intro');
	ok(!defined $doc->{series}, 'series is null');
}

# --- a sealed container is never decoded ------------------------------------
{
	my ($rc, $out) = run_script('--json', "$tmp/seal/sealed.enc");
	is($rc, 0, 'a sealed file exits 0');
	my $doc = decode($out);
	is($doc->{ok}, 1, 'ok is 1');
	is($doc->{scanned}, 0, 'the sealed file is skipped, not scanned');
	is(scalar @{ $doc->{episodes} }, 0, 'and reports no intro');
}

# --- bad usage --------------------------------------------------------------
{
	my ($rc, $out) = run_script('--json');
	is($rc, 2, 'no arguments is exit 2');
	my $doc = decode($out);
	is($doc->{ok}, 0, 'and ok is 0');
	like($doc->{error} // '', qr/files or directories/, 'and says what was missing');

	($rc, $out) = run_script('--json', '/no/such/path');
	is($rc, 2, 'an unreadable path is exit 2');
	$doc = decode($out);
	is($doc->{ok}, 0, 'and ok is 0');
	like($doc->{error} // '', qr/not found/, 'and names the path');
}

# --- neither tool installed -------------------------------------------------
{
	local $ENV{PATH} = '/nonexistent';
	my ($rc, $out) = run_script('--json', "$tmp/pos");
	is($rc, 0, 'missing tools is exit 0');
	my $doc = decode($out);
	is($doc->{ok}, 1, 'ok is 1');
	is($doc->{scanned}, 2, 'the files are still counted');
	is(scalar @{ $doc->{episodes} }, 0, 'and nothing is analysed');
	is($doc->{skipped}, 'ffmpeg and fpcalc are not installed', 'and the reason is reported');
}

# --- one episode against the season's consensus ------------------------------
# Three references each flip a different set of bits, so their majority is the
# clean pattern. This unit test feeds the reference pass an episode the pairwise
# run left unplaced, then checks the consensus builder and the fill. The all-pairs
# search is exhaustive; the reference pass is a second vote for an episode whose
# pair runs could not be placed (a noisy encode, a split passage).
{
	local $ENV{INTRO_DETECT_LIB} = 1;
	my $loaded;
	{
		package IntroDetectLib;
		$loaded = do $script;
	}
	is($@, '', 'the detector loads as a library');
	ok($loaded, 'and stops before scanning');
	my @masks = (0x00001FFF, 0x03FFE000, 0xFC000000);
	# A varying pattern, so a match has one alignment; constant frames would
	# match at every offset and make the window test meaningless.
	my @base = map { (0xAAAAAAAA ^ ($_ * 0x9E3779B9)) & 0xFFFFFFFF } 1 .. 60;
	my @refs = map {
		my $mask = $_;
		[ map { $_ ^ $mask } @base ]
	} @masks;
	my $target = [ @base ];
	my @episodes = (
		(map { { file => 'ref' . $_, fp => $refs[$_] } } 0 .. 2),
		{ file => 'target', fp => $target },
	);
	my $window_end = 60 / 8.08;
	my @windows = (
		(map { { start => 0, end => $window_end, confidence => 1 } } 0 .. 2),
		undef,
	);
	my $consensus = IntroDetectLib::consensus_frames(\@episodes, [0, 1, 2], \@windows, { max => 120 });
	ok($consensus && @$consensus, 'a consensus is built from the placed episodes');
	is_deeply($consensus, $target, 'the consensus is the majority, not one noisy reference');
	my $filled = IntroDetectLib::apply_reference_pass(\@episodes, \@windows, { min => 5, max => 120 });
	is($filled, 1, 'the season consensus places the unmatched episode');
	ok(defined $windows[3], 'and gives it a window');
	if (defined $windows[3]) {
		cmp_ok(abs($windows[3]{start}), '<=', 0.5, 'at the intro start');
		cmp_ok(abs($windows[3]{end} - $window_end), '<=', 1, 'and the intro end');
		is($windows[3]{source}, 'reference', 'the window names the reference pass');
	}
}

# --- a short run is repaired only against its own intro length -------------
# TNG S7E1's window stopped about 15 s before the intro ended while S7E3's was
# right. The same form shares a length, so a short run is repaired to that
# group's median; a different form (The Simpsons' short opening) must not be
# stretched. This is a source contract because the fixtures above run the script
# out-of-process, not detect() in-process; the variant fixture is the behavioral
# check.
{
	open my $fh, '<', $script or die "open $script: $!";
	local $/;
	my $src = <$fh> // '';
	close $fh;

	my @required = (
		[q{sub window_duration_groups}, 'the duration groups have a helper'],
		[q{sub repair_window_groups}, 'the per-group repair has a helper'],
		[q{sub apply_reference_pass}, 'the season reference pass exists'],
		[q{sub consensus_frames}, 'a consensus is built per intro length'],
		[q{for my $group (window_duration_groups($windows))}, 'the repair groups the windows'],
		[q{next unless scalar @$group >= 2;}, 'a group needs two episodes to set a length'],
		[q{next unless ($w->{'end'} - $w->{'start'}) < $median - 2;},
			'only a window more than 2 s shorter than its group median is extended'],
		[q{my $end = $w->{'start'} + $median;},
			'a short window is extended to its own group median'],
		[q{my $cap = $w->{'start'} + ($opt->{'max'} || 120);},
			'the extension is capped at --max seconds, not an absolute end'],
		[q{$reference_filled = apply_reference_pass}, 'the unmatched episodes get the reference pass'],
		[q{reference_filled => $reference_filled}, 'the report says how many the reference placed'],
		[q{variants => }, 'the report carries the season\'s lengths'],
		[q{sub anchor_indexes}, 'the season scan has an anchor set'],
		[q{sub refresh_short_windows}, 'a short placed window is checked against the dominant form'],
		[q{my $workers = $opt{workers};}, 'fingerprinting runs in a worker pool'],
		[q{sub fingerprint_cache_file}, 'the fingerprints have a cache'],
		[q{$opt->{'fallback'}}, 'the full-pair fallback exists'],
	);
	for my $r (@required) {
		ok(index($src, $r->[0]) >= 0, $r->[1]) or diag("missing: $r->[0]");
	}

	my $repair = index($src, 'repair_window_groups(\@windows, $opt);');
	my $ref = index($src, '$reference_filled = apply_reference_pass');
	my $cov = index($src, 'my $detected = scalar grep');
	ok($repair >= 0 && $ref > $repair && $cov > $ref,
		'pairwise repair, reference pass, then coverage');
}

done_testing();
