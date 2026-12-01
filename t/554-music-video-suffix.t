# tests-for: perl/Music.pl
# covers:    %playable_suffix in perl/Music.pl: the browser/audio formats (Ogg,
#            Opus, AAC, AIFF, M4B, WMA, MP2, MKA, SPX) sit beside the
#            browser-decodable video containers, and the engine-only video
#            containers (AVI/MPEG/Matroska plus TS, M2TS, MTS, 3GP, 3G2, OGV,
#            FLV, ASF, QT, M2V, VOB) are added only when this machine serves the
#            video engine's audio path (music_video_engine_ready: the staged
#            jawn-video binary plus ffmpeg and ffprobe on PATH). playable_name
#            now reads the real extension (so a two-character .ts or .qt can
#            match) and looks it up in %playable_suffix; playable_enc_name still
#            strips one trailing .enc and hands the rest to playable_name. A
#            source pin: perl/Music.pl boots a Mojo app, so this test reads the
#            initializer and evaluates the real sub bodies instead of starting
#            the service (the library walk itself is not booted).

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

# The base set: browser-decodable video plus the audio containers.
for my $want (qw/m4v mp4 mov webm wmv weba flac mp3
	ogg oga opus aac aiff aif m4b wma mp2 mka spx/) {
	ok($listed{$want}, "the base playable list keeps $want");
}

# The engine-only suffixes are merged at load, gated on the audio path. They may
# sit on more than one gated line; read all of them.
my @engine_only;
while ($music =~ /^if \(\$music_engine_ready\) \{ \$playable_suffix\{\$_\} = 1 for qw\/([^\/]*)\/; \}$/mg) {
	push @engine_only, split ' ', $1;
}
my %gated = map { $_ => 1 } @engine_only;
for my $want (qw/avi mpg mpeg mkv ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob/) {
	ok($gated{$want}, "the engine-only set carries $want");
	ok(!$listed{$want}, "engine-only $want stays out of the base list");
}
ok(scalar(@engine_only), 'the engine-only suffixes are merged only when the engine path is ready');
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
# Run the real bodies, not a paraphrase of them: the subs close over the file's
# lexical %playable_suffix, so give the copy the list read from that file.
my ($sub) = $music =~ /^(sub playable_name\(\$name\) \{.*?^\})/ms
	or BAIL_OUT('perl/Music.pl no longer defines playable_name');
my ($enc_sub) = $music =~ /^(sub playable_enc_name\(\$name\) \{.*?^\})/ms
	or BAIL_OUT('perl/Music.pl no longer defines playable_enc_name');

package PlayableProbe;
our %playable_suffix;
sub install { %playable_suffix = map { $_ => 1 } @_ }
sub install_from { install(@{ $_[0] }) }

package main;
PlayableProbe::install_from(\@suffix);
my $ok = eval "package PlayableProbe; use feature 'signatures'; no warnings 'experimental::signatures';\n$sub\n$enc_sub\n1;";
is($ok, 1, 'the playable_name and playable_enc_name bodies still compile on their own') or diag($@);

# The real extension is read, so a name may be any length and upper case.
for my $name (qw/movie.m4v movie.M4V trail.m4v.m4v movie.webm movie.flac
	song.ogg song.aiff song.mka song.spx/) {
	ok(PlayableProbe::playable_name($name), "$name is playable through its real extension");
}
for my $name (qw/movie.avi movie.mkv movie.mpg movie.mpeg movie.MPEG movie.MKV
	movie.ts movie.m2ts movie.mts movie.3gp movie.ogv movie.flv movie.qt
	movie.m2v movie.vob/) {
	ok(!PlayableProbe::playable_name($name), "$name stays out while the engine path is not installed");
}

# The two-character .ts can only match because the extension is read whole; the
# old fixed three/four-character tail could never find it.
ok(!PlayableProbe::playable_name('clip.ts'), 'a .ts file stays out before the engine');
PlayableProbe::install(@suffix, @engine_only);
ok(PlayableProbe::playable_name('clip.ts'), 'a .ts file plays once the engine carries its sound');
for my $name (qw/movie.avi movie.mkv movie.mpg movie.mpeg movie.MPEG movie.MKV
	movie.m2ts movie.mts movie.3gp movie.3g2 movie.ogv movie.flv movie.asf
	movie.qt movie.m2v movie.vob/) {
	ok(PlayableProbe::playable_name($name), "$name is playable once the engine carries its sound");
}
for my $name (qw/movie.txt movie.zip/) {
	ok(!PlayableProbe::playable_name($name), "$name is still not a media file");
}

# A sealed file is still its media: .enc is stripped first, then the real
# extension decides.
ok(PlayableProbe::playable_enc_name('song.mp3.enc'), 'a sealed mp3 is still playable');
ok(PlayableProbe::playable_enc_name('song.ts.enc'), 'a sealed .ts is playable once the engine is installed');
ok(!PlayableProbe::playable_enc_name('notes.txt.enc'), 'a sealed text file is still not playable');
ok(!PlayableProbe::playable_enc_name('song.mp3'), 'a file without .enc is not a sealed name');

done_testing();
