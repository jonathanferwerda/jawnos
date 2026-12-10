# tests-for: lib/JawnOS/Video/Engine.pm perl/Music/04_music_websockets.pl public/js/manager/studio/21_video_engine.js public/js/manager/studio/22_video_switcher.js templates/studio/markup.html.ep perl/help/topics_apps.pl
# covers:    Recording the engine's program. The engine client's record request
#            (on true with a path and quality, on false with neither), the
#            WebSocket's reservation of a .webm take, its cleanup when the
#            engine refuses, the explicit on check, the headless overlay spec
#            path, the Record button and its JS state, the saved take joining the
#            switcher, and the help topic. No live engine, socket or renderer.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Spec ();
use File::Temp qw(tempdir);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use URI::Encode qw(uri_encode);
use Mojo::JSON qw(decode_json true false);

use JawnOS::Video::Engine ();

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

# --- the engine client's request shape ---------------------------------------
{
	my @sent;
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @sent, $_[0];
		return { ok => 1, armed => 1 };
	};

	my $started = JawnOS::Video::Engine::video_engine_record(1, '/tmp/a take.webm', 30);
	is($started->{'ok'}, 1, 'record on relays the decoded reply');
	is($sent[0]{'cmd'}, 'video', 'record is a video command');
	is($sent[0]{'action'}, 'record', 'with the record action');
	ok($sent[0]{'on'}, 'and on true');
	is($sent[0]{'path'}, '/tmp/a take.webm', 'a start names the reserved file');
	is($sent[0]{'crf'}, 30, 'and the quality');

	JawnOS::Video::Engine::video_engine_record(0);
	is($sent[1]{'action'}, 'record', 'record off is a record command');
	ok(!$sent[1]{'on'}, 'with on false');
	ok(!exists $sent[1]{'path'}, 'and no path');
	ok(!exists $sent[1]{'crf'}, 'and no quality');

	JawnOS::Video::Engine::video_engine_record(1);
	ok(!exists $sent[2]{'path'}, 'a start with no path omits it');
	ok(!exists $sent[2]{'crf'}, 'and omits the quality');
}

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package VideoRecordFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package VideoRecordFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return VideoRecordFakeRoutes->new(shift) }
}

package main;

$APP = VideoRecordFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# --- the record dispatch over the helper -------------------------------------
{
	my @calls;
	my $folder = tempdir(CLEANUP => 1);
	my $made = 0;
	my $reply = { ok => 1, armed => 1 };

	local *Manager::studio_take_folder = sub { return $folder };
	local *Manager::studio_video_take_reserve = sub {
		my ($dir, $ch, $ext) = @_;
		$made++;
		my $path = File::Spec->catfile($dir, "studio-take-1-$made-ch$ch.$ext");
		sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0666)
			or return ("the test could not reserve a take: $!", undef);
		close $fh;
		return (undef, $path);
	};
	local *JawnOS::Video::Engine::video_engine_record = sub {
		push @calls, [@_];
		return $reply;
	};

	my $started = Manager::studio_video_command('record', { on => true });
	my $reserved = File::Spec->catfile($folder, 'studio-take-1-1-ch1.webm');
	is($started->{ok}, 1, 'record on relays an ok reply');
	is_deeply($calls[-1], [ 1, $reserved, 30 ],
		'record on reserves a .webm and passes the default quality');
	is($started->{path}, $reserved, 'the ok reply carries the reserved path');
	is($started->{src}, '/manager/studio/take_file?file=' . uri_encode($reserved),
		'and the take file URL the switcher can use');
	is($started->{armed}, 1, 'an armed engine reply is reported as armed');

	$reply = { ok => 1 };
	my $stopped = Manager::studio_video_command('record', { on => false });
	is_deeply($calls[-1], [0], 'record off calls the engine with no path');
	ok(!exists $stopped->{path}, 'a stop reply is not given a new take path');

	$reply = { ok => 0, error => 'the video engine is not running on this machine' };
	my $refused = Manager::studio_video_command('record', { on => true });
	my $refused_path = File::Spec->catfile($folder, 'studio-take-1-3-ch1.webm');
	is($refused->{error}, 'the video engine is not running on this machine',
		'a refused record relays the engine sentence');
	ok(!-e $refused_path, 'and removes the empty reservation');
}

# --- a missing recording folder is one clear sentence ------------------------
{
	local *Manager::studio_take_folder = sub { return '' };
	local *JawnOS::Video::Engine::video_engine_record = sub {
		die 'the engine must not be dialled without a folder';
	};
	my $answer = Manager::studio_video_command('record', { on => true });
	is($answer->{ok}, 0, 'no recording folder refuses the record');
	like($answer->{error}, qr/recording folder/, 'the refusal names the folder');
}

# --- the local O_EXCL reservation when the upload helper is absent -----------
{
	my @calls;
	my $folder = tempdir(CLEANUP => 1);
	local *Manager::studio_take_folder = sub { return $folder };
	local *subs::path_name = sub { return $_[0] };
	local *JawnOS::Video::Engine::video_engine_record = sub {
		push @calls, [@_];
		return { ok => 1 };
	};
	undef &Manager::studio_video_take_reserve
		if defined &Manager::studio_video_take_reserve;

	my $answer = Manager::studio_video_command('record', { on => true });
	like($answer->{path}, qr{\A\Q$folder\E/studio-take-\d+-\d+\.webm\z},
		'the fallback reserves studio-take-<epoch>-<n>.webm in the folder');
	ok(-e $answer->{path}, 'the reservation exists before the engine is called');

	# A refusal removes what the fallback reserved, leaving no phantom take.
	my $path = $answer->{path};
	unlink $path;
	local *JawnOS::Video::Engine::video_engine_record = sub {
		push @calls, [@_];
		return { ok => 0, error => 'no engine' };
	};
	my $refused = Manager::studio_video_command('record', { on => true });
	is($refused->{error}, 'no engine', 'a refused fallback reservation is relayed');
	ok(!-e $calls[-1][1], 'and the reserved file is removed');
}

# --- an explicit on is required ----------------------------------------------
{
	local *Manager::studio_take_folder = sub { die 'no folder should be read' };
	my $missing = Manager::studio_video_command('record', {});
	is($missing->{ok}, 0, 'record without on is refused');
	like($missing->{error}, qr/true or false/, 'the refusal asks for true or false');

	my $word = Manager::studio_video_command('record', { on => 'maybe' });
	is($word->{ok}, 0, 'a word that is not a boolean is refused');
	like($word->{error}, qr/true or false/, 'with the same sentence');
}

# --- an empty overlay still clears -------------------------------------------
{
	my @sent;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @sent, $_[0];
		return { ok => 1 };
	};
	my $answer = Manager::studio_video_command('overlay', {});
	is($answer->{ok}, 1, 'an empty overlay clears the engine overlay');
	is_deeply($sent[0], { cmd => 'video', action => 'overlay' },
		'and sends the clear, not a render');
}

# --- the headless overlay spec -----------------------------------------------
# TODO: lib/JawnOS/Video/Overlay.pm is being written by another agent. When it
# lands, enable this subtest; it is skipped, not deleted, while the file is
# absent so the rest of the record work still runs.
my $overlay_module = "$root/lib/JawnOS/Video/Overlay.pm";
SKIP: {
	skip "TODO: $overlay_module is not present yet; another agent is writing it", 4
		unless -f $overlay_module;
	require JawnOS::Video::Overlay;
	my @sent;
	my $rendered;
	my $cleaned;
	local *JawnOS::Video::Overlay::render = sub {
		$rendered = $_[0];
		return (undef, '/tmp/studio-overlay.rgba', 320, 200);
	};
	local *JawnOS::Video::Overlay::cleanup = sub { $cleaned = $_[0]; return 1 };
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @sent, $_[0];
		return { ok => 1, overlay => 1 };
	};

	my $spec = { text => 'hello' };
	my $answer = Manager::studio_video_command('overlay', { spec => $spec });
	is($answer->{'ok'}, 1, 'a spec overlay relays the engine reply');
	is_deeply($rendered, $spec, 'the spec is handed to the renderer');
	is_deeply($sent[0], {
		cmd     => 'video',
		action  => 'overlay',
		path    => '/tmp/studio-overlay.rgba',
		width   => 320,
		height  => 200,
		x       => 0,
		y       => 0,
		opacity => 100,
	}, 'the engine gets the rendered path, size and defaults');
	is($cleaned, '/tmp/studio-overlay.rgba',
		'the rendered file is removed once the engine has it');
}

# --- a seek is forwarded as a sample count, clamped ------------------------
{
	my @sent;
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @sent, $_[0];
		return { ok => 1, seek => 'relayed' };
	};

	my $answer = Manager::studio_video_command('seek', { seconds => 1.5 });
	is_deeply($sent[0], {
		cmd           => 'video',
		action        => 'seek',
		master_sample => 72000,
		rate          => 48000,
	}, 'seek converts seconds to a 48 kHz sample count');
	is($answer->{seek}, 'relayed', 'the engine reply is returned unchanged');

	Manager::studio_video_command('seek', { seconds => 25 * 3600 });
	is($sent[1]{master_sample}, 24 * 3600 * 48000, 'a seek is clamped to 24 hours');

	my $before = scalar @sent;
	for my $bad (undef, -1, 'NaN', '1e400', {}, []) {
		my $refused = Manager::studio_video_command('seek', { seconds => $bad });
		is($refused->{ok}, 0, 'a bad seek is refused');
		like($refused->{error}, qr/number of seconds/, 'and says what it needs');
	}
	is(scalar @sent, $before, 'a bad seek never reaches the engine');
}

# --- pause and resume are forwarded for the bounce's frame lock ------------
{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_pause = sub {
		push @calls, 'pause';
		return { ok => 1, action => 'pause' };
	};
	local *JawnOS::Video::Engine::video_engine_resume = sub {
		push @calls, 'resume';
		return { ok => 1, action => 'resume' };
	};
	my $paused = Manager::studio_video_command('pause', {});
	my $resumed = Manager::studio_video_command('resume', {});
	is_deeply(\@calls, ['pause', 'resume'], 'pause and resume reach the engine');
	is($paused->{action}, 'pause', 'the pause reply is returned');
	is($resumed->{action}, 'resume', 'the resume reply is returned');
}

# --- clearing the seek clock puts a bounce back on the wall clock ----------
{
	my $called = 0;
	local *JawnOS::Video::Engine::video_engine_clock_clear = sub {
		$called++;
		return { ok => 1, clock => { mode => 'wall' } };
	};
	my $answer = Manager::studio_video_command('clock', {});
	is($called, 1, 'clock clears the master clock');
	is($answer->{clock}{mode}, 'wall', 'the wall-mode reply is returned');
}

my $markup = slurp("$root/templates/studio/markup.html.ep");
my $engine = slurp("$root/public/js/manager/studio/21_video_engine.js");
my $switcher = slurp("$root/public/js/manager/studio/22_video_switcher.js");

like($markup, qr/id="studio_video_record"/, 'the markup carries the Record button');
like($markup, qr/id="studio_video_record"[^\n]*class="studio_video_record hover"/,
	'with its class');
like($markup, qr/id="studio_video_record"[^\n]*aria-pressed="false"/,
	'starting unpressed');
like($markup, qr/id="studio_video_record"[^\n]*Record the program to a video take/,
	'and a translatable hint');
like($markup, qr/class="studio_video_preview_controls"[\s\S]*id="studio_video_record"[\s\S]*?<\/div>/,
	'the button sits with the preview controls');

like($engine, qr/var studioVideoEngineRecording = false/, 'recording has its own state');
like($engine, qr/var studioVideoEngineRecordingPath = ''/, 'the reserved path is kept');
like($engine, qr/var studioVideoEngineRecordingSrc = ''/, 'the take URL is kept');
like($engine, qr/var studioVideoEngineRecordings = \[\]/, 'saved takes have a list');
like($engine, qr/function studioVideoEngineRecord\(on, handlers\)/, 'record is a function');
like($engine, qr/action: 'record', on: !!on/, 'record sends the on flag');
like($engine, qr/pendingRequest\.kind === 'record'/, 'the record reply has its own branch');
like($engine, qr/studioVideoEngineRecordingSaved/, 'a stopped preview keeps its take');
like($engine, qr/socket\.send\(JSON\.stringify\(\{ action: 'record', on: false \}\)\)/,
	'stopping the preview stops the record first');
like($engine, qr/\$\(document\)\.on\('click', '#studio_video_record'/,
	'the Record click is wired');

like($switcher, qr/studioVideoEngineRecordings/, 'saved recordings join the switcher list');
like($switcher, qr/track: 'Recording'/, 'as Recording rows');
like($switcher, qr/=== 'recording'\) \{ return; \}/,
	'a take still being written is skipped');

# --- the help topic ----------------------------------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'studio'};
ok(ref $topic eq 'HASH', 'the studio help topic exists');
my $controls = join("\n", @{ $topic->{'controls'} || [] });
like($controls, qr/Record the program to a video take/,
	'the help controls name the Record button');
my $body = join("\n", @{ $topic->{'body'} || [] });
like($body, qr/Record writes the engine's program/,
	'the help body explains that Record writes the engine program');
like($body, qr/with effects, switches and overlay/,
	'and says the take carries effects, switches and overlay');

done_testing();
