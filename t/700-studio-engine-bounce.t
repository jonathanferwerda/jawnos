# tests-for: lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/16_bounce.js public/js/manager/studio/01_transport.js
# covers:    POST /manager/studio/take bounce_engine starts an asynchronous
#            engine bounce job flat to a reserved studio-take WAV inside the
#            recording folder (client-sent cmd, path, song, start and
#            duration cannot override the route's own; the ack is short),
#            bounce_status polls it (running relays frames, done verifies
#            the file and reports it, error/cancelled/down unlinks and
#            answers fallback), and bounce_abort stops it and unlinks.
#            Status/abort paths are re-derived from the recording folder
#            and the reserved basename, never trusted as given. The JS
#            helper positions the song at the bounce start with the loop
#            off and never sends a separate start on top of that position.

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

# A fake engine speaking the asynchronous bounce protocol: it records every
# command, answers a start with a job ack, and answers status/abort from
# the replies the test stages.
my ($captured, $timeout_seen, $bounce_reply, $status_reply);
local *JawnOS::Audio::Engine::audio_engine_command = sub {
	my ($request, $timeout) = @_;
	$captured = $request;
	$timeout_seen = $timeout;
	my $cmd = $request->{'cmd'} // '';
	return $bounce_reply if $cmd eq 'bounce';
	return $status_reply if $cmd eq 'bounce_status';
	return { ok => 1, cmd => 'bounce_abort', job => $request->{'job'} }
		if $cmd eq 'bounce_abort';
	return { ok => 0, error => 'unknown fake command' };
};

sub take_call {
	my ($action, %params) = @_;
	$captured = undef;
	$timeout_seen = undef;
	my $c = FakeCtx->new(params => { action => $action, %params });
	Manager::action_44023($c);
	return $c;
}

sub bounce_call { return take_call('bounce_engine', @_) }
sub status_call { return take_call('bounce_status', @_) }
sub abort_call  { return take_call('bounce_abort', @_) }

sub song_json {
	my (%fields) = @_;
	return encode_json(\%fields);
}

sub ack_bounce {
	$bounce_reply = { ok => 1, cmd => 'bounce', job => 7, path => 'the reserved path' };
}

# --- the start ack: flat command, reserved path, route-owned fields ---------

{
	ack_bounce();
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
		duration => '1000',
	);
	is($c->{'status'}, 200, 'a started bounce is accepted');
	is($c->{'json'}{'ok'}, 1, 'the start answers ok');
	is($c->{'json'}{'job'}, 7, 'the job number rides the ack');
	ok(!exists $c->{'json'}{'frames'}, 'the ack carries no frames yet');
	like(basename($c->{'json'}{'path'}), qr{\Astudio-take-\d+-\d+\.wav\z},
		'the output is a reserved take name');
	is(File::Spec->catfile($folder, basename($c->{'json'}{'path'})), $c->{'json'}{'path'},
		'inside the recording folder, where take_file serves it');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the answer carries a take_file URL');
	ok(-e $c->{'json'}{'path'}, 'the reservation exists while the job runs');

	is($captured->{'cmd'}, 'bounce', 'the route sets the bounce command, not the song');
	is($captured->{'path'}, $c->{'json'}{'path'}, 'the route sets the reserved path, not the song');
	ok(!exists $captured->{'song'}, 'a nested client song is stripped, so the song rides flat');
	is($captured->{'start'}, 2.5, 'the request start wins over a song start');
	is($captured->{'duration'}, 1000, 'the request duration wins over a song duration');
	is($captured->{'position'}, 2.5, 'the song position rides flat');
	is($captured->{'bpm'}, 120, 'the song tempo rides flat');
	is_deeply($captured->{'clips'}, [{ file => '/in.wav', channel => 1 }],
		'the song clips ride flat and untouched');
	is($timeout_seen, 30, 'the start ack waits a short timeout however long the song is');
}

# --- start refusals unlink the reservation and flag the fallback ------------

{
	$bounce_reply = { ok => 0, error => 'bounce needs "song": a transport song' };
	my $c = bounce_call(
		song_json => song_json(clips => [{ file => '/in.wav' }]),
		duration  => '5',
	);
	is($c->{'status'}, 502, 'an engine refusal at the ack is a bad bounce, not a bad request');
	is($c->{'json'}{'ok'}, 0, 'the refusal answers not ok');
	is($c->{'json'}{'fallback'}, 1, 'the refusal flags the browser fallback');
	like($c->{'json'}{'error'}, qr/needs "song"/, 'the engine sentence rides the answer');
	ok(defined $captured->{'path'} && !-e $captured->{'path'},
		'the reservation is unlinked');

	$bounce_reply = { ok => 0, error => $JawnOS::Audio::Engine::audio_engine_not_running };
	$c = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
	is($c->{'status'}, 503, 'an unavailable engine at the start is a service refusal');
	is($c->{'json'}{'fallback'}, 1, 'with the fallback flag');
	ok(!-e $captured->{'path'}, 'and its reservation is unlinked');
}

# --- polling: running relays frames; done reports the verified file ---------

{
	ack_bounce();
	my $started = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
	my $path = $started->{'json'}{'path'};

	$status_reply = { ok => 1, cmd => 'bounce_status', job => 7, state => 'running', frames => 12345 };
	my $c = status_call(job => 7, path => $path);
	is($c->{'status'}, 200, 'a running poll is accepted');
	is($c->{'json'}{'ok'}, 1, 'the poll answers ok');
	is($c->{'json'}{'state'}, 'running', 'the running state rides the poll');
	is($c->{'json'}{'job'}, 7, 'and the job number');
	is($c->{'json'}{'frames'}, 12345, 'and the rendered frame count');
	is($captured->{'cmd'}, 'bounce_status', 'the engine is asked for bounce_status');
	is($captured->{'job'}, 7, 'with the polled job');
	is($timeout_seen, 30, 'the poll waits a short timeout too');
	ok(-e $path, 'a running poll keeps the reservation');

	# Done with the reservation still empty is not a take: the route refuses
	# it (and unlinks) rather than handing the page an empty WAV.
	$captured = undef;
	$status_reply = { ok => 1, cmd => 'bounce_status', job => 7, state => 'done',
		frames => 480000, rate => 48000, duration => 10, start => 2.5 };
	$c = status_call(job => 7, path => $path);
	is($c->{'status'}, 502, 'a done job over an empty file is refused');
	is($c->{'json'}{'fallback'}, 1, 'with the fallback flag');
	ok(!-e $path, 'and the empty reservation is unlinked');

	ack_bounce();
	$started = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
	$path = $started->{'json'}{'path'};
	write_file($path, "RIFF\x00\x00\x00\x00WAVEfmt " . ('x' x 80));

	$status_reply = { ok => 1, cmd => 'bounce_status', job => 7, state => 'done',
		frames => 480000, rate => 48000, duration => 10, start => 2.5 };
	$c = status_call(job => 7, path => $path);
	is($c->{'status'}, 200, 'a done poll is accepted');
	is($c->{'json'}{'state'}, 'done', 'the done state rides the poll');
	is($c->{'json'}{'path'}, $path, 'and the reserved path');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'and its take_file URL');
	is($c->{'json'}{'frames'}, 480000, 'frames ride the done answer');
	is($c->{'json'}{'rate'}, 48000, 'and so does the rate');
	is($c->{'json'}{'duration'}, 10, 'the rendered duration is reported');
	is($c->{'json'}{'start'}, 2.5, 'and the rendered start');
	ok(-f $path && (-s $path) > 44, 'the finished file is kept');

	# A done reply without duration/start derives both from what it gave.
	ack_bounce();
	$started = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
	$path = $started->{'json'}{'path'};
	write_file($path, 'x' x 100);
	$status_reply = { ok => 1, cmd => 'bounce_status', job => 7, state => 'done',
		frames => 96000, rate => 48000 };
	$c = status_call(job => 7, path => $path);
	is($c->{'json'}{'duration'}, 2, 'duration falls back to frames over rate');
	is($c->{'json'}{'start'}, 0, 'start falls back to zero');
}

# --- terminal polls unlink and flag the fallback ----------------------------

{
	for my $case (
		{ label => 'an errored job', state => 'error',
			reply => { ok => 1, state => 'error',
				error => 'bounce needs "duration": a looped song never ends' },
			error_re => qr/looped song/, status => 502 },
		{ label => 'a cancelled job', state => 'cancelled',
			reply => { ok => 1, state => 'cancelled', frames => 12, error => 'cancelled' },
			error_re => qr/\Acancelled\z/, status => 502 },
		{ label => 'an unknown job', state => 'missing',
			reply => { ok => 0, error => 'no such bounce job' },
			error_re => qr/no such bounce job/, status => 502 },
		{ label => 'an engine gone mid-poll', state => 'down',
			reply => { ok => 0, error => $JawnOS::Audio::Engine::audio_engine_not_running },
			error_re => qr/not running/, status => 503 },
	) {
		ack_bounce();
		my $started = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
		my $path = $started->{'json'}{'path'};
		write_file($path, 'partial bounce');
		$status_reply = { cmd => 'bounce_status', job => 7, %{$case->{'reply'}} };
		my $c = status_call(job => 7, path => $path);
		is($c->{'status'}, $case->{'status'}, "$case->{'label'} is refused at the poll");
		is($c->{'json'}{'ok'}, 0, 'with not ok');
		is($c->{'json'}{'fallback'}, 1, "$case->{'label'} flags the fallback");
		like($c->{'json'}{'error'}, $case->{'error_re'}, 'and carries its sentence');
		ok(!-e $path, "$case->{'label'} unlinks the reservation");
	}
}

# --- status/abort paths are re-derived, never trusted ------------------------

{
	my $outside = tempdir(CLEANUP => 1);
	my $foreign = File::Spec->catfile($outside, 'studio-take-1700000000-9.wav');
	write_file($foreign, 'keep me');

	my $c = status_call(job => 7, path => $foreign);
	is($c->{'status'}, 400, 'a take file in another folder is refused at the poll');
	is($c->{'json'}{'fallback'}, 1, 'with the fallback flag');
	ok(!defined $captured, 'and the engine is never called');
	ok(-e $foreign, 'and the foreign file is left alone');

	my $traversal = File::Spec->catfile($folder, '..',
		basename($outside), 'studio-take-1700000000-9.wav');
	$c = status_call(job => 7, path => $traversal);
	is($c->{'status'}, 400, 'a traversal path is refused at the poll');
	ok(!defined $captured, 'and the engine is still never called');
	ok(-e $foreign, 'and the traversed-to file is left alone');

	$c = status_call(job => 7, path => 'studio-take-1700000000-9.wav');
	is($c->{'status'}, 400, 'a bare basename is refused at the poll');
	ok(!defined $captured, 'and the engine is still never called');

	my $wrong_name = File::Spec->catfile($folder, 'notes.wav');
	write_file($wrong_name, 'keep me too');
	$c = status_call(job => 7, path => $wrong_name);
	is($c->{'status'}, 400, 'a non-take name in the folder is refused at the poll');
	ok(-e $wrong_name, 'and it is left alone');

	$c = status_call(path => $foreign);
	is($c->{'status'}, 400, 'a poll with no job is refused');
	ok(!defined $captured, 'and the engine is never called');

	$c = abort_call(job => 7, path => $foreign);
	is($c->{'status'}, 400, 'a foreign path is refused at the abort');
	ok(!defined $captured, 'and the engine is never called');
	ok(-e $foreign, 'and nothing is unlinked');
}

# --- abort: best-effort engine stop, reservation unlinked --------------------

{
	ack_bounce();
	my $started = bounce_call(song_json => song_json(clips => [{ file => '/in.wav' }]));
	my $path = $started->{'json'}{'path'};
	write_file($path, 'partial bounce');

	my $c = abort_call(job => 7, path => $path);
	is($c->{'status'}, 200, 'an abort is accepted');
	is($c->{'json'}{'ok'}, 1, 'the abort answers ok');
	is($c->{'json'}{'job'}, 7, 'with the job number');
	is($captured->{'cmd'}, 'bounce_abort', 'the engine is told to abort the job');
	is($captured->{'job'}, 7, 'with the aborted job');
	ok(!-e $path, 'and the reservation is unlinked');
}

# --- refusals before the engine: folder, song shape, seconds -----------------

{
	ack_bounce();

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

		$c = status_call(job => 7, path => '/anywhere/studio-take-1700000000-1.wav');
		is($c->{'status'}, 503, 'a poll with no recording folder is a service refusal');
		ok(!defined $captured, 'and the engine is never called');
	}
}

# --- the JS wiring: reused builder, loop off, poll loop, no doubled start ----

{
	my $bounce = read_file("$root/public/js/manager/studio/16_bounce.js");
	my $transport = read_file("$root/public/js/manager/studio/01_transport.js");

	like($bounce, qr/async function studioBounceEngineRender\(start, duration, builder, status_text\)/,
		'the JS engine render helper exists');
	like($bounce, qr/await studioEngineTransportSongFields\(from\)/,
		'it builds the song through the shared transport builder');
	like($bounce, qr/song\.loop_start = 0;/, 'the loop start is off');
	like($bounce, qr/song\.loop_end = 0;/, 'the loop end is off');
	unlike($bounce, qr/studioBounceEngineRender[\s\S]{0,6000}start_fields\.start/,
		'no start is posted beside the position (the engine would add both)');
	like($bounce, qr/studioBounceEnginePost\('bounce_engine', start_fields\)/,
		'the flat song starts the job');
	like($bounce, qr/song_json: JSON\.stringify\(song\)/, 'the flat song rides as song_json');
	like($bounce, qr/ack\.job === undefined/, 'an ack without a job yields null');
	like($bounce, qr/studioBounceEnginePost\('bounce_status', \{ job: job, path: path \}\)/,
		'the job is polled by status');
	like($bounce, qr/studioVideoBounceWait\(1000\)/, 'the poll waits a second between calls');
	like($bounce, qr/status\.state === 'done'/, 'a done job resolves the render');
	like($bounce, qr/studioBounceEnginePost\('bounce_abort'/, 'one post helper serves the abort');
	like($bounce, qr/Date\.now\(\) > deadline\) \{[\s\S]{0,120}studioBounceEngineAbort\(job, path\);/,
		'an exceeded deadline aborts the job');
	like($bounce, qr/cancelled\.cancelled = true;/, 'a user cancel throws cancelled');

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
