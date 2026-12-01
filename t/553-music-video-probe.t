# tests-for: perl/Music/04_music_websockets.pl
# covers:    the server ffprobe capability probe the Music MSE gate reads: the
#            container family, the video and audio codec names, the dimensions,
#            frame rate and duration, and the RFC 6381 MIME strings the browser
#            checks. The path extension decides the container, so an .mkv (and an
#            unknown name whose format is matroska/webm) is matroska/video-x-matroska
#            the engine must carry, never a WebM. An audio-only file answers with
#            empty video fields, an unreadable file is undef, and a file is
#            memoised by path, size and mtime. The H.264 codec string is the real
#            avc1.PPCCLL from profile/level, so a High 10 file is not mistaken for
#            a baseline one the browser can decode. The fixtures are tiny clips
#            ffmpeg builds here; a fixture is skipped when ffmpeg or its encoder
#            is unavailable, so no jawn-video binary and no network are needed.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use Cwd qw(abs_path);
use File::Spec ();
use File::Temp qw(tempdir);
use POSIX ();

my $root = abs_path("$FindBin::Bin/..");

# The real source helper is used; only the media-root test is stubbed so a
# fixture inside a temp dir is still accepted (the probe reads the path itself).
package subs;
sub media_path_allowed { return 1 }
sub random_string_creator { return 'probe' . int(rand(1_000_000)) }

package main;

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package ProbeFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package ProbeFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return ProbeFakeRoutes->new(shift) }
}

$APP = ProbeFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# --- running ffmpeg ----------------------------------------------------------
# A pipe plus a fork: no shell, so a fixture path is never re-parsed, and an
# absent ffmpeg is a status, not a fork that carries on running the test.
sub capture {
	my (@cmd) = @_;
	pipe(my $read_fh, my $write_fh) or return (undef, -1);
	my $pid = fork();
	return (undef, -1) unless defined $pid;
	if (!$pid) {
		close $read_fh;
		open(STDOUT, '>&', $write_fh) or POSIX::_exit(127);
		open(STDERR, '>', File::Spec->devnull) or POSIX::_exit(127);
		close $write_fh;
		exec(@cmd) or POSIX::_exit(127);
	}
	close $write_fh;
	local $/;
	my $output = <$read_fh> // '';
	close $read_fh;
	waitpid($pid, 0);
	return ($output, $?);
}

my ($version, $version_status) = capture('ffmpeg', '-hide_banner', '-version');
my $have_ffmpeg = (defined $version_status && $version_status == 0) ? 1 : 0;
my ($encoders) = $have_ffmpeg ? capture('ffmpeg', '-hide_banner', '-encoders') : ('');
$encoders = '' unless defined $encoders;

sub have_encoder {
	my ($name) = @_;
	return defined $name && length $name && index($encoders, $name) >= 0 ? 1 : 0;
}

# Build a one-second clip at 160x120/25 fps. The caller names the encoder and
# container; a nonzero exit is a fixture this machine cannot make.
sub make_fixture {
	my ($file, @args) = @_;
	return 0 unless $have_ffmpeg;
	my $rc = system('ffmpeg', '-nostdin', '-y', '-hide_banner', '-loglevel', 'error', @args, $file);
	return ($rc == 0 && -s $file) ? 1 : 0;
}

my $dir = tempdir(CLEANUP => 1);

my @source = ('-f', 'lavfi', '-i', 'testsrc=size=160x120:rate=25:duration=1');
my @sound  = ('-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100:duration=1');

# --- HEVC in MP4: the codec the browser demuxes but cannot decode -------------
SKIP: {
	skip 'ffmpeg is unavailable', 12 unless $have_ffmpeg;
	skip 'libx265 is unavailable', 12 unless have_encoder('libx265');
	my $file = "$dir/hevc.mp4";
	skip 'could not build an HEVC fixture', 12 unless make_fixture($file,
		@source, '-t', '1', '-an', '-r', '25',
		'-c:v', 'libx265', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
		'-x265-params', 'log-level=error', '-f', 'mp4');

	my $probe = Manager::music_video_probe($file);
	ok(ref $probe eq 'HASH', 'the HEVC MP4 is probed');
	is($probe->{'container'}, 'mp4', 'the container is mp4');
	is($probe->{'video_codec'}, 'hevc', 'the video codec is hevc');
	is($probe->{'audio_codec'}, '', 'with no audio stream');
	is($probe->{'width'}, 160, 'the width is read');
	is($probe->{'height'}, 120, 'the height is read');
	cmp_ok(abs(($probe->{'fps'} // 0) - 25), '<', 0.5, 'the frame rate is 25');
	is($probe->{'container_mime'}, 'video/mp4', 'the container MIME is mp4');
	is($probe->{'video_mime'}, 'video/mp4; codecs="hvc1"', 'the video MIME is HEVC');
	is($probe->{'audio_mime'}, '', 'with no audio MIME');
	like($probe->{'format'}, qr/mp4/, 'ffprobe names an mp4-family format');
	cmp_ok(abs(($probe->{'duration'} // 0) - 1), '<', 0.5, 'the duration is about a second');
}

# --- MPEG-4 in AVI: a container the browser will not open ---------------------
SKIP: {
	skip 'ffmpeg is unavailable', 13 unless $have_ffmpeg;
	my $file = "$dir/mpeg4.avi";
	skip 'could not build an AVI fixture', 13 unless make_fixture($file,
		@source, '-t', '1', '-an', '-r', '25', '-c:v', 'mpeg4', '-q:v', '5', '-f', 'avi');

	my $probe = Manager::music_video_probe($file);
	ok(ref $probe eq 'HASH', 'the AVI is probed');
	is($probe->{'container'}, 'avi', 'the container is avi');
	is($probe->{'video_codec'}, 'mpeg4', 'the video codec is mpeg4');
	is($probe->{'audio_codec'}, '', 'with no audio stream');
	is($probe->{'width'}, 160, 'the width is read');
	is($probe->{'height'}, 120, 'the height is read');
	cmp_ok(abs(($probe->{'fps'} // 0) - 25), '<', 0.5, 'the frame rate is 25');
	is($probe->{'container_mime'}, 'video/x-msvideo', 'the container MIME is AVI');
	is($probe->{'video_mime'}, 'video/x-msvideo; codecs="mp4v"', 'the video MIME is MPEG-4 part 2');
	is($probe->{'audio_mime'}, '', 'with no audio MIME');
	cmp_ok(abs(($probe->{'duration'} // 0) - 1), '<', 0.5, 'the duration is about a second');

	# A same-length junk file at a new path is not a video, so the memo is
	# answering the original from its key rather than re-probing the bytes.
	my @stat = stat($file);
	my $junk = "$dir/junk.avi";
	open my $junk_fh, '>', $junk or die "create $junk: $!";
	print {$junk_fh} 'X' x ($stat[7] || 1);
	close $junk_fh;
	is(Manager::music_video_probe($junk), undef, 'an unreadable file is not probed');

	open my $over_fh, '>', $file or die "rewrite $file: $!";
	print {$over_fh} 'X' x ($stat[7] || 1);
	close $over_fh;
	utime $stat[9], $stat[9], $file;
	is(Manager::music_video_probe($file)->{'container'}, 'avi',
		'the probe is memoised by path, size and mtime');
}

# --- H.264 and AAC in MP4: the browser's own path ----------------------------
SKIP: {
	skip 'ffmpeg is unavailable', 11 unless $have_ffmpeg;
	skip 'libx264 is unavailable', 11 unless have_encoder('libx264');
	skip 'the aac encoder is unavailable', 11 unless have_encoder('aac');
	my $file = "$dir/h264.mp4";
	skip 'could not build an H.264 fixture', 11 unless make_fixture($file,
		@source, @sound, '-t', '1', '-r', '25', '-shortest',
		'-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
		'-profile:v', 'baseline', '-level:v', '3.0',
		'-c:a', 'aac', '-b:a', '32k', '-f', 'mp4');

	my $probe = Manager::music_video_probe($file);
	ok(ref $probe eq 'HASH', 'the H.264 MP4 is probed');
	is($probe->{'container'}, 'mp4', 'the container is mp4');
	is($probe->{'video_codec'}, 'h264', 'the video codec is h264');
	is($probe->{'audio_codec'}, 'aac', 'the audio codec is aac');
	is($probe->{'width'}, 160, 'the width is read');
	is($probe->{'height'}, 120, 'the height is read');
	cmp_ok(abs(($probe->{'fps'} // 0) - 25), '<', 0.5, 'the frame rate is 25');
	is($probe->{'container_mime'}, 'video/mp4', 'the container MIME is mp4');
	is($probe->{'video_mime'}, 'video/mp4; codecs="avc1.42E01E"', 'the video MIME is H.264');
	is($probe->{'audio_mime'}, 'video/mp4; codecs="mp4a.40.2"', 'the audio MIME is AAC');
	cmp_ok(abs(($probe->{'duration'} // 0) - 1), '<', 0.5, 'the duration is about a second');
}

# --- H.264 High 10: the browser cannot decode it, so the MIME says so --------
# A generic avc1.42E01E baseline string would let the gate hand this to the
# browser; the profile/level bytes (6E00..) keep it on the engine.
SKIP: {
	skip 'ffmpeg is unavailable', 12 unless $have_ffmpeg;
	skip 'libx264 is unavailable', 12 unless have_encoder('libx264');
	my $file = "$dir/high10.mp4";
	skip 'could not build a High 10 fixture', 12 unless make_fixture($file,
		@source, '-t', '1', '-an', '-r', '25',
		'-c:v', 'libx264', '-preset', 'ultrafast', '-profile:v', 'high10',
		'-pix_fmt', 'yuv420p10le', '-level:v', '4.0', '-f', 'mp4');

	my $probe = Manager::music_video_probe($file);
	ok(ref $probe eq 'HASH', 'the High 10 MP4 is probed');
	is($probe->{'container'}, 'mp4', 'the container is mp4');
	is($probe->{'video_codec'}, 'h264', 'the video codec is h264');
	is($probe->{'audio_codec'}, '', 'with no audio stream');
	is($probe->{'width'}, 160, 'the width is read');
	is($probe->{'height'}, 120, 'the height is read');
	cmp_ok(abs(($probe->{'fps'} // 0) - 25), '<', 0.5, 'the frame rate is 25');
	is($probe->{'container_mime'}, 'video/mp4', 'the container MIME is mp4');
	is($probe->{'video_mime'}, 'video/mp4; codecs="avc1.6E0028"',
		'the video MIME is High 10 level 4.0, not a baseline string');
	is($probe->{'audio_mime'}, '', 'with no audio MIME');
	like($probe->{'format'}, qr/mp4/, 'ffprobe names an mp4-family format');
	cmp_ok(abs(($probe->{'duration'} // 0) - 1), '<', 0.5, 'the duration is about a second');
}

# --- H.264 and AAC in MKV: a general Matroska the browser will not open ------
# ffprobe reports "matroska,webm" for this and for a real WebM. The extension
# keeps them apart: .mkv is matroska/video-x-matroska, which the client gate
# refuses so the engine carries it; only a .webm name earns video/webm.
SKIP: {
	skip 'ffmpeg is unavailable', 14 unless $have_ffmpeg;
	skip 'libx264 is unavailable', 14 unless have_encoder('libx264');
	skip 'the aac encoder is unavailable', 14 unless have_encoder('aac');
	my $file = "$dir/h264.mkv";
	skip 'could not build an MKV fixture', 14 unless make_fixture($file,
		@source, @sound, '-t', '1', '-r', '25', '-shortest',
		'-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
		'-profile:v', 'baseline', '-level:v', '3.0',
		'-c:a', 'aac', '-b:a', '32k', '-f', 'matroska');

	my $probe = Manager::music_video_probe($file);
	ok(ref $probe eq 'HASH', 'the MKV is probed');
	is($probe->{'container'}, 'matroska', 'the container is matroska, not webm');
	is($probe->{'container_mime'}, 'video/x-matroska', 'the container MIME is Matroska');
	is($probe->{'video_codec'}, 'h264', 'the video codec is h264');
	is($probe->{'video_mime'}, 'video/x-matroska; codecs="avc1.42E01E"',
		'the video MIME is Matroska H.264');
	is($probe->{'audio_codec'}, 'aac', 'the audio codec is aac');
	is($probe->{'audio_mime'}, 'video/x-matroska; codecs="mp4a.40.2"',
		'the audio MIME is Matroska AAC');
	is($probe->{'width'}, 160, 'the width is read');
	is($probe->{'height'}, 120, 'the height is read');
	cmp_ok(abs(($probe->{'fps'} // 0) - 25), '<', 0.5, 'the frame rate is 25');
	like($probe->{'format'}, qr/matroska|webm/, 'ffprobe names the matroska family');
	cmp_ok(abs(($probe->{'duration'} // 0) - 1), '<', 0.5, 'the duration is about a second');

	# An unknown extension whose probed format is matroska stays matroska: the
	# probe never claims a WebM without a .webm name.
	open my $in_fh, '<', $file or die "read $file: $!";
	binmode $in_fh;
	local $/;
	my $bytes = <$in_fh> // '';
	close $in_fh;
	my $mystery = "$dir/mystery.bin";
	open my $out_fh, '>', $mystery or die "create $mystery: $!";
	binmode $out_fh;
	print {$out_fh} $bytes;
	close $out_fh;
	my $unknown = Manager::music_video_probe($mystery);
	is($unknown->{'container'}, 'matroska',
		'an unknown extension with matroska format is matroska');
	is($unknown->{'container_mime'}, 'video/x-matroska',
		'and never a WebM MIME without a .webm name');
}

# --- an audio-only file: no video stream means empty video fields ------------
SKIP: {
	skip 'ffmpeg is unavailable', 9 unless $have_ffmpeg;
	skip 'the aac encoder is unavailable', 9 unless have_encoder('aac');
	my $file = "$dir/audio.m4a";
	skip 'could not build an audio fixture', 9 unless make_fixture($file,
		@sound, '-t', '1', '-c:a', 'aac', '-b:a', '32k', '-f', 'ipod');

	my $probe = Manager::music_video_probe($file);
	ok(ref $probe eq 'HASH', 'the audio-only file is probed');
	is($probe->{'container'}, 'mp4', 'the container is mp4');
	is($probe->{'video_codec'}, '', 'there is no video codec');
	is($probe->{'video_mime'}, '', 'and no video MIME');
	is($probe->{'audio_codec'}, 'aac', 'the audio codec is aac');
	is($probe->{'audio_mime'}, 'video/mp4; codecs="mp4a.40.2"', 'the audio MIME is AAC');
	is($probe->{'width'}, 0, 'the width is zero');
	is($probe->{'height'}, 0, 'the height is zero');
	is($probe->{'container_mime'}, 'video/mp4', 'the container MIME is mp4');
}

# --- a missing file is undef, not an empty answer ----------------------------
is(Manager::music_video_probe("$dir/not-here.mp4"), undef,
	'a missing file is not probed');

done_testing();
