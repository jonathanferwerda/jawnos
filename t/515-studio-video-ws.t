# tests-for: perl/Music/04_music_websockets.pl
# covers:    The Studio video WebSocket: the JVID/MVID frame splitter (whole,
#            several, partial, bad magic, oversize, stride padding, Motion JPEG)
#            and the control
#            dispatch that maps plan/start/stop/status/param/record to the engine
#            client and relays its reply, including the take file it reserves and
#            removes when the engine refuses, the preview caps a source plan
#            defaults to, the Music-run fence, the live replan dispatch, and the
#            stopped sentence a preview relay close sends once. No live engine
#            and no live socket.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json);
use File::Spec ();
use File::Temp qw(tempdir);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use URI::Encode qw(uri_encode);

use JawnOS::Video::Engine ();

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

# --- load the websocket file without a Mojolicious app -----------------------
# The file registers its routes at load time. A stub `Manager::app` records the
# route callbacks so the test can call one directly; nothing else in the file
# runs until a callback does.

our $APP;
{
	package StudioFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package StudioFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return StudioFakeRoutes->new(shift) }
}

package main;

$APP = StudioFakeApp->new;
*Manager::app = sub { $APP };

my $source = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $source;
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');
is(ref $APP->{routes}{'/manager/studio/video'}, 'CODE',
	'the studio video websocket is registered');

# --- frame construction ------------------------------------------------------

sub header {
	my (%p) = @_;
	my $width  = $p{width};
	my $height = $p{height};
	my $stride = defined $p{stride} ? $p{stride} : $width * 4;
	my $seq    = defined $p{sequence} ? $p{sequence} : 0;
	my $pts    = defined $p{pts} ? $p{pts} : 0;
	my $bytes = 'JVID'
		. pack('n', defined $p{version} ? $p{version} : 1)
		. pack('n', 0)
		. pack('N', $width)
		. pack('N', $height)
		. pack('N', $stride)
		. pack('N', $seq)
		. pack('q>', $pts);
	return $bytes;
}

sub frame {
	my (%p) = @_;
	my $stride = defined $p{stride} ? $p{stride} : $p{width} * 4;
	return header(%p) . ($p{data} // ('P' x ($stride * $p{height})));
}

# --- one frame ---------------------------------------------------------------

my $f = frame(width => 2, height => 2);
is(length($f), 48, 'a 2x2 frame is 32 header bytes plus 16 pixels');
{
	my ($frames, $rest, $err) = Manager::studio_video_frames($f);
	is(scalar @$frames, 1, 'one complete frame');
	is($frames->[0], $f, 'the frame is handed back byte for byte');
	is($rest, '', 'nothing left over');
	ok(!defined $err, 'no error');
}

# --- two frames in one read --------------------------------------------------

{
	my $two = $f . $f;
	my ($frames, $rest, $err) = Manager::studio_video_frames($two);
	is(scalar @$frames, 2, 'two frames in one buffer');
	is($frames->[0] . $frames->[1], $two, 'both frames are exact');
	is($rest, '', 'nothing left over');
	ok(!defined $err, 'two frames are not an error');
}

# --- Motion JPEG frames split on the image end -------------------------------
sub mjpeg_frame {
	my (%p) = @_;
	my $jpeg = defined $p{'jpeg'} ? $p{'jpeg'} : ("\xFF\xD8" . ('J' x 10) . "\xFF\xD9");
	return pack('V d< V', 0x4D564944, $p{'media'} // 0, $p{'seq'} // 0) . $jpeg;
}

# One browser camera frame: [u8 id_len][id][u32 BE payload_len][RGBA].
sub publish_frame {
	my ($id, $rgba) = @_;
	return pack('C', length($id)) . $id . pack('N', length($rgba)) . $rgba;
}

# --- the browser camera frame header -----------------------------------------

{
	my $p = publish_frame('cam1', "\x01\x02\x03\x04");
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame($p);
	is($id, 'cam1', 'a valid camera frame names its id');
	is($rgba, "\x01\x02\x03\x04", 'and hands back exactly its pixels');
	ok(!defined $err, 'a valid camera frame is not an error');
}

{
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame('');
	ok(!defined $id, 'an empty message has no camera');
	like($err, qr/empty/, 'and says it is empty');
}

{
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame(pack('C', 0));
	ok(!defined $id, 'a zero-length id has no camera');
	like($err, qr/no camera id/, 'and says the id is missing');
}

{
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame(pack('C', 4) . 'cam');
	ok(!defined $id, 'a truncated header has no camera');
	like($err, qr/incomplete/, 'and waits for nothing: it is refused as incomplete');
}

{
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame(pack('C', 4) . 'c m1' . pack('N', 4) . 'RGBA');
	ok(!defined $id, 'a camera id with a space is refused');
	like($err, qr/invalid camera id/, 'and says the id is invalid');
}

{
	# The declared length is checked before the payload is copied.
	my $huge = pack('C', 4) . 'cam1' . pack('N', 64 * 1024 * 1024 + 1);
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame($huge);
	ok(!defined $id, 'an oversized camera frame has no camera');
	like($err, qr/larger/, 'and names the cap');
}

{
	my $p = pack('C', 4) . 'cam1' . pack('N', 8) . 'RGBA';
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame($p);
	ok(!defined $id, 'a frame shorter than its declared length is refused');
	like($err, qr/incomplete/, 'and says it is incomplete');
}

{
	my $p = pack('C', 4) . 'cam1' . pack('N', 2) . 'RGBA';
	my ($id, $rgba, $err) = Manager::studio_video_publish_frame($p);
	ok(!defined $id, 'a frame longer than its declared length is refused');
	like($err, qr/incomplete/, 'and says it is incomplete');
}

{
	is_deeply(Manager::studio_video_publish_ports({
		cam1 => 41000, 'bad id' => 41001, cam2 => 0, cam3 => 70000, cam4 => '41002', cam5 => undef,
	}), { cam1 => 41000, cam4 => 41002 }, 'only bounded ids with real ports survive');
}

{
	my $m = mjpeg_frame();
	my ($frames, $rest, $err) = Manager::studio_video_frames($m);
	is(scalar @$frames, 1, 'one MVID frame');
	is($frames->[0], $m, 'the MVID frame is handed back byte for byte');
	is($rest, '', 'nothing left over');
	ok(!defined $err, 'an MVID frame is not an error');
}

{
	my $m = mjpeg_frame();
	my ($frames, $rest, $err) = Manager::studio_video_frames($m . $m);
	is(scalar @$frames, 2, 'two MVID frames in one buffer');
	is($frames->[0] . $frames->[1], $m . $m, 'both MVID frames are exact');
	is($rest, '', 'nothing left over');
	ok(!defined $err, 'two MVID frames are not an error');
}

{
	my $m = mjpeg_frame();
	my ($frames, $rest, $err) = Manager::studio_video_frames($m . substr($m, 0, 12));
	is(scalar @$frames, 1, 'a whole MVID frame is delivered before a partial header');
	is($rest, substr($m, 0, 12), 'the partial MVID header waits');
	ok(!defined $err, 'a partial MVID header is not an error');
}

{
	my $m = mjpeg_frame();
	my ($frames, $rest, $err) = Manager::studio_video_frames(substr($m, 0, 20));
	is(scalar @$frames, 0, 'a partial MVID image delivers nothing');
	is($rest, substr($m, 0, 20), 'and waits for the rest');
	ok(!defined $err, 'a partial MVID image is not an error');
}

{
	my $m = mjpeg_frame();
	substr($m, 16, 2) = 'XX';
	my ($frames, $rest, $err) = Manager::studio_video_frames($m);
	is(scalar @$frames, 0, 'a bad MVID start delivers nothing');
	is($rest, '', 'a bad MVID start drops the buffer');
	like($err, qr/JPEG/, 'and reports the bad image start');
}

# --- a partial frame waits in the rest ---------------------------------------

{
	my $buffer = $f . substr($f, 0, 20);
	my ($frames, $rest, $err) = Manager::studio_video_frames($buffer);
	is(scalar @$frames, 1, 'the whole frame is delivered');
	is($rest, substr($f, 0, 20), 'the partial frame is kept for the next read');
	ok(!defined $err, 'a partial frame is not an error');
}

{
	my ($frames, $rest, $err) = Manager::studio_video_frames(substr($f, 0, 10));
	is(scalar @$frames, 0, 'a partial header delivers nothing');
	is($rest, substr($f, 0, 10), 'the partial header waits');
	ok(!defined $err, 'a partial header is not an error');
}

# --- bad magic drops the buffer ----------------------------------------------

{
	my $bad = $f;
	substr($bad, 0, 1) = 'X';
	my ($frames, $rest, $err) = Manager::studio_video_frames($bad);
	is(scalar @$frames, 0, 'a bad magic delivers no frames');
	is($rest, '', 'a bad magic drops the buffer');
	like($err, qr/JVID/, 'a bad magic reports the missing magic');
}

# --- an unsupported version is refused ---------------------------------------

{
	my $bad = frame(width => 2, height => 2, version => 2);
	my ($frames, $rest, $err) = Manager::studio_video_frames($bad);
	is(scalar @$frames, 0, 'an unknown version delivers no frames');
	is($rest, '', 'an unknown version drops the buffer');
	like($err, qr/version/, 'an unknown version reports the version');
}

# --- an oversized header is refused before allocating anything ---------------

{
	# 10,000,000 rows of 8 bytes is 80 MB of pixels: over the 64 MiB cap. Only
	# the 32-byte header is present, so nothing large is ever built.
	my $bad = header(width => 1, height => 10_000_000, stride => 8);
	my ($frames, $rest, $err) = Manager::studio_video_frames($bad);
	is(scalar @$frames, 0, 'an oversized frame delivers no frames');
	is($rest, '', 'an oversized frame drops the buffer');
	like($err, qr/larger/, 'an oversized frame reports the cap');
}

{
	my $bad = header(width => 0, height => 2);
	my ($frames, $rest, $err) = Manager::studio_video_frames($bad);
	is(scalar @$frames, 0, 'a zero width delivers no frames');
	like($err, qr/size/, 'a zero width reports the bad size');
}

# --- stride padding is preserved ---------------------------------------------

{
	my $data = join '', map { ("V" x 8) . ("P" x 4) } 1 .. 2;
	my $padded = frame(width => 2, height => 2, stride => 12, data => $data);
	is(length($padded), 32 + 24, 'a padded frame is 32 + stride * height bytes');
	my ($frames, $rest, $err) = Manager::studio_video_frames($padded);
	is(scalar @$frames, 1, 'a stride wider than width * 4 is accepted');
	is($frames->[0], $padded, 'the padding is relayed untouched');
	is(substr($frames->[0], 32 + 8, 4), 'PPPP', 'the row padding survives');
	is($rest, '', 'nothing left over');
	ok(!defined $err, 'padding is not an error');
}

# --- the control dispatch ----------------------------------------------------

{
	my @calls;
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @calls, [ 'plan', @_ ]; return { ok => 1, action => 'plan' };
	};
	local *JawnOS::Video::Engine::video_engine_start = sub {
		push @calls, [ 'start' ]; return { ok => 1, action => 'start' };
	};
	local *JawnOS::Video::Engine::video_engine_stop = sub {
		push @calls, [ 'stop' ]; return { ok => 1, action => 'stop' };
	};
	local *JawnOS::Video::Engine::video_engine_status = sub {
		push @calls, [ 'status' ]; return { ok => 1, action => 'status' };
	};
	local *JawnOS::Video::Engine::video_engine_param = sub {
		push @calls, [ 'param', @_ ]; return { ok => 1, action => 'param' };
	};

	is_deeply(Manager::studio_video_command('plan', { plan => { fps => 15 } }),
		{ ok => 1, action => 'plan' }, 'plan relays the engine reply');
	is_deeply($calls[-1], [ 'plan', { fps => 15 } ], 'plan passes the plan through');
	is_deeply(Manager::studio_video_command('start', {}),
		{ ok => 1, action => 'start' }, 'start relays the engine reply');
	is_deeply($calls[-1], [ 'start' ], 'start calls video_engine_start');
	is_deeply(Manager::studio_video_command('stop', {}),
		{ ok => 1, action => 'stop' }, 'stop relays the engine reply');
	is_deeply($calls[-1], [ 'stop' ], 'stop calls video_engine_stop');
	is_deeply(Manager::studio_video_command('status', {}),
		{ ok => 1, action => 'status' }, 'status relays the engine reply');
	is_deeply($calls[-1], [ 'status' ], 'status calls video_engine_status');
	is_deeply(Manager::studio_video_command('param', { name => 'brightness.level', value => 58 }),
		{ ok => 1, action => 'param' }, 'param relays the engine reply');
	is_deeply($calls[-1], [ 'param', 'brightness.level', 58 ],
		'param passes the control name and value');

	my $unknown = Manager::studio_video_command('dance', {});
	is($unknown->{ok}, 0, 'an unknown action is refused');
	like($unknown->{error}, qr/does not know/, 'the refusal says what went wrong');

	my $nameless = Manager::studio_video_command('param', { value => 1 });
	is($nameless->{ok}, 0, 'a param without a name is refused');
	like($nameless->{error}, qr/name/, 'the refusal asks for a name');

	my $empty = Manager::studio_video_command('', {});
	is($empty->{ok}, 0, 'a missing action is refused');
}

# --- the record take ---------------------------------------------------------

{
	my @record_calls;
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
		push @record_calls, [@_];
		return $reply;
	};

	my $started = Manager::studio_video_command('record', { on => 1 });
	my $reserved = File::Spec->catfile($folder, 'studio-take-1-1-ch1.webm');
	is($started->{ok}, 1, 'record on relays an ok reply');
	is_deeply($record_calls[-1], [ 1, $reserved, 30 ],
		'record on names the reserved file and the default quality');
	is($started->{path}, $reserved, 'the reply carries the reserved path');
	is($started->{src}, '/manager/studio/take_file?file=' . uri_encode($reserved),
		'and the take file URL');
	is($started->{armed}, 1, 'an armed reply is reported as armed');

	$reply = { ok => 1 };
	my $stopped = Manager::studio_video_command('record', { on => 0 });
	is_deeply($record_calls[-1], [0], 'record off calls the helper with no path');
	ok(!exists $stopped->{path}, 'a stop reply is not given a new take path');

	my $missing = Manager::studio_video_command('record', {});
	is($missing->{ok}, 0, 'record without on is refused');
	like($missing->{error}, qr/true or false/, 'the refusal asks for true or false');

	$reply = { ok => 0, error => 'the video engine is not running on this machine' };
	my $refused = Manager::studio_video_command('record', { on => 1 });
	my $refused_path = File::Spec->catfile($folder, 'studio-take-1-2-ch1.webm');
	is($refused->{error}, 'the video engine is not running on this machine',
		'a refused record relays the engine sentence');
	ok(!-e $refused_path, 'a refused record removes the empty reservation');
}

# --- the preview port --------------------------------------------------------

is(Manager::studio_video_preview_port({ ok => 1, sinks => [ { name => 'preview', port => 41234 } ] }),
	41234, 'the preview sink port is found');
is(Manager::studio_video_preview_port({ ok => 1, sinks => [ { name => 'preview', port => 0 } ] }),
	0, 'a sink that has not bound yet has no port');
is(Manager::studio_video_preview_port({ ok => 1, sinks => [ { name => 'peer', port => 41234 } ] }),
	0, 'only the preview sink counts');
is(Manager::studio_video_preview_port({ ok => 0, error => 'no engine' }), 0,
	'a failed status has no port');

# --- the route: auth and the reply path --------------------------------------

{
	package StudioFakeTx;
	sub new { return bless { sent => [] }, shift }
	sub send { my ($self, $msg) = @_; push @{ $self->{sent} }, $msg; return 1 }
	sub is_websocket { return 1 }
}
{
	package StudioFakeCtl;
	sub new {
		my ($class, %opt) = @_;
		return bless { auth => $opt{auth}, handlers => {}, tx => StudioFakeTx->new }, $class;
	}
	sub session { return $_[0]->{auth} }
	sub on { my ($self, $event, $cb) = @_; $self->{handlers}{$event} = $cb; return $self }
	sub tx { return $_[0]->{tx} }
	sub rendered { my ($self, $code) = @_; $self->{rendered} = $code; return $code }
}

package main;

my $route = $APP->{routes}{'/manager/studio/video'};

{
	my $c = StudioFakeCtl->new(auth => undef);
	$route->($c);
	is($c->{rendered}, 403, 'a socket without a session is refused');
	is(scalar keys %{ $c->{handlers} }, 0, 'a refused socket installs no handlers');
}

{
	my %hit;
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		$hit{plan} = [@_]; return { ok => 1, action => 'plan' };
	};
	local *JawnOS::Video::Engine::video_engine_start = sub {
		$hit{start} = 1; return { ok => 0, error => 'no engine' };
	};
	local *JawnOS::Video::Engine::video_engine_stop = sub {
		$hit{stop} = 1; return { ok => 1, action => 'stop' };
	};
	local *JawnOS::Video::Engine::video_engine_status = sub {
		$hit{status} = 1; return { ok => 1, running => 1, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_param = sub {
		$hit{param} = [@_]; return { ok => 1, action => 'param' };
	};

	my $c = StudioFakeCtl->new(auth => 'approved');
	$route->($c);
	ok($c->{handlers}{text}, 'an approved socket installs a text handler');
	ok($c->{handlers}{binary}, 'an approved socket installs a binary handler');
	ok($c->{handlers}{finish}, 'an approved socket installs a finish handler');

	my $text = $c->{handlers}{text};
	$text->($c, '{"action":"plan","plan":{"fps":15}}');
	$text->($c, '{"action":"start"}');
	$text->($c, '{"action":"stop"}');
	$text->($c, '{"action":"status"}');
	$text->($c, '{"action":"param","name":"brightness.level","value":58}');

	is_deeply($hit{plan}, [ { fps => 15 } ], 'the route passes the plan to the engine');
	ok($hit{start}, 'the route calls start');
	ok($hit{stop}, 'the route calls stop');
	ok($hit{status}, 'the route calls status');
	is_deeply($hit{param}, [ 'brightness.level', 58 ], 'the route passes the parameter');

	my $sent = $c->tx->{sent};
	is(scalar @$sent, 5, 'each command gets one text reply');
	is_deeply(decode_json($sent->[0]{text}), { ok => 1, action => 'plan' },
		'the plan reply is relayed as text');
	is_deeply(decode_json($sent->[1]{text}), { ok => 0, error => 'no engine' },
		'a failed start is relayed as text');
	is_deeply(decode_json($sent->[3]{text}), { ok => 1, running => 1, sinks => [] },
		'the status reply is relayed unchanged');
	ok(!exists $sent->[0]{binary}, 'command replies are text frames');
}

{
	my $c = StudioFakeCtl->new(auth => 'approved');
	$route->($c);
	my $binary = $c->{handlers}{binary};
	$binary->($c, "\x00\x01");
	$binary->($c, publish_frame('cam1', "\x01\x02\x03\x04"));
	is(scalar @{ $c->tx->{sent} }, 0,
		'a binary camera frame never gets a text reply, malformed or not');
}

{
	my @dials;
	local *Mojo::IOLoop::client = sub {
		my ($class, $args, $cb) = @_;
		push @dials, $args;
		return;
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		return { ok => 1, publish_ports => { cam1 => 41234, 'bad id' => 41235 } };
	};

	my $c = StudioFakeCtl->new(auth => 'approved');
	$route->($c);
	$c->{handlers}{text}->($c, '{"action":"plan","plan":{"fps":15}}');
	my $reply = decode_json($c->tx->{sent}[0]{text});
	is_deeply($reply->{publish_ports}, { cam1 => 41234, 'bad id' => 41235 },
		'the plan reply carries the engine ports unchanged');

	$c->{handlers}{binary}->($c, publish_frame('cam2', 'RGBA'));
	is(scalar @dials, 0, 'a frame for an id the engine did not publish is ignored');

	$c->{handlers}{binary}->($c, publish_frame('cam1', 'RGBA'));
	is(scalar @dials, 1, 'a published camera dials once');
	is_deeply($dials[0], { host => '127.0.0.1', port => 41234 },
		'and dials the engine port for that id');
	$c->{handlers}{binary}->($c, publish_frame('cam1', 'RGB2'));
	is(scalar @dials, 1, 'the next frame reuses the connection');
	$c->{handlers}{finish}->($c);
}

{
	my $stopped = 0;
	local *JawnOS::Video::Engine::video_engine_stop = sub { $stopped = 1; return { ok => 1 } };
	my $c = StudioFakeCtl->new(auth => 'approved');
	$route->($c);
	$c->{handlers}{finish}->($c);
	is($stopped, 0, 'a browser leaving does not stop the engine');
	is(scalar @{ $c->tx->{sent} }, 0, 'a browser leaving sends nothing');
}

# --- preview caps on the source-resolved plan --------------------------------

{
	my @plans;
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 0, sinks => [] };
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0]; return { ok => 1, plan => $_[0] };
	};

	my $reply = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($reply->{ok}, 1, 'a source plan is planned when the engine is free');
	is($plans[-1]->{max_height}, 720, 'the preview plan defaults to a 720 height cap');
	is($plans[-1]->{max_fps}, 30, 'and a 30 fps cap');

	$reply = Manager::studio_video_command('plan', {
		source => { kind => 'test' }, max_height => 480, max_fps => 15,
	});
	is($plans[-1]->{max_height}, 480, 'a client-sent height cap still wins');
	is($plans[-1]->{max_fps}, 15, 'and a client-sent fps cap still wins');

	Manager::studio_video_command('plan', { plan => { fps => 15 } });
	is_deeply($plans[-1], { fps => 15 }, 'a bare plan carries no invented caps');
}

# --- the Music-run fence -------------------------------------------------------

{
	my $status_reply;
	local *JawnOS::Video::Engine::video_engine_status = sub { return $status_reply };

	$status_reply = { ok => 1, running => 0, sinks => [ { name => 'stream', port => 42000 } ] };
	is(Manager::studio_video_engine_is_music_run(), 0, 'a stopped engine is not a Music run');
	$status_reply = { ok => 1, running => 1, sinks => [ { name => 'preview', port => 42000 } ] };
	is(Manager::studio_video_engine_is_music_run(), 0, 'a running preview is not a Music run');
	$status_reply = { ok => 1, running => 1, sinks => [ { name => 'stream', port => 42000 } ] };
	is(Manager::studio_video_engine_is_music_run(), 1, 'a running stream sink is a Music run');
	$status_reply = { ok => 0, error => 'the video engine is not running on this machine' };
	is(Manager::studio_video_engine_is_music_run(), 0, 'a failed status is not a Music run');
}

{
	my $status_reply = { ok => 1, running => 1, sinks => [ { name => 'stream', port => 42000 } ] };
	my (@plans, @commands, @records);
	local *JawnOS::Video::Engine::video_engine_status = sub { return $status_reply };
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0]; return { ok => 1, action => 'plan' };
	};
	local *JawnOS::Video::Engine::video_engine_command = sub {
		push @commands, $_[0]; return { ok => 1, action => 'command' };
	};
	local *JawnOS::Video::Engine::video_engine_record = sub {
		push @records, [@_]; return { ok => 1, action => 'record' };
	};
	local *JawnOS::Video::Engine::video_engine_pause = sub { return { ok => 1, action => 'pause' } };
	local *JawnOS::Video::Engine::video_engine_resume = sub { return { ok => 1, action => 'resume' } };
	local *JawnOS::Video::Engine::video_engine_param = sub { return { ok => 1, action => 'param' } };
	local *JawnOS::Video::Engine::video_engine_clock_clear = sub { return { ok => 1, action => 'clock' } };

	my $busy = 'the video engine is busy with another program';
	my $answer = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($answer->{ok}, 0, 'a plan over a Music run is refused');
	is($answer->{error}, $busy, 'with the busy sentence');
	$answer = Manager::studio_video_command('switch', { source => { kind => 'test' } });
	is($answer->{error}, $busy, 'a switch over a Music run is refused the same way');
	$answer = Manager::studio_video_command('overlay', {});
	is($answer->{error}, $busy, 'an overlay over a Music run is refused the same way');
	$answer = Manager::studio_video_command('record', { on => 1 });
	is($answer->{error}, $busy, 'recording over a Music run is refused the same way');
	is(scalar @plans + scalar @commands + scalar @records, 0,
		'no refused command reaches the engine');

	$answer = Manager::studio_video_command('record', { on => 0 });
	is($answer->{ok}, 1, 'recording off is not fenced');
	is_deeply($records[-1], [0], 'and still stops the engine record');

	is(Manager::studio_video_command('status', {})->{ok}, 1, 'status is not fenced');
	is(Manager::studio_video_command('pause', {})->{ok}, 1, 'pause is not fenced');
	is(Manager::studio_video_command('resume', {})->{ok}, 1, 'resume is not fenced');
	is(Manager::studio_video_command('seek', { seconds => 2 })->{ok}, 1, 'seek is not fenced');
	is(Manager::studio_video_command('param', { name => 'brightness.level', value => 58 })->{ok}, 1,
		'param is not fenced');
	is(Manager::studio_video_command('clock', {})->{ok}, 1, 'clock is not fenced');

	$status_reply = { ok => 1, running => 1, sinks => [ { name => 'preview', port => 41234 } ] };
	$answer = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($answer->{ok}, 1, 'a plan over a Studio preview of its own is not fenced');
	is(scalar @plans, 1, 'and reaches the engine plan');

	$status_reply = { ok => 1, running => 0, sinks => [] };
	$answer = Manager::studio_video_command('switch', { source => { kind => 'test' } });
	is($answer->{ok}, 1, 'a switch to a free engine is not fenced');
}

# --- replan dispatch -------------------------------------------------------------

{
	my @replans;
	local *JawnOS::Video::Engine::video_engine_replan = sub {
		push @replans, $_[0]; return { ok => 1, rebind => 0 };
	};

	my $answer = Manager::studio_video_command('replan', {
		inserts    => [ { name => 'brightness', bypass => 0, controls => { level => 10 } } ],
		geometry   => { ops => [ { name => 'scale', controls => { width => 640 } } ] },
		timeline   => { ops => [ { name => 'freeze', controls => {} } ] },
		time       => { speed => 50 },
		max_height => '480',
		max_fps    => 15,
		sources    => {
			cam1      => { kind => 'publish', id => 'cam1' },
			'bad id'  => { kind => 'publish', id => 'cam1' },
			cam3      => 'not a source',
		},
		displayed  => [ 'cam1', 'bad id', 'cam2' ],
		source     => { kind => 'test' },
		bogus      => { evil => 1 },
	});
	is($answer->{ok}, 1, 'replan relays the engine reply');
	is($answer->{rebind}, 0, 'a live replan answers rebind 0');
	is_deeply($replans[-1], {
		inserts    => [ { name => 'brightness', bypass => 0, controls => { level => 10 } } ],
		geometry   => { ops => [ { name => 'scale', controls => { width => 640 } } ] },
		timeline   => { ops => [ { name => 'freeze', controls => {} } ] },
		time       => { speed => 50 },
		max_height => 480,
		max_fps    => 15,
		sources    => { cam1 => { kind => 'publish', id => 'cam1' } },
		displayed  => [ 'cam1', 'cam2' ],
	}, 'replan forwards only the mergeable plan fields, sanitised like a plan');

	Manager::studio_video_command('replan', {});
	is_deeply($replans[-1], {}, 'an empty replan sends an empty plan');
}

# --- the preview relay tells the browser when the engine side closes ------------

{
	package StudioFakePreviewStream;
	sub new { return bless { handlers => {}, closed => 0 }, shift }
	sub on { my ($self, $event, $cb) = @_; $self->{handlers}{$event} = $cb; return $self }
	sub close { my ($self) = @_; $self->{closed} = 1; return 1 }
}

{
	my @streams;
	local *Mojo::IOLoop::client = sub {
		my ($class, $args, $cb) = @_;
		my $stream = StudioFakePreviewStream->new;
		push @streams, $stream;
		$cb->($class, undef, $stream);
		return;
	};
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, running => 1, sinks => [ { name => 'preview', port => 41234 } ] };
	};
	local *JawnOS::Video::Engine::video_engine_start = sub { return { ok => 1, action => 'start' } };
	local *JawnOS::Video::Engine::video_engine_stop = sub { return { ok => 1, action => 'stop' } };

	my $c = StudioFakeCtl->new(auth => 'approved');
	$route->($c);
	$c->{handlers}{text}->($c, '{"action":"start"}');
	is(scalar @streams, 1, 'a start dials the preview sink');
	is(scalar @{ $c->tx->{sent} }, 1, 'the start reply alone is sent');

	$streams[0]{handlers}{close}->($streams[0]);
	is(scalar @{ $c->tx->{sent} }, 2, 'an engine-side preview close is told once');
	is_deeply(decode_json($c->tx->{sent}[1]{text}),
		{ ok => 0, error => 'the video preview stopped' },
		'with the stopped sentence');
	$streams[0]{handlers}{close}->($streams[0]);
	is(scalar @{ $c->tx->{sent} }, 2, 'a second close of the same stream tells nobody again');

	my $c2 = StudioFakeCtl->new(auth => 'approved');
	$route->($c2);
	$c2->{handlers}{text}->($c2, '{"action":"start"}');
	$c2->{handlers}{text}->($c2, '{"action":"stop"}');
	is(scalar @streams, 2, 'a second start dials again');
	$streams[1]{handlers}{close}->($streams[1]);
	is(scalar @{ $c2->tx->{sent} }, 2, 'a stop-initiated close sends no stopped sentence');
	is_deeply(decode_json($c2->tx->{sent}[1]{text}), { ok => 1, action => 'stop' },
		'the stop reply is the last word');
}

done_testing();
