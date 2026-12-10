# tests-for: lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/16_bounce.js public/js/manager/studio/01_transport.js
# covers:    POST /manager/studio/take action=bounce_engine renders a
#            transport song flat through the audio engine to a reserved
#            studio-take WAV inside the recording folder: client-sent cmd,
#            path, song, start and duration cannot override the route's own,
#            the socket timeout is sized from the duration, and any engine
#            refusal unlinks the reservation and answers fallback so the
#            page keeps its browser render. The JS helper positions the
#            song at the bounce start with the loop off and never sends a
#            separate start on top of that position.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use File::Spec ();
use File::Basename qw(basename);
use Cwd qw(abs_path);
use Mojo::JSON qw(decode_json encode_json);

my $root = abs_path("$FindBin::Bin/..");

# --- the request/response pieces a route action touches ----------------------

{
	package FakeCtx;
	sub new {
		my ($class, %a) = @_;
		return bless {
			params => $a{'params'} || {},
			status => 200,
		}, $class;
	}
	sub param { return $_[0]->{'params'}{$_[1]} }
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
require JawnOS::Audio::Engine;

my $folder = tempdir(CLEANUP => 1);
local *Manager::studio_take_folder = sub { $folder };

# A fake engine: it records the flat command, writes WAV bytes to the
# reserved path on the modes that render, and answers like the socket would.
my ($captured, $timeout_seen, $engine_mode, $engine_reply);
local *JawnOS::Audio::Engine::audio_engine_command = sub {
	my ($request, $timeout) = @_;
	$captured = $request;
	$timeout_seen = $timeout;
	if ($engine_mode eq 'ok') {
		write_file($request->{'path'}, "RIFF\x00\x00\x00\x00WAVEfmt ");
		return $engine_reply;
	}
	if ($engine_mode eq 'partial') {
		write_file($request->{'path'}, 'partial bounce');
		return $engine_reply;
	}
	return $engine_reply;
};

sub bounce_call {
	my (%params) = @_;
	$captured = undef;
	$timeout_seen = undef;
	my $c = FakeCtx->new(params => { action => 'bounce_engine', %params });
	Manager::action_44023($c);
	return $c;
}

sub song_json {
	my (%fields) = @_;
	return encode_json(\%fields);
}

# --- a rendered bounce: flat command, reserved path, route-owned fields -----

{
	$engine_mode = 'ok';
	$engine_reply = { ok => 1, frames => 480000, rate => 48000, duration => 10, start => 2.5 };
	my $c = bounce_call(
		song_json => song_json(
			cmd        => 'transport',
			path       => '/evil.wav',
			song       => { clips => [{ file => '/nested.wav' }] },
			start      => 99,
			duration   => 99,
			position   => 2.5,
			bpm        => 120,
			loop_start => 4,
			loop_end   => 8,
			clips      => [{ file => '/in.wav', channel => 1 }],
		),
		start    => '2.5',
		duration => '10',
	);
	is($c->{'status'}, 200, 'a bounced render is accepted');
	is($c->{'json'}{'ok'}, 1, 'the bounce answers ok');
	like(basename($c->{'json'}{'path'}), qr{\Astudio-take-\d+-\d+\.wav\z},
		'the output is a reserved take name');
	is(File::Spec->catfile($folder, basename($c->{'json'}{'path'})), $c->{'json'}{'path'},
		'inside the recording folder, where take_file serves it');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the answer carries a take_file URL');
	is($c->{'json'}{'frames'}, 480000, 'frames ride the engine answer');
	is($c->{'json'}{'rate'}, 48000, 'and so does the rate');
	is($c->{'json'}{'duration'}, 10, 'the rendered duration is reported');
	is($c->{'json'}{'start'}, 2.5, 'and the rendered start');
	ok(-f $c->{'json'}{'path'}, 'the rendered file exists');

	is($captured->{'cmd'}, 'bounce', 'the route sets the bounce command, not the song');
	is($captured->{'path'}, $c->{'json'}{'path'}, 'the route sets the reserved path, not the song');
	ok(!exists $captured->{'song'}, 'a nested client song is stripped, so the song rides flat');
	is($captured->{'start'}, 2.5, 'the request start wins over a song start');
	is($captured->{'duration'}, 10, 'the request duration wins over a song duration');
	is($captured->{'position'}, 2.5, 'the song position rides flat');
	is($captured->{'bpm'}, 120, 'the song tempo rides flat');
	is_deeply($captured->{'clips'}, [{ file => '/in.wav', channel => 1 }],
		'the song clips ride flat and untouched');
	is($timeout_seen, 120, 'a short duration clamps the socket timeout to the 120 second floor');
}

# --- a long duration sizes the timeout; no duration uses the default --------

{
	$engine_mode = 'ok';
	$engine_reply = { ok => 1, frames => 48000000, rate => 48000, duration => 1000, start => 0 };
	my $c = bounce_call(
		song_json => song_json(clips => [{ file => '/in.wav' }], position => 0),
		duration  => '1000',
	);
	is($c->{'json'}{'ok'}, 1, 'a long bounce is accepted');
	is($timeout_seen, 1800, 'a long duration clamps the socket timeout at 1800 seconds');
	ok(!exists $captured->{'start'}, 'no start is sent when the request names none');

	$captured = undef;
	$engine_reply = { ok => 1, frames => 96000, rate => 48000 };
	$c = bounce_call(
		song_json => song_json(clips => [{ file => '/in.wav' }], position => 3),
	);
	is($c->{'json'}{'ok'}, 1, 'a bounce to the content end is accepted');
	is($timeout_seen, 600, 'without a duration the socket timeout defaults to 600 seconds');
	ok(!exists $captured->{'duration'}, 'no duration is sent when the request names none');
	is($c->{'json'}{'duration'}, 2, 'its duration is derived from frames over rate');
	is($c->{'json'}{'start'}, 3, 'its start falls back to the song position');
}

# --- a refusal unlinks the reservation and flags the browser fallback -------

{
	$engine_mode = 'partial';
	$engine_reply = { ok => 0, error => 'bounce needs "duration": a looped song never ends' };
	my $c = bounce_call(
		song_json => song_json(clips => [{ file => '/in.wav' }], loop_start => 0, loop_end => 0),
		duration  => '5',
	);
	is($c->{'status'}, 502, 'an engine refusal is a bad bounce, not a bad request');
	is($c->{'json'}{'ok'}, 0, 'the refusal answers not ok');
	is($c->{'json'}{'fallback'}, 1, 'the refusal flags the browser fallback');
	like($c->{'json'}{'error'}, qr/looped song/, 'the engine sentence rides the answer');
	ok(defined $captured->{'path'} && !-e $captured->{'path'},
		'the partial reservation is unlinked');

	$engine_mode = 'refuse';
	$engine_reply = { ok => 0, error => $JawnOS::Audio::Engine::audio_engine_not_running };
	$c = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
	is($c->{'status'}, 503, 'an unavailable engine is a service refusal');
	is($c->{'json'}{'fallback'}, 1, 'an unavailable engine also flags the fallback');
	ok(!-e $captured->{'path'}, 'and its reservation is unlinked');
}

# --- refusals before the engine: folder, song shape, seconds -----------------

{
	$engine_mode = 'ok';
	$engine_reply = { ok => 1, frames => 1, rate => 48000, duration => 1, start => 0 };

	my $before = scalar(() = glob(File::Spec->catfile($folder, 'studio-take-*.wav')));

	my $c = bounce_call(song_json => '[]');
	is($c->{'status'}, 400, 'a non-object song is refused');
	is($c->{'json'}{'fallback'}, 1, 'with the fallback flag');
	ok(!defined $captured, 'and the engine is never called');

	$c = bounce_call(song_json => 'not json');
	is($c->{'status'}, 400, 'an undecodable song is refused');

	$c = bounce_call(duration => '5');
	is($c->{'status'}, 400, 'a missing song is refused');

	for my $bad (
		{ start => '-1', label => 'a negative start' },
		{ start => 'soon', label => 'a non-numeric start' },
		{ duration => '0', label => 'a zero duration' },
		{ duration => '-2', label => 'a negative duration' },
		{ duration => 'long', label => 'a non-numeric duration' },
	) {
		my %params = (song_json => song_json(clips => [{ file => '/in.wav' }]));
		$params{ $bad->{'label'} =~ /duration/ ? 'duration' : 'start' } =
			$bad->{'label'} =~ /duration/ ? $bad->{'duration'} : $bad->{'start'};
		$c = bounce_call(%params);
		is($c->{'status'}, 400, "$bad->{'label'} is refused");
		is($c->{'json'}{'fallback'}, 1, 'with the fallback flag');
	}
	ok(!defined $captured, 'and the engine is still never called');
	is(scalar(() = glob(File::Spec->catfile($folder, 'studio-take-*.wav'))), $before,
		'no refusal reserves a file');

	{
		local *Manager::studio_take_folder = sub { '' };
		$c = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
		is($c->{'status'}, 503, 'no recording folder is a service refusal, like bounce_video');
		like($c->{'json'}{'error'}, qr/no recording folder is set, so a bounce has nowhere to go/,
			'in bounce_video\'s sentence');
		is($c->{'json'}{'fallback'}, 1, 'with the fallback flag');
		ok(!defined $captured, 'and the engine is never called');
	}
}

# --- the JS wiring: reused builder, loop off, no doubled start ---------------

{
	my $bounce = read_file("$root/public/js/manager/studio/16_bounce.js");
	my $transport = read_file("$root/public/js/manager/studio/01_transport.js");

	like($bounce, qr/async function studioBounceEngineRender\(start, duration, builder\)/,
		'the JS engine render helper exists');
	like($bounce, qr/await studioEngineTransportSongFields\(from\)/,
		'it builds the song through the shared transport builder');
	like($bounce, qr/song\.loop_start = 0;/, 'the loop start is off');
	like($bounce, qr/song\.loop_end = 0;/, 'the loop end is off');
	unlike($bounce, qr/studioBounceEngineRender[\s\S]{0,4000}body\.append\('start',/,
		'no start is posted beside the position (the engine would add both)');
	like($bounce, qr/body\.append\('action', 'bounce_engine'\)[\s\S]{0,120}body\.append\('song_json', JSON\.stringify\(song\)\)/,
		'the flat song rides as song_json');
	like($bounce, qr/result\.fallback\) \{ return null; \}/, 'a fallback answer returns null');

	like($transport, qr/async function studioEngineTransportSongFields\(pos, gain_override\)/,
		'the transport wrapper lives beside the start builders');
	like($transport, qr/fields\.clips = await studioEngineClipStageAll\(plan\);/,
		'and reuses the start staging');
	like($transport, qr/fields\.synth_clips = studioEngineSynthClipPlan\(\);/,
		'and the synth clip plan');

	like($bounce, qr/await studioBounceEngineRender\(from, to - from, studioBounceEngineChannelSong\(ch\)\)[\s\S]{0,300}else \{[\s\S]{0,200}await studioBounceSpan\(c, takes, from, to\)/,
		'the selection tries the engine and falls back to the span render');
}

done_testing();
