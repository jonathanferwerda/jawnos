# tests-for: lib/JawnOS/Controller/manager_misc9.pm perl/Music/04_music_websockets.pl public/js/manager/studio/05_inputs.js
# covers:    A browser-recorded video take becomes a plain server file through
#            POST /manager/studio/take (action=upload): the write accepts only
#            webm/mp4/mkv/mov, refuses audio and an oversized take, reserves a
#            direct child named studio-take-<epoch>-<n>-ch<ch>.<ext> without
#            overwriting, and returns the take_file URL that then resolves as
#            the engine's video source. The take_file route serves the matching
#            content type and still refuses a directory, a prefix, a traversal,
#            an absolute path and another folder. The recorder uploads only a
#            video blob and adopts the returned URL as take.serverSrc.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Spec ();
use File::Basename qw(basename);
use Cwd qw(abs_path);
use URI::Encode qw(uri_encode);

my $root = abs_path("$FindBin::Bin/..");

# --- the request/response pieces a route action touches ----------------------

{
	package FakeHeaders;
	sub new { my ($class, %a) = @_; return bless { %a }, $class }
	sub content_type {
		my ($self, $value) = @_;
		$self->{'content_type'} = $value if @_ > 1;
		return $self->{'content_type'};
	}
	sub cache_control {
		my ($self, $value) = @_;
		$self->{'cache_control'} = $value if @_ > 1;
		return $self->{'cache_control'};
	}
	package FakeRes;
	sub new { return bless { hooks => {} }, shift }
	sub headers { return $_[0]->{'headers'} ||= FakeHeaders->new }
	sub on {
		my ($self, $event, $cb) = @_;
		push @{ $self->{'hooks'}{$event} }, $cb;
		return $self;
	}
	sub finish {
		my ($self) = @_;
		my @hooks = @{ $self->{'hooks'}{'finish'} || [] };
		$self->{'hooks'}{'finish'} = [];
		$_->() foreach @hooks;
		return $self;
	}
	package FakeReply;
	sub new { return bless {}, shift }
	sub file { $_[0]->{'file'} = $_[1]; return $_[0] }
	package FakeUpload;
	sub new { my ($class, %a) = @_; return bless { %a }, $class }
	sub headers { return FakeHeaders->new(content_type => $_[0]->{'type'}) }
	sub filename { return $_[0]->{'filename'} }
	sub size { return $_[0]->{'size'} }
	sub move_to {
		my ($self, $path) = @_;
		return 0 if $self->{'move_fails'};
		File::Slurp::write_file($path, $self->{'bytes'} // '');
		return 1;
	}
	package FakeRequest;
	sub new { my ($class, @uploads) = @_; return bless { uploads => [@uploads] }, $class }
	sub uploads {
		my ($self, $name) = @_;
		return [ @{ $self->{'uploads'} } ] unless defined $name;
		return [ grep { ($_->{'name'} // '') eq $name } @{ $self->{'uploads'} } ];
	}
	package FakeCtx;
	sub new {
		my ($class, %a) = @_;
		return bless {
			params  => $a{'params'} || {},
			uploads => $a{'uploads'} || [],
			status  => 200,
		}, $class;
	}
	sub param { return $_[0]->{'params'}{$_[1]} }
	sub req { return $_[0]->{'req'} ||= FakeRequest->new(@{ $_[0]->{'uploads'} }) }
	sub res { return $_[0]->{'res'} ||= FakeRes->new }
	sub reply { return $_[0]->{'reply'} ||= FakeReply->new }
	sub render {
		my ($self, @args) = @_;
		while (@args) {
			my $name  = shift @args;
			my $value = shift @args;
			$self->{$name} = $value;
		}
	}
}

require "$root/lib/JawnOS/Controller/manager_misc9.pm";

# The folder helper is the route's boundary; the test localizes it. path_name()
# is the same helper the real split uses, replaced with a leak-free stand-in.
{
	package subs;
	sub path_name {
		my $name = shift;
		$name =~ s/[^A-Za-z0-9_.-]+/_/g;
		return $name;
	}
}

# --- load the video resolver without a Mojolicious app -----------------------

our $APP;
{
	package StudioSourceFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{'app'}{'routes'}{$path} = $cb;
		return $self;
	}
}
{
	package StudioSourceFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return StudioSourceFakeRoutes->new(shift) }
}
package main;

$APP = StudioSourceFakeApp->new;
*Manager::app = sub { $APP };

my $resolver_file = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $resolver_file;
is($@, '', 'the video resolver compiles');
ok($loaded, 'the video resolver loads');

my $folder = tempdir(CLEANUP => 1);
my $outside = tempdir(CLEANUP => 1);
local *Manager::studio_take_folder = sub { $folder };

my $cap = $Manager::studio_video_take_max_bytes;
ok(defined $cap && $cap > 0, 'the upload size cap is a positive number of bytes');

# --- a WebM take lands as a server file -------------------------------------

my $webm = "WEBM\x00fake take bytes";
{
	my $upload = FakeUpload->new(
		name => 'video', type => 'video/webm; codecs="vp9,opus"',
		filename => 'take.webm', size => length($webm), bytes => $webm,
	);
	my $c = FakeCtx->new(params => { action => 'upload', channel => '2' }, uploads => [$upload]);
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'a WebM upload is accepted');
	is($c->{'json'}{'ok'}, 1, 'the upload answers ok');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the take carries a take_file URL');
	my $path = $c->{'json'}{'path'};
	like(basename($path), qr{\Astudio-take-\d+-\d+-ch2\.webm\z},
		'the file is a direct child with the take name and the channel');
	ok(-f $path, 'the file exists');
	is(read_file($path), $webm, 'the recorded bytes are written plain, never sealed');
	is($c->{'json'}{'type'}, 'video/webm', 'the answer names the content type');

	my $serve = FakeCtx->new(params => { file => $path });
	Manager::action_44045($serve);
	is($serve->{'res'}{'headers'}{'content_type'}, 'video/webm', 'the take_file route serves WebM');
	is($serve->{'reply'}{'file'}, abs_path($path), 'the route hands over the written file');
	is($serve->{'res'}{'headers'}{'cache_control'}, 'private, no-store', 'with no browser cache');

	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'take', src => $c->{'json'}{'src'} });
	ok(!defined $error, 'the returned URL resolves as a video source') or diag($error);
	is($spec->{'kind'}, 'ffmpeg', 'the engine gets an ffmpeg source');
	is($spec->{'path'}, abs_path($path), 'and it points at the uploaded file');

	# A second upload in the same folder never overwrites the first take.
	my $second = "WEBM\x00second";
	my $again = FakeUpload->new(
		name => 'video', type => 'video/webm', filename => 'take.webm',
		size => length($second), bytes => $second,
	);
	my $c2 = FakeCtx->new(params => { action => 'upload', channel => '2' }, uploads => [$again]);
	Manager::action_44023($c2);
	is($c2->{'json'}{'ok'}, 1, 'a second take is accepted');
	isnt($c2->{'json'}{'path'}, $path, 'the second take gets its own name');
	is(read_file($path), $webm, 'the first take keeps its bytes');
	is(read_file($c2->{'json'}{'path'}), $second, 'and the second keeps its own');
}

# --- every video extension maps to its own content type ----------------------

{
	my %want = (
		webm => 'video/webm',
		mp4  => 'video/mp4',
		mkv  => 'video/x-matroska',
		mov  => 'video/quicktime',
		wav  => 'audio/wav',
	);
	my $n = 0;
	for my $ext (sort keys %want) {
		my $path = File::Spec->catfile($folder, 'studio-take-1700000000-' . (++$n) . '-ch3.' . $ext);
		write_file($path, 'bytes');
		my $serve = FakeCtx->new(params => { file => $path });
		Manager::action_44045($serve);
		is($serve->{'res'}{'headers'}{'content_type'}, $want{$ext},
			"a .$ext take is served as $want{$ext}");
		is($serve->{'reply'}{'file'}, abs_path($path), "and the .$ext file is handed to the reply");
	}
}

# --- the write refuses anything that is not a bounded video ------------------

{
	my $before = () = glob(File::Spec->catfile($folder, '*'));
	my $audio = FakeUpload->new(
		name => 'video', type => 'audio/wav', filename => 'take.wav',
		size => 12, bytes => 'RIFF-fake',
	);
	my $c = FakeCtx->new(params => { action => 'upload', channel => '1' }, uploads => [$audio]);
	Manager::action_44023($c);
	is($c->{'status'}, 400, 'an audio upload is refused');
	like($c->{'json'}{'error'}, qr/webm, mp4, mkv or mov/, 'the refusal names the video containers');
	is(scalar(() = glob(File::Spec->catfile($folder, '*'))), $before, 'and writes nothing');

	my $huge = FakeUpload->new(
		name => 'video', type => 'video/webm', filename => 'take.webm',
		size => $cap + 1, bytes => 'ignored',
	);
	my $big = FakeCtx->new(params => { action => 'upload', channel => '1' }, uploads => [$huge]);
	Manager::action_44023($big);
	is($big->{'status'}, 413, 'an oversized take is refused');
	like($big->{'json'}{'error'}, qr/1 GiB/, 'the refusal names the size limit');
	is(scalar(() = glob(File::Spec->catfile($folder, '*'))), $before, 'and still writes nothing');

	my $empty = FakeUpload->new(
		name => 'video', type => 'video/webm', filename => 'take.webm',
		size => 0, bytes => '',
	);
	my $zero = FakeCtx->new(params => { action => 'upload', channel => '1' }, uploads => [$empty]);
	Manager::action_44023($zero);
	is($zero->{'status'}, 400, 'an empty take is refused');
}

# --- the read still refuses a directory, a prefix, a traversal, another root -

{
	my $dir = File::Spec->catdir($folder, 'studio-take-1700000000-8-ch1.webm');
	make_path($dir);
	my $outside_file = File::Spec->catfile($outside, 'studio-take-1700000000-9-ch1.webm');
	write_file($outside_file, 'outside');

	my @asked = (
		$dir,
		$outside_file,
		File::Spec->catfile($folder, '..', basename($outside), basename($outside_file)),
		'/etc/passwd',
		File::Spec->catfile($folder, 'studio-take-1700000000-9-ch1.webm.bak'),
		File::Spec->catfile($folder, 'prefix-studio-take-1700000000-9-ch1.webm'),
		File::Spec->catfile($folder, 'studio-take-1700000000-9-ch1.wav/..'),
	);
	my $names = [qw(directory another-folder traversal absolute suffix prefix climbing)];
	for my $i (0 .. $#asked) {
		my $serve = FakeCtx->new(params => { file => $asked[$i] });
		Manager::action_44045($serve);
		is($serve->{'status'}, 404, "a $names->[$i] answer is refused");
		ok(!exists $serve->{'reply'}{'file'}, "and $names->[$i] hands back nothing");
	}
}

# --- the recorder uploads only video and adopts the returned URL ------------

sub body {
	my ($src, $name) = @_;
	my ($b) = $src =~ /^(?:async )?function \Q$name\E\([^)]*\) \{(.*?)^\}/ms;
	return defined $b ? $b : '';
}

{
	my $inputs = read_file("$root/public/js/manager/studio/05_inputs.js");
	my $upload = body($inputs, 'studioVideoTakeUpload');
	ok(length $upload, 'the recorder has one video upload function');
	like($upload, qr/new FormData\(\)/, 'it sends the blob as a form upload');
	like($upload, qr/append\('action', 'upload'\)/, 'the take route is told this is an upload');
	like($upload, qr/append\('video', take\.data/, 'the recorded blob is the uploaded file');
	like($upload, qr/take\.serverSrc = answer\.src/, 'the take adopts the returned server URL');
	like($upload, qr{\^video}, 'only a video take reaches the upload');
	like($upload, qr/serverStatus = 'failed'/, 'a failed upload is recorded on the take');
	unlike($upload, qr/take\.src = answer/, 'the local blob stays the playback source');

	my $record = body($inputs, 'studioStartTake');
	like($record, qr/studioVideoTakeUpload\(take, ch\)/,
		'the recorder fires the upload after it closes a take');
}

# --- extract and mux argv ---------------------------------------------------

{
	my @extract = Manager::studio_video_extract_command('/in video.webm', '/out.wav');
	is_deeply(\@extract, [
		'ffmpeg', '-nostdin', '-v', 'error', '-y', '-i', '/in video.webm',
		'-vn', '-ac', '2', '-ar', '48000', '-c:a', 'pcm_s16le', '-f', 'wav', '/out.wav',
	], 'the extract command is a list: video in, 48 kHz stereo PCM WAV out');

	my @ranged = Manager::studio_video_extract_command('/in video.webm', '/out.wav', 1.5, 2);
	is_deeply(\@ranged, [
		'ffmpeg', '-nostdin', '-v', 'error', '-y', '-ss', 1.5, '-i', '/in video.webm',
		'-t', 2, '-vn', '-ac', '2', '-ar', '48000', '-c:a', 'pcm_s16le', '-f', 'wav', '/out.wav',
	], 'a ranged extract seeks before -i and bounds the output after it');

	my $webm = join ' ', Manager::studio_video_bounce_command('/v.webm', '/a.wav', '/o.webm', 'webm');
	like($webm, qr/-map 0:v:0 -map 1:a:0 -c:v copy -c:a libopus -shortest/,
		'webm mux copies the picture and encodes Opus');
	like(join(' ', Manager::studio_video_bounce_command('/v.mp4', '/a.wav', '/o.mp4', 'mp4')),
		qr/-c:a aac/, 'mp4 mux encodes AAC');
	like(join(' ', Manager::studio_video_bounce_command('/v.mov', '/a.wav', '/o.mov', 'mov')),
		qr/-c:a aac/, 'mov mux encodes AAC');
}

# --- montage argv: two clips and a black gap --------------------------------

{
	my @plan = (
		{ kind => 'src', path => '/v1.webm', start => 1.5, duration => 2 },
		{ kind => 'gap', duration => 0.5 },
		{ kind => 'src', path => '/v2.webm', start => 0, duration => 3 },
	);
	my @montage = Manager::studio_video_montage_command(\@plan, '/out.webm');
	is_deeply([@montage[0 .. 8]],
		['ffmpeg', '-nostdin', '-v', 'error', '-y', '-i', '/v1.webm', '-i', '/v2.webm'],
		'the montage takes one input per source, in source order');
	is($montage[9], '-filter_complex', 'one filter graph is passed as a single argument');
	is($montage[10],
		'[0:v]trim=start=1.5:duration=2,setpts=PTS-STARTPTS,'
		. 'scale=1280:720:force_original_aspect_ratio=decrease,'
		. 'pad=1280:720:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=15[v0];'
		. 'color=c=black:s=1280x720:r=15:d=0.5,setpts=PTS-STARTPTS,setsar=1[v1];'
		. '[1:v]trim=start=0:duration=3,setpts=PTS-STARTPTS,'
		. 'scale=1280:720:force_original_aspect_ratio=decrease,'
		. 'pad=1280:720:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=15[v2];'
		. '[v0][v1][v2]concat=n=3:v=1:a=0[v]',
		'the graph trims, scales, pads and concats the clips with a black gap');
	is_deeply([@montage[11 .. $#montage]], [
		'-map', '[v]', '-an',
		'-c:v', 'libvpx-vp9', '-b:v', '0', '-crf', '32',
		'-deadline', 'realtime', '-cpu-used', '8', '-pix_fmt', 'yuv420p', '/out.webm',
	], 'the montage maps the picture and encodes VP9 with no audio');
}

# --- extract: a take becomes WAV bytes, temp removed on finish ---------------

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000300-1-ch1.webm');
	write_file($video, "WEBM\x00silent picture");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);

	my @runs;
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		push @runs, [@cmd];
		File::Slurp::write_file($cmd[-1], 'RIFF....WAVEfmt ');
		return (0, '');
	};

	my $c = FakeCtx->new(params => { action => 'extract', src => $url });
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'a video take extracts');
	is($c->{'res'}{'headers'}{'content_type'}, 'audio/wav', 'the answer is audio/wav');
	my $out = $c->{'reply'}{'file'};
	ok(defined $out && -f $out, 'the extracted WAV is handed to the reply');
	like(join(' ', @{ $runs[0] }), qr/-vn -ac 2 -ar 48000 -c:a pcm_s16le -f wav/,
		'ffmpeg is told to extract 48 kHz stereo PCM');
	$c->res->finish;
	ok(!-e $out, 'the WAV temp is removed when the response finishes');
}

# --- extract refusals -------------------------------------------------------

{
	my $missing = '/manager/studio/take_file?file=' . uri_encode(File::Spec->catfile($folder, 'studio-take-1700000301-1-ch1.webm'));
	my $c = FakeCtx->new(params => { action => 'extract', src => $missing });
	Manager::action_44023($c);
	is($c->{'status'}, 400, 'a missing take is refused');

	my $dir = File::Spec->catdir($folder, 'studio-take-1700000302-1-ch1.webm');
	make_path($dir);
	my $d = FakeCtx->new(params => { action => 'extract', src => '/manager/studio/take_file?file=' . uri_encode($dir) });
	Manager::action_44023($d);
	is($d->{'status'}, 400, 'a directory is refused');

	my $audio = File::Spec->catfile($folder, 'studio-take-1700000303-1-ch1.wav');
	write_file($audio, 'RIFF....WAVEfmt ');
	my $a = FakeCtx->new(params => { action => 'extract', src => '/manager/studio/take_file?file=' . uri_encode($audio) });
	Manager::action_44023($a);
	is($a->{'status'}, 400, 'an audio take is not a video');
	like($a->{'json'}{'error'}, qr/not a video/, 'the refusal says so');

	for my $blob ('data:video/webm;base64,AAAA', '/etc/passwd', '') {
		my $b = FakeCtx->new(params => { action => 'extract', src => $blob });
		Manager::action_44023($b);
		is($b->{'status'}, 400, "a non-URL source is refused: '$blob'");
	}

	# A /file_open URL outside the media roots is refused.
	local *subs::media_path_allowed = sub { 0 };
	my $outside_url = '/file_open?file=' . uri_encode('/etc/passwd');
	my $o = FakeCtx->new(params => { action => 'extract', src => $outside_url });
	Manager::action_44023($o);
	is($o->{'status'}, 400, 'a /file_open path outside the media roots is refused');
}

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000304-1-ch1.webm');
	write_file($video, "WEBM\x00silent");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);

	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local *Manager::studio_video_encode_run = sub {
		return (1, 'Output file #0 does not contain any stream');
	};
	my $c = FakeCtx->new(params => { action => 'extract', src => $url });
	Manager::action_44023($c);
	is($c->{'status'}, 422, 'a video with no audio is 422');
	is($c->{'json'}{'error'}, 'this video has no audio', 'with one clear sentence');
}

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000305-1-ch1.webm');
	write_file($video, "WEBM\x00silent");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);
	my $written;
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local $Manager::studio_video_extract_max_bytes = 8;
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		$written = $cmd[-1];
		File::Slurp::write_file($written, 'x' x 16);
		return (0, '');
	};
	my $c = FakeCtx->new(params => { action => 'extract', src => $url });
	Manager::action_44023($c);
	is($c->{'status'}, 413, 'an oversized extraction is refused');
	ok(defined $written && !-e $written, 'and its temp is removed');
}

# --- bounce: mux the rendered audio onto the silent take ---------------------

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000400-1-ch1.webm');
	write_file($video, "WEBM\x00silent recording");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);
	my $wav = 'RIFF' . ('x' x 4) . 'WAVE' . 'fmt ' . ('y' x 24);
	my $upload = FakeUpload->new(
		name => 'audio', type => 'audio/wav', filename => 'out.wav',
		size => length($wav), bytes => $wav,
	);
	my @runs;
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 3.2 };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		push @runs, [@cmd];
		File::Slurp::write_file($cmd[-1], "WEBM\x00muxed");
		return (0, '');
	};
	my $c = FakeCtx->new(
		params => { action => 'bounce_video', channel => '2', video => $url, video_temp => '1' },
		uploads => [$upload],
	);
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'the bounce is accepted');
	is($c->{'json'}{'ok'}, 1, 'the bounce answers ok');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the bounced take carries a take_file URL');
	like(basename($c->{'json'}{'path'}), qr{-ch2\.webm\z},
		'the new take keeps the video extension and channel');
	is($c->{'json'}{'type'}, 'video/webm', 'the answer names the content type');
	is($c->{'json'}{'duration'}, 3.2, 'the probed duration is reported');
	ok(-f $c->{'json'}{'path'}, 'the muxed file exists');
	ok(!-e $video, 'video_temp removes the input recording');
	is(scalar(() = glob(File::Spec->catfile($folder, 'studio-bounce-*'))), 0,
		'the audio temp is removed');
	like(join(' ', @{ $runs[-1] }), qr/-map 0:v:0 -map 1:a:0 -c:v copy -c:a libopus/,
		'the mux uses the take video and the rendered audio');
}

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000401-1-ch1.webm');
	write_file($video, "WEBM\x00silent recording");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);
	my $wav = 'RIFF' . ('x' x 4) . 'WAVE' . ('y' x 24);
	my $upload = FakeUpload->new(
		name => 'audio', type => 'audio/wav', filename => 'out.wav',
		size => length($wav), bytes => $wav,
	);
	my $out;
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		$out = $cmd[-1];
		return (1, 'mux failed');
	};
	my $c = FakeCtx->new(
		params => { action => 'bounce_video', channel => '1', video => $url, video_temp => '1' },
		uploads => [$upload],
	);
	Manager::action_44023($c);
	is($c->{'status'}, 500, 'a failed mux is refused');
	ok(defined $out && !-e $out, 'the reserved output is removed');
	ok(-e $video, 'and the input recording is left alone');
	is(scalar(() = glob(File::Spec->catfile($folder, 'studio-bounce-*'))), 0,
		'and the audio temp is removed');
}

# --- bounce refusals --------------------------------------------------------

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000402-1-ch1.webm');
	write_file($video, "WEBM\x00silent");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);

	my $none = FakeCtx->new(params => { action => 'bounce_video', video => $url });
	Manager::action_44023($none);
	is($none->{'status'}, 400, 'a bounce with no audio upload is refused');

	my $notwav = FakeUpload->new(
		name => 'audio', type => 'audio/wav', filename => 'out.wav',
		size => 14, bytes => 'not a wav file',
	);
	my $bad = FakeCtx->new(
		params => { action => 'bounce_video', video => $url },
		uploads => [$notwav],
	);
	Manager::action_44023($bad);
	is($bad->{'status'}, 400, 'a non-RIFF upload is refused');
	like($bad->{'json'}{'error'}, qr/RIFF\/WAVE/, 'the refusal names the format');

	my $huge = FakeUpload->new(
		name => 'audio', type => 'audio/wav', filename => 'out.wav',
		size => $Manager::studio_video_take_max_bytes + 1, bytes => 'RIFF',
	);
	my $big = FakeCtx->new(
		params => { action => 'bounce_video', video => $url },
		uploads => [$huge],
	);
	Manager::action_44023($big);
	is($big->{'status'}, 413, 'an oversized upload is refused');

	# A video that is not a recording in the take folder is refused even when
	# its /file_open URL passes the media-root check.
	local *subs::media_path_allowed = sub { 1 };
	my $outside = File::Spec->catfile($outside, 'studio-take-1700000403-1-ch1.webm');
	write_file($outside, "WEBM\x00outside");
	my $wav = FakeUpload->new(
		name => 'audio', type => 'audio/wav', filename => 'out.wav',
		size => 32, bytes => 'RIFF' . ('x' x 4) . 'WAVE' . ('y' x 20),
	);
	my $foreign = FakeCtx->new(
		params => { action => 'bounce_video', video => '/file_open?file=' . uri_encode($outside) },
		uploads => [$wav],
	);
	Manager::action_44023($foreign);
	is($foreign->{'status'}, 400, 'a video outside the take folder is refused');
	like($foreign->{'json'}{'error'}, qr/take folder/, 'the refusal names the take folder');
}

# --- extract: a source range becomes -ss and -t -------------------------------

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000350-1-ch1.webm');
	write_file($video, "WEBM\x00range");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);
	my @runs;
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 100 };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		push @runs, [@cmd];
		File::Slurp::write_file($cmd[-1], 'RIFF....WAVEfmt ');
		return (0, '');
	};
	my $c = FakeCtx->new(params => {
		action => 'extract', src => $url, start => '1.5', duration => '2.5',
	});
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'a ranged extract is accepted');
	my @cmd = @{ $runs[0] };
	my ($ss, $in, $t) = (-1, -1, -1);
	for my $i (0 .. $#cmd) {
		$ss = $i if $cmd[$i] eq '-ss';
		$in = $i if $cmd[$i] eq '-i';
		$t  = $i if $cmd[$i] eq '-t';
	}
	ok($ss >= 0 && $ss < $in, '-ss is before -i');
	ok($t > $in, '-t is after -i');
	is($cmd[$ss + 1], '1.5', 'the start is the requested second');
	is($cmd[$t + 1], '2.5', 'the duration bounds the encode');
	$c->res->finish;
	ok(!-e $c->{'reply'}{'file'}, 'the ranged WAV temp is removed on finish');
}

{
	my $video = File::Spec->catfile($folder, 'studio-take-1700000351-1-ch1.webm');
	write_file($video, "WEBM\x00range");
	my $url = '/manager/studio/take_file?file=' . uri_encode($video);
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local *Manager::studio_video_encode_run = sub { return (0, '') };

	my $before = FakeCtx->new(params => { action => 'extract', src => $url, start => '-1' });
	Manager::action_44023($before);
	is($before->{'status'}, 400, 'a start before zero is refused');
	like($before->{'json'}{'error'}, qr/before the beginning/, 'the refusal says so');

	my $zero = FakeCtx->new(params => { action => 'extract', src => $url, duration => '0' });
	Manager::action_44023($zero);
	is($zero->{'status'}, 400, 'a zero duration is refused');

	my $nan = FakeCtx->new(params => { action => 'extract', src => $url, duration => 'NaN' });
	Manager::action_44023($nan);
	is($nan->{'status'}, 400, 'a non-finite duration is refused');
}

# --- montage: several takes and a gap become one temporary WebM --------------

{
	my $v1 = File::Spec->catfile($folder, 'studio-take-1700000500-1-ch1.webm');
	my $v2 = File::Spec->catfile($folder, 'studio-take-1700000500-2-ch1.webm');
	write_file($v1, "WEBM\x00one");
	write_file($v2, "WEBM\x00two");
	my $u1 = '/manager/studio/take_file?file=' . uri_encode($v1);
	my $u2 = '/manager/studio/take_file?file=' . uri_encode($v2);
	my $segments = '[{"src":"' . $u1 . '","start":1.5,"duration":2},'
		. '{"gap":0.5},'
		. '{"src":"' . $u2 . '","start":0,"duration":3}]';

	my $seen;
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		$seen = [@cmd];
		File::Slurp::write_file($cmd[-1], "WEBM\x00montage");
		return (0, '');
	};
	my $c = FakeCtx->new(params => {
		action => 'montage', channel => '2', segments => $segments,
	});
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'the montage is accepted');
	is($c->{'json'}{'ok'}, 1, 'the montage answers ok');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the montage carries a take_file URL');
	like(basename($c->{'json'}{'path'}), qr{-ch2\.webm\z},
		'the montage is a WebM in the take folder with the channel');
	is($c->{'json'}{'type'}, 'video/webm', 'the answer names the content type');
	is($c->{'json'}{'duration'}, 5.5, 'the answer sums the clips and the gap');
	ok(-f $c->{'json'}{'path'}, 'the montage file exists');
	my $filter = $seen->[10];
	like($filter // '', qr/trim=start=1\.5:duration=2/, 'the first clip is trimmed');
	like($filter // '', qr/color=c=black:s=1280x720:r=15:d=0\.5/, 'the gap is black');
	like($filter // '', qr/concat=n=3:v=1:a=0\[v\]/, 'and the three segments concat');
}

# --- montage refusals and cleanup on failure --------------------------------

{
	my $v1 = File::Spec->catfile($folder, 'studio-take-1700000510-1-ch1.webm');
	write_file($v1, "WEBM\x00one");
	my $u1 = '/manager/studio/take_file?file=' . uri_encode($v1);
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };

	my $empty = FakeCtx->new(params => { action => 'montage', segments => '[]' });
	Manager::action_44023($empty);
	is($empty->{'status'}, 400, 'an empty montage is refused');
	like($empty->{'json'}{'error'}, qr/at least one segment/, 'the refusal says so');

	my $many = '[' . join(',', ('{"gap":0.1}') x 129) . ']';
	my $toomany = FakeCtx->new(params => { action => 'montage', segments => $many });
	Manager::action_44023($toomany);
	is($toomany->{'status'}, 400, 'more than 128 segments is refused');
	like($toomany->{'json'}{'error'}, qr/more than 128/, 'the refusal names the limit');

	my $long = '[{"src":"' . $u1 . '","start":0,"duration":1},{"gap":1800}]';
	my $toolong = FakeCtx->new(params => { action => 'montage', segments => $long });
	Manager::action_44023($toolong);
	is($toolong->{'status'}, 413, 'a montage over 30 minutes is refused');

	my $missing = '/manager/studio/take_file?file='
		. uri_encode(File::Spec->catfile($folder, 'studio-take-1700000599-1-ch1.webm'));
	my $bad = FakeCtx->new(params => {
		action => 'montage',
		segments => '[{"src":"' . $missing . '","start":0,"duration":1}]',
	});
	Manager::action_44023($bad);
	is($bad->{'status'}, 400, 'a missing source is refused');
	like($bad->{'json'}{'error'}, qr/segment 1/, 'the refusal names the segment');

	my $badrange = FakeCtx->new(params => {
		action => 'montage',
		segments => '[{"src":"' . $u1 . '","start":-1,"duration":1}]',
	});
	Manager::action_44023($badrange);
	is($badrange->{'status'}, 400, 'a negative start is refused');

	my $zerolen = FakeCtx->new(params => {
		action => 'montage',
		segments => '[{"src":"' . $u1 . '","start":0,"duration":0}]',
	});
	Manager::action_44023($zerolen);
	is($zerolen->{'status'}, 400, 'a zero duration is refused');

	my $out;
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		$out = $cmd[-1];
		return (1, 'encode failed');
	};
	my $failed = FakeCtx->new(params => {
		action => 'montage',
		segments => '[{"src":"' . $u1 . '","start":0,"duration":1}]',
	});
	Manager::action_44023($failed);
	is($failed->{'status'}, 500, 'a failed montage is refused');
	ok(defined $out && !-e $out, 'the reserved montage output is removed');
	ok(-e $v1, 'and the source take is left alone');
}

# --- concat: run videos become one copied WebM, no re-encode -----------------

{
	my $v1 = File::Spec->catfile($folder, 'studio-take-1700000700-1-ch1.webm');
	my $v2 = File::Spec->catfile($folder, 'studio-take-1700000700-2-ch1.webm');
	write_file($v1, "WEBM\x00run one");
	write_file($v2, "WEBM\x00run two");
	my $u1 = '/manager/studio/take_file?file=' . uri_encode($v1);
	my $u2 = '/manager/studio/take_file?file=' . uri_encode($v2);
	my $clips = '["' . $u1 . '","' . $u2 . '"]';

	my ($seen, $listed);
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 4 };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		$seen = [@cmd];
		my $i = 0;
		$i++ while $i <= $#cmd && $cmd[$i] ne '-i';
		$listed = read_file($cmd[$i + 1]) if $i < $#cmd;
		File::Slurp::write_file($cmd[-1], "WEBM\x00joined");
		return (0, '');
	};
	my $c = FakeCtx->new(params => { action => 'concat', channel => '3', clips => $clips });
	Manager::action_44023($c);

	is($c->{'status'}, 200, 'the concat is accepted');
	is($c->{'json'}{'ok'}, 1, 'the concat answers ok');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the concat carries a take_file URL');
	like(basename($c->{'json'}{'path'}), qr{-ch3\.webm\z},
		'the concat is a WebM in the take folder with the channel');
	is($c->{'json'}{'type'}, 'video/webm', 'the answer names the content type');
	is($c->{'json'}{'duration'}, 4, 'the answer probes the joined video length');
	ok(-f $c->{'json'}{'path'}, 'the concatenated file exists');

	my @cmd = @{ $seen // [] };
	is($cmd[0], '/test/ffmpeg', 'the concat runs the staged encoder');
	is_deeply([@cmd[1 .. 8]],
		['-nostdin', '-v', 'error', '-y', '-f', 'concat', '-safe', '0'],
		'the concat uses the concat demuxer with the safe-path check off');
	is($cmd[9], '-i', 'the temporary list is the input');
	is_deeply([@cmd[11 .. 13]], ['-c:v', 'copy', '-an'],
		'the picture is copied and the audio is dropped');
	is($cmd[14], $c->{'json'}{'path'}, 'the reserved WebM is the output');

	is_deeply([split /\n/, $listed // ''], ["file '$v1'", "file '$v2'"],
		'the list names each run once, in order');
	ok(!-e $cmd[10], 'the temporary concat list is removed');
}

# --- concat refusals and cleanup on failure ----------------------------------

{
	my $v1 = File::Spec->catfile($folder, 'studio-take-1700000710-1-ch1.webm');
	write_file($v1, "WEBM\x00one");
	my $u1 = '/manager/studio/take_file?file=' . uri_encode($v1);
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local *Manager::studio_video_encode_run = sub { return (0, '') };

	my $empty = FakeCtx->new(params => { action => 'concat', clips => '[]' });
	Manager::action_44023($empty);
	is($empty->{'status'}, 400, 'an empty concat is refused');
	like($empty->{'json'}{'error'}, qr/at least one clip/, 'the refusal says so');

	my $many = '[' . join(',', ('"' . $u1 . '"') x 65) . ']';
	my $toomany = FakeCtx->new(params => { action => 'concat', clips => $many });
	Manager::action_44023($toomany);
	is($toomany->{'status'}, 400, 'more than 64 clips is refused');
	like($toomany->{'json'}{'error'}, qr/more than 64/, 'the refusal names the limit');

	my $missing = '/manager/studio/take_file?file='
		. uri_encode(File::Spec->catfile($folder, 'studio-take-1700000799-1-ch1.webm'));
	my $bad = FakeCtx->new(params => { action => 'concat', clips => '["' . $missing . '"]' });
	Manager::action_44023($bad);
	is($bad->{'status'}, 400, 'a missing clip is refused');
	like($bad->{'json'}{'error'}, qr/clip 1/, 'the refusal names the clip');

	# A /file_open URL passes the media-root check but is never a concat clip:
	# this action accepts only the take-file rule, like cleanup.
	local *subs::media_path_allowed = sub { 1 };
	my $outside_file = File::Spec->catfile($outside, 'studio-take-1700000711-1-ch1.webm');
	write_file($outside_file, "WEBM\x00outside");
	my $foreign = FakeCtx->new(params => {
		action => 'concat', clips => '["/file_open?file=' . uri_encode($outside_file) . '"]',
	});
	Manager::action_44023($foreign);
	is($foreign->{'status'}, 400, 'a clip outside the take folder is refused');

	my $dir = File::Spec->catdir($folder, 'studio-take-1700000712-1-ch1.webm');
	make_path($dir);
	my $isdir = FakeCtx->new(params => {
		action => 'concat',
		clips => '["/manager/studio/take_file?file=' . uri_encode($dir) . '"]',
	});
	Manager::action_44023($isdir);
	is($isdir->{'status'}, 400, 'a directory is refused as a clip');

	my $other = File::Spec->catfile($folder, 'notes.webm');
	write_file($other, 'keep me');
	my $plain = FakeCtx->new(params => {
		action => 'concat',
		clips => '["/manager/studio/take_file?file=' . uri_encode($other) . '"]',
	});
	Manager::action_44023($plain);
	is($plain->{'status'}, 400, 'a file that is not a take is refused');
	ok(-e $other, 'and left on disk');
}

{
	my $v1 = File::Spec->catfile($folder, 'studio-take-1700000720-1-ch1.webm');
	write_file($v1, "WEBM\x00one");
	my $u1 = '/manager/studio/take_file?file=' . uri_encode($v1);
	my ($list_path, $out_path);
	local *Manager::studio_export_ffmpeg = sub { '/test/ffmpeg' };
	local *Manager::studio_video_take_duration = sub { 0 };
	local *Manager::studio_video_encode_run = sub {
		my @cmd = @_;
		$list_path = $cmd[10];
		$out_path  = $cmd[-1];
		File::Slurp::write_file($out_path, 'partial');
		return (1, 'Invalid data found when processing input');
	};
	my $c = FakeCtx->new(params => { action => 'concat', clips => '["' . $u1 . '"]' });
	Manager::action_44023($c);
	is($c->{'status'}, 500, 'a refused concat is a failure');
	like($c->{'json'}{'error'}, qr/Invalid data found/,
		"the encoder's own sentence is returned");
	ok(defined $list_path && !-e $list_path, 'the concat list is removed');
	ok(defined $out_path && !-e $out_path, 'the partial output is removed');
	ok(-e $v1, 'and the source take is left alone');
}

# --- cleanup removes a temporary take, never a saved one --------------------

{
	my $temp = File::Spec->catfile($folder, 'studio-take-1700000600-1-ch1.webm');
	write_file($temp, "WEBM\x00temp");
	my $c = FakeCtx->new(params => {
		action => 'cleanup',
		src => '/manager/studio/take_file?file=' . uri_encode($temp),
	});
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'a temporary take is cleaned up');
	is($c->{'json'}{'ok'}, 1, 'cleanup answers ok');
	ok(!-e $temp, 'and the file is gone');

	my $saved = File::Spec->catfile($folder, 'studio-take-1700000601-1-ch1.webm');
	write_file($saved, "WEBM\x00saved");
	my $open = FakeCtx->new(params => {
		action => 'cleanup',
		src => '/file_open?file=' . uri_encode($saved),
	});
	Manager::action_44023($open);
	is($open->{'status'}, 400, 'a saved take named by file_open is refused');
	ok(-e $saved, 'and left on disk');

	my $other = File::Spec->catfile($folder, 'notes.txt');
	write_file($other, 'keep me');
	my $plain = FakeCtx->new(params => {
		action => 'cleanup',
		src => '/manager/studio/take_file?file=' . uri_encode($other),
	});
	Manager::action_44023($plain);
	is($plain->{'status'}, 400, 'a file that is not a take is refused');
	ok(-e $other, 'and left on disk');
}

done_testing();
