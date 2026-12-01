# tests-for: perl/Music.pl
# covers:    %playable_suffix in perl/Music.pl: m4v stays beside the browser-
#            decodable containers, and the engine-only mkv, avi, mpg and mpeg
#            are added only when this machine serves the video engine's audio
#            path (music_video_engine_ready: the staged jawn-video binary plus
#            ffmpeg and ffprobe on PATH). Matroska stays in that merge because
#            the server cannot know whether a given MKV plays whole in the
#            browser; the client decides that at probe time and keeps a
#            full-play MKV in the browser. playable_name's four/three-character
#            tail lookup finds the listed suffixes and rejects the unlisted
#            ones. A source pin: perl/Music.pl boots a Mojo app, so this test
#            reads the initializer and evaluates the real sub bodies instead of
#            starting the service (the library walk itself is not booted).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use File::Path qw(make_path);

my $music = read_file("$FindBin::Bin/../perl/Music.pl");

# --- the initializer -------------------------------------------------------
my ($init) = $music =~ /^my %playable_suffix = .*?qw\/([^\/]*)\/;/m
	or BAIL_OUT('perl/Music.pl no longer has a %playable_suffix qw/.../ initializer');
my @suffix = split ' ', $init;
my %listed = map { $_ => 1 } @suffix;

for my $want (qw/m4v mp4 mov webm wmv flac mp3/) {
	ok($listed{$want}, "the base playable list keeps $want");
}
for my $refuse (qw/mkv avi mpg mpeg/) {
	ok(!$listed{$refuse}, "engine-only $refuse stays out of the base list");
}

# The engine-only suffixes are added at load, gated on the audio path.
like($music, qr/if \(\$music_engine_ready\) \{ \$playable_suffix\{\$_\} = 1 for qw\/avi mpg mpeg mkv\/; \}/,
	'the engine-only suffixes are merged only when the engine path is ready');
like($music, qr/^sub music_video_engine_ready \{/m, 'the readiness predicate is defined');

# --- the readiness predicate ----------------------------------------------
# Run the real body; a parameterised binary and PATH make it testable without
# touching this machine's own engine.
my ($ready_sub) = $music =~ /^(sub music_video_engine_ready \{.*?^\})/ms
	or BAIL_OUT('perl/Music.pl no longer defines music_video_engine_ready');
my $ready_ok = eval "package EngineReadyProbe; use feature 'signatures'; no warnings 'experimental::signatures';\n$ready_sub\n1;";
is($ready_ok, 1, 'the readiness predicate compiles on its own') or diag($@);

my $dir = tempdir(CLEANUP => 1);
my $bin = "$dir/jawn-video";
write_file($bin, "#!/bin/sh\nexit 0\n");
chmod 0755, $bin;
my $pathdir = "$dir/bin";
make_path($pathdir);
for my $tool (qw/ffmpeg ffprobe/) {
	write_file("$pathdir/$tool", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$pathdir/$tool";
}

ok(EngineReadyProbe::music_video_engine_ready($bin, $pathdir),
	'ready when the engine binary and both tools are executable');
ok(!EngineReadyProbe::music_video_engine_ready("$dir/missing-jawn-video", $pathdir),
	'not ready without the engine binary');

my $one_tool = "$dir/one-tool";
make_path($one_tool);
write_file("$one_tool/ffmpeg", "#!/bin/sh\nexit 0\n");
chmod 0755, "$one_tool/ffmpeg";
ok(!EngineReadyProbe::music_video_engine_ready($bin, $one_tool),
	'not ready when ffprobe is missing');
ok(!EngineReadyProbe::music_video_engine_ready($bin, ''),
	'not ready with an empty PATH');

my $no_exec = "$dir/no-exec";
make_path($no_exec);
write_file("$no_exec/jawn-video", "not a program\n");
ok(!EngineReadyProbe::music_video_engine_ready("$no_exec/jawn-video", $pathdir),
	'a non-executable engine binary is not ready');

# --- the lookup ------------------------------------------------------------
# Run the real body, not a paraphrase of it: the sub closes over the file's
# lexical %playable_suffix, so give the copy the list read from that file.
my ($sub) = $music =~ /^(sub playable_name\(\$name\) \{.*?^\})/ms
	or BAIL_OUT('perl/Music.pl no longer defines playable_name');

package PlayableProbe;
our %playable_suffix;
sub install { %playable_suffix = map { $_ => 1 } @_ }
sub install_from { install(@{ $_[0] }) }

package main;
PlayableProbe::install_from(\@suffix);
my $ok = eval "package PlayableProbe; use feature 'signatures'; no warnings 'experimental::signatures';\n$sub\n1;";
is($ok, 1, 'the playable_name body still compiles on its own') or diag($@);

for my $name (qw/movie.m4v movie.M4V trail.m4v.m4v/) {
	ok(PlayableProbe::playable_name($name), "$name is playable through the three-character tail");
}
# The four-character tail is the other half of the lookup and still covers its
# longer suffixes.
for my $name (qw/movie.webm movie.flac/) {
	ok(PlayableProbe::playable_name($name), "$name is playable through the four-character tail");
}
for my $name (qw/movie.avi movie.mkv movie.mpg movie.mpeg movie.MPEG movie.MKV/) {
	ok(!PlayableProbe::playable_name($name), "$name stays out while the engine path is not installed");
}

# With the engine path installed the same suffixes are listed.
PlayableProbe::install(@suffix, qw/avi mpg mpeg mkv/);
for my $name (qw/movie.avi movie.mkv movie.mpg movie.mpeg movie.MPEG movie.MKV/) {
	ok(PlayableProbe::playable_name($name), "$name is playable once the engine carries its sound");
}
for my $name (qw/movie.txt movie.zip/) {
	ok(!PlayableProbe::playable_name($name), "$name is still not a media file");
}

done_testing();
