# tests-for: perl/Music/04_music_websockets.pl
# covers:    The Manager's native-stream handshake on /manager/music/video/mse.
#            A `start` with `native: true` (and a hello that carries it) plans,
#            seeks and starts the engine exactly like the MSE path, then sends
#            the existing `stream` frame plus `native: true` and the engine's
#            `sink_port` instead of dialling the loopback StreamSink or relaying
#            its bytes. An in-place seek and a changed sink port each re-announce
#            the stream with a fresh id and the current port, still without a
#            dial. A native run with no port answers with a clear error marked
#            `native: true`, stops its run and closes, never hangs. A later
#            start without `native` on the same socket replaces a native run
#            and dials the ordinary relay; a pending native poll is cancelled
#            by stop, and a state ask after the engine stops releases the run.
#            A start without `native` still dials and relays the engine's exact
#            bytes. On the engine-primary path a fake jawn-audio transport
#            supplies the state clock: the native reply's time and paused follow
#            the audio master (playing, an independently moved position, and a
#            paused/seeked run) with an explicit realtime rate and an
#            `audio_live` marker. A readable playing or route-paused transport
#            is live; an external stop, an engine error or an unreadable socket
#            says 0 while keeping the last position for display. The ordinary
#            native and non-native state shapes stay intact. The
#            engines are fake Unix sockets and the sink a fake TCP listener; no
#            jawn-video binary is needed.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::INET;
use IO::Socket::UNIX;
use JSON::PP ();
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(time sleep);
use POSIX qw(_exit);

my $root = abs_path("$FindBin::Bin/..");
my $src  = read_file("$root/perl/Music/04_music_websockets.pl");

# --- source-level wire contract ----------------------------------------------
{
	my @reads = $src =~ /\$st->\{'native'\}\s*=\s*\$d->\{'native'\}\s*\?\s*1\s*:\s*0\s*;/g;
	is(scalar @reads, 2, 'native is read on both the hello and the start control');
	like($src, qr/\$frame\{'native'\}\s*=\s*\\1/,
		'the stream frame carries native true');
	like($src, qr/\$frame\{'sink_port'\}\s*=\s*\$port/,
		'the stream frame carries the sink port');
	like($src, qr/\$frame\{'native_token'\}\s*=\s*\$st->\{'native_token'\}/,
		'the stream frame carries the run token');
	like($src, qr/\$state\{'native_token'\}\s*=\s*\$st->\{'native_token'\}/,
		'the native state frame carries the run token');
	like($src, qr/'the native video stream has no sink port'/,
		'a native run without a port has its own refusal sentence');
	like($src, qr/music_native_record_write\(/, 'the route writes a record');
	like($src, qr/music_native_record_remove\(/, 'and drops it on a run boundary');
	like($src, qr/\$drop_native_token->\(\);/, 'every close/replace path drops the token');
}

# --- a media file and the two containment answers ---------------------------
my $dir = tempdir(CLEANUP => 1);
my $video = "$dir/track.mp4";
open my $vfh, '>', $video or die "create $video: $!";
print {$vfh} "\0" x 128;
close $vfh;
my $video_abs = abs_path($video);
my $native_home = tempdir(CLEANUP => 1);

package subs;
our $media_allowed = 1;
our $NATIVE_HOME;
sub media_path_allowed { return $media_allowed }
sub random_string_creator { return 'native' . int(rand(10_000_000)) }
sub home {
	my ($path) = @_;
	$path = '' unless defined $path;
	if (defined $NATIVE_HOME && length $NATIVE_HOME) {
		$path =~ s/\A~/$NATIVE_HOME/;
	}
	return $path;
}

package main;
$subs::NATIVE_HOME = $native_home;

sub native_record_dir { return "$native_home/.president/music_native" }

sub native_record_path {
	my ($token) = @_;
	return native_record_dir() . '/' . $token . '.json';
}

sub native_record_files {
	my $dir = native_record_dir();
	opendir my $dh, $dir or return ();
	my @names = grep { /\A[A-Za-z0-9_-]{32,64}\.json\z/ } readdir $dh;
	closedir $dh;
	return sort @names;
}

sub native_record_read {
	my ($path) = @_;
	my $text = eval { read_file($path) };
	return undef unless defined $text;
	my $record = eval { decode_json($text) };
	return ref $record eq 'HASH' ? $record : undef;
}

sub file_mode { return (stat($_[0]))[2] & 07777 }

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package NativeFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package NativeFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return NativeFakeRoutes->new(shift) }
}

$APP = NativeFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# The probe reads a real file through ffprobe; this route test uses a 128-byte
# placeholder, so the facts are stubbed.
{
	no warnings 'redefine';
	*Manager::music_video_probe = sub {
		my ($path) = @_;
		return undef unless defined $path && -f $path;
		return {
			container      => 'mp4',
			format         => 'mov,mp4,m4a,3gp,3g2,mj2',
			video_codec    => 'h264',
			audio_codec    => 'aac',
			width          => 1280,
			height         => 720,
			fps            => 24,
			duration       => 5,
			container_mime => 'video/mp4',
			video_mime     => 'video/mp4; codecs="avc1.42E01E"',
			audio_mime     => 'video/mp4; codecs="mp4a.40.2"',
		};
	};
}

# --- fake browser ------------------------------------------------------------
{
	package NativeFakeTx;
	sub new { return bless { sent => [], write => '' }, shift }
	sub send {
		my ($self, $message) = @_;
		push @{ $self->{'sent'} }, $message;
		return 1;
	}
}
{
	package NativeFakeController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			auth     => $args{'auth'},
			rendered => 0,
			handlers => {},
			finished => 0,
			tx       => NativeFakeTx->new,
		}, $class;
	}
	sub session  { return $_[0]->{'auth'} }
	sub rendered { my ($self, $code) = @_; $self->{'rendered'} = $code; return $self }
	sub on       { my ($self, $event, $cb) = @_; $self->{'handlers'}{$event} = $cb; return $self }
	sub tx       { return $_[0]->{'tx'} }
	sub finish {
		my ($self) = @_;
		return $self if $self->{'finished'};
		$self->{'finished'} = 1;
		my $cb = $self->{'handlers'}{'finish'};
		$cb->($self) if $cb;
		return $self;
	}
}

package main;

sub sent_texts {
	my ($c) = @_;
	my @texts;
	for my $message (@{ $c->tx->{'sent'} }) {
		next unless defined $message->{'text'};
		my $decoded = eval { decode_json($message->{'text'}) };
		push @texts, ref $decoded eq 'HASH' ? $decoded : { malformed => $message->{'text'} };
	}
	return @texts;
}

sub sent_binaries {
	my ($c) = @_;
	return grep { defined $_->{'binary'} } @{ $c->tx->{'sent'} };
}

sub pump_until {
	my ($cond, $timeout) = @_;
	$timeout = 3 unless defined $timeout;
	my $deadline = time + $timeout;
	while (time < $deadline) {
		return 1 if $cond->();
		Mojo::IOLoop->one_tick(0.02);
	}
	return $cond->() ? 1 : 0;
}

# Run the loop for a fixed window. one_tick takes no timeout of its own, so a
# bare repeat could wait on the reactor's own far timer; a stop timer bounds it.
sub pump_for {
	my ($seconds) = @_;
	$seconds = 0.3 unless defined $seconds && $seconds > 0;
	my $id = Mojo::IOLoop->timer($seconds => sub { Mojo::IOLoop->stop });
	Mojo::IOLoop->start;
	Mojo::IOLoop->remove($id);
}

# --- a fake engine on a Unix socket -----------------------------------------
my @children;
END {
	local $?;
	for my $pid (grep { defined && $_ > 0 } @children) {
		next unless kill(0, $pid);
		kill 'KILL', $pid;
		waitpid($pid, 0);
	}
}

sub start_engine {
	my (%opt) = @_;
	my $engine_dir = tempdir(CLEANUP => 1);
	my $path = "$engine_dir/video.sock";
	my $log  = "$engine_dir/commands.log";
	open my $touch, '>', $log or die "touch $log: $!";
	close $touch;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $listener = IO::Socket::UNIX->new(
			Type   => SOCK_STREAM,
			Local  => $path,
			Listen => 20,
		) or _exit(1);

		my $mode = $opt{'mode'} // 'fresh';
		my $port = $opt{'port'} // 1;
		my $port_file = $opt{'port_file'};
		my $running_file = $opt{'running_file'};
		# Withhold the bound sink port for this many status replies after a
		# start, so a test can stop while the native port poll is still pending.
		my $status_hold = $opt{'status_hold'} // 0;
		my $running = ($mode eq 'busy' || $mode eq 'stale') ? 1 : 0;

		while (1) {
			my $client = $listener->accept or next;
			my $line = <$client>;
			unless (defined $line) { close $client; next }
			chomp $line;
			my $request = eval { decode_json($line) } || {};

			open my $logfh, '>>', $log or _exit(1);
			print {$logfh} $line, "\n";
			close $logfh;

			my $action = $request->{'action'} // '';
			my $reply;
			if ($action eq 'status') {
				# A test can stop the engine from outside the route (another
				# program, a crash) and let the next state ask learn it.
				if (defined $running_file && -e $running_file) {
					if (open my $rfh, '<', $running_file) {
						my $line = <$rfh>;
						close $rfh;
						$running = (defined $line && $line =~ /\A\s*1\s*\z/) ? 1 : 0;
					}
				}
				if ($running && $status_hold > 0) {
					$status_hold--;
					$reply = { ok => 1, running => 1, sinks => [
						{ name => 'stream', port => 0, format => 'fmp4' },
					] };
				}
				elsif ($running) {
					my $now_port = $port;
					if (defined $port_file && -e $port_file) {
						if (open my $pfh, '<', $port_file) {
							my $line = <$pfh>;
							close $pfh;
							$now_port = 0 + ($line // $port) if defined $line && $line =~ /\A\d+/;
						}
					}
					my $sinks = ($mode eq 'busy')
						? [ { name => 'preview', port => 1111 } ]
						: [ { name => 'stream', port => $now_port, format => 'fmp4' } ];
					$reply = { ok => 1, running => 1, sinks => $sinks };
				}
				else {
					$reply = { ok => 1, running => 0, sinks => [] };
				}
			}
			elsif ($action eq 'plan') {
				$reply = { ok => 1 };
				# A current engine echoes the plan's mux_audio; without it the
				# route treats the engine as too old and gives up the audio
				# engine path (see $begin).
				my $plan = $request->{'plan'};
				if (ref $plan eq 'HASH' && exists $plan->{'mux_audio'}) {
					$reply->{'mux_audio'} = $plan->{'mux_audio'};
				}
			}
			elsif ($action eq 'seek')  { $reply = { ok => 1 } }
			elsif ($action eq 'clock') { $reply = { ok => 1 } }
			elsif ($action eq 'start') {
				$running = 1;
				$reply = { ok => 1, running => 1 };
			}
			elsif ($action eq 'stop')  { $running = 0; $reply = { ok => 1, running => 0 } }
			elsif ($action eq 'replan') { $reply = { ok => 1, rebind => 0, running => 1 } }
			elsif ($action eq 'pause' || $action eq 'resume') {
				$reply = { ok => 1, running => $running, paused => ($action eq 'pause' ? 1 : 0) };
			}
			else { $reply = { ok => 0, error => 'unknown action' } }

			print {$client} encode_json($reply), "\n";
			close $client;
		}
		close $listener;
		_exit(0);
	}

	push @children, $pid;
	my $deadline = time + 3;
	until (-S $path) {
		last if time > $deadline;
		sleep 0.01;
	}
	die "fake engine did not listen on $path\n" unless -S $path;
	return ($path, $log, $pid);
}

sub engine_requests {
	my ($log) = @_;
	open my $fh, '<', $log or return ();
	local $/;
	my $text = <$fh>;
	close $fh;
	return map { eval { decode_json($_) } || {} } grep { length } split /\n/, $text // '';
}

sub engine_actions {
	my ($log) = @_;
	return map { $_->{'action'} // '' } engine_requests($log);
}

sub start_stream_server {
	my $listener = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1',
		LocalPort => 0,
		Listen    => 10,
		Proto     => 'tcp',
		ReuseAddr => 1,
	) or die "fake stream server: $!";
	return $listener;
}

# --- a fake jawn-audio engine on a Unix socket ------------------------------
# It answers the route's transport status with the configured position, state
# and rate, and updates that position on start/seek. A position file lets a
# test move the master independently of the route's remembered second, which
# is what proves the state clock reads the audio engine and not `$st->{time}`.
sub start_audio_engine {
	my (%opt) = @_;
	my $engine_dir = tempdir(CLEANUP => 1);
	my $path = "$engine_dir/audio.sock";
	my $log  = "$engine_dir/audio.log";
	my $position_file = $opt{'position_file'};
	my $fail_file = $opt{'fail_file'};
	my $rate = $opt{'rate'} // 48000;
	my $position = $opt{'position'} // 0;
	my $state = $opt{'state'} // 'stopped';
	my $generation = 0;
	open my $touch, '>', $log or die "touch $log: $!";
	close $touch;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $listener = IO::Socket::UNIX->new(
			Type   => SOCK_STREAM,
			Local  => $path,
			Listen => 20,
		) or _exit(1);

		my $read_position = sub {
			return $position unless defined $position_file && -e $position_file;
			open my $fh, '<', $position_file or return $position;
			my $line = <$fh>;
			close $fh;
			return (defined $line && $line =~ /\A\s*(\d+(?:\.\d+)?)\s*\z/)
				? 0 + $1 : $position;
		};
		my $write_position = sub {
			my ($at) = @_;
			return unless defined $position_file;
			open my $fh, '>', $position_file or return;
			print {$fh} $at, "\n";
			close $fh;
		};
		my $transport = sub {
			return {
				state      => $state,
				generation => $generation,
				position   => 0 + $read_position->(),
				rate       => $rate,
			};
		};

		while (1) {
			my $client = $listener->accept or next;
			my $line = <$client>;
			unless (defined $line) { close $client; next }
			chomp $line;
			my $request = eval { decode_json($line) } || {};

			open my $logfh, '>>', $log or _exit(1);
			print {$logfh} $line, "\n";
			close $logfh;

			my $cmd = $request->{'cmd'} // '';
			my $reply;
			if (defined $fail_file && -e $fail_file) {
				$reply = { ok => 0, error => 'the fake audio engine failed' };
			}
			elsif ($cmd eq 'status') { $reply = { ok => 1 } }
			elsif ($cmd eq 'param') { $reply = { ok => 1 } }
			elsif ($cmd eq 'transport') {
				my $action = $request->{'action'} // '';
				if ($action eq 'start') {
					$state = 'playing';
					$generation++;
					$position = 0 + ($request->{'position'} // $read_position->());
					$write_position->($position);
					$reply = { ok => 1, transport => $transport->() };
				}
				elsif ($action eq 'stop') {
					$state = 'stopped';
					$position = 0 + $read_position->();
					$reply = { ok => 1, transport => $transport->() };
				}
				elsif ($action eq 'seek') {
					$position = 0 + ($request->{'position'} // $read_position->());
					$write_position->($position);
					$reply = { ok => 1, transport => $transport->() };
				}
				elsif ($action eq 'update' || $action eq 'status') {
					$reply = { ok => 1, transport => $transport->() };
				}
				else { $reply = { ok => 0, error => 'unknown transport action' } }
			}
			else { $reply = { ok => 0, error => 'unknown action' } }

			print {$client} encode_json($reply), "\n";
			close $client;
		}
		close $listener;
		_exit(0);
	}

	push @children, $pid;
	my $deadline = time + 3;
	until (-S $path) {
		last if time > $deadline;
		sleep 0.01;
	}
	die "fake audio engine did not listen on $path\n" unless -S $path;
	return ($path, $log, $pid);
}

sub audio_requests {
	my ($log) = @_;
	open my $fh, '<', $log or return ();
	local $/;
	my $text = <$fh>;
	close $fh;
	return map { eval { decode_json($_) } || {} } grep { length } split /\n/, $text // '';
}

sub accept_stream {
	my ($listener) = @_;
	my $select = IO::Select->new($listener);
	my $ready = pump_until(sub { scalar $select->can_read(0) }, 3);
	ok($ready, 'the loopback sink connection was dialled');
	return unless $ready;
	my $conn = $listener->accept;
	ok($conn, 'the fake sink accepted the manager');
	return $conn;
}

sub pending_connections {
	my ($listener) = @_;
	my $select = IO::Select->new($listener);
	return scalar $select->can_read(0);
}

my $route = $APP->{routes}{'/manager/music/video/mse'};
ok(ref $route eq 'CODE', 'the MSE websocket route is registered');

# --- native start: plan/start, announce the port, never dial -----------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my $port_file = "$dir/port.txt";
	open my $pfh, '>', $port_file or die "write $port_file: $!";
	print {$pfh} $port, "\n";
	close $pfh;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, port_file => $port_file);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 12.5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1,
	}));
	ok(scalar(grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c)),
		'a native hello still answers with its probe');
	is(scalar engine_actions($log), 0, 'the hello starts nothing');

	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));

	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'a native start announces its stream once the sink port is known');

	my @texts = sent_texts($c);
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } @texts;
	is($stream->{'format'}, 'fmp4', 'the frame keeps the fMP4 format');
	is($stream->{'start'}, 12.5, 'and the playhead the client sent');
	ok($stream->{'native'}, 'the frame is marked native');
	is($stream->{'sink_port'}, $port, 'and carries the engine sink port');
	ok(($stream->{'stream'} // '') =~ /\S/, 'with a stream id');
	my $token = $stream->{'native_token'} // '';
	like($token, qr/\A[A-Za-z0-9_-]{32,64}\z/,
		'the stream names an unguessable run token');
	my $record_file = native_record_path($token);
	ok(-f $record_file, 'the route wrote the token record');
	is(file_mode($record_file), 0600, 'the record is 0600');
	is(file_mode(native_record_dir()), 0700, 'and its directory is 0700');
	my $record = native_record_read($record_file);
	ok($record, 'the record is valid JSON');
	is($record->{'v'}, 1, 'with version 1');
	is($record->{'port'}, $port, 'the record names the live sink port');
	is($record->{'stream'}, $stream->{'stream'}, 'and the announced stream id');
	is($record->{'route'}, '/manager/music/video/mse', 'and the Music route');
	cmp_ok($record->{'exp'}, '>', time(), 'the record has a future expiry');
	cmp_ok($record->{'exp'}, '<=', time() + 130, 'about two minutes out');
	is_deeply([ native_record_files() ], [ "$token.json" ],
		'one record exists for the run');

	my @actions = engine_actions($log);
	is_deeply([ @actions[0 .. 4] ], [qw(status plan seek start status)],
		'the engine is still asked status, plan, seek, start, then status for the port');
	ok(!scalar(pending_connections($listener)),
		'a native start never dials the loopback StreamSink');
	is(scalar(sent_binaries($c)), 0, 'and no engine bytes are relayed');

	# The browser-audio path still owns its clock: the route clears the master
	# it may have pinned with the seek, on the same short schedule as before.
	pump_for(0.3);
	ok(scalar(grep { $_ eq 'clock' } engine_actions($log)),
		'a native run without the audio engine still clears the master');

	# A state ask names the native sink, so the shell can recover the port.
	my $streams_before_state = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 9,
	}));
	my ($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	ok($state, 'a native state ask is answered');
	ok($state->{'native'}, 'the state says the run is native');
	is($state->{'sink_port'}, $port, 'and names the current sink port');
	is($state->{'stream_sink'}, 1, 'with the sink still present');
	is($state->{'stream'}, $stream->{'stream'}, 'the state names the current stream');
	is($state->{'native_token'}, $token, 'and the same run token');
	ok(!exists $state->{'rate'}, 'a native run without the audio engine has no rate field');
	ok(!exists $state->{'audio_live'}, 'and no audio_live field');
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)),
		$streams_before_state, 'an unchanged port does not re-announce');

	# An in-place seek re-announces with a fresh id and the same port, still
	# without dialling.
	my $before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'seek', time => 30,
	}));
	ok(pump_until(sub {
		my $now = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		return $now > $before;
	}), 'a native in-place seek re-announces the stream');
	my @now = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	isnt($now[-1]{'stream'}, $stream->{'stream'}, 'with a fresh stream id');
	is($now[-1]{'sink_port'}, $port, 'and the current sink port');
	my $seek_token = $now[-1]{'native_token'} // '';
	like($seek_token, qr/\A[A-Za-z0-9_-]{32,64}\z/,
		'a fresh stream mints a fresh run token');
	isnt($seek_token, $token, 'different from the first run token');
	ok(!-e native_record_path($token), 'the old record is removed');
	my $seek_record = native_record_read(native_record_path($seek_token));
	ok($seek_record, 'the new record exists');
	is($seek_record->{'stream'}, $now[-1]{'stream'}, 'and names the new stream');
	is($seek_record->{'port'}, $port, 'on the same sink port');
	is_deeply([ native_record_files() ], [ "$seek_token.json" ],
		'only the new run record remains');

	# A same-port new stream is distinguishable by its id: the state reply
	# names the fresh id while the port stays put, so the page can force its
	# host to rebuild from the id without waiting for a port change.
	my $streams_before_same_port_state = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 12,
	}));
	my ($same_port_state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($same_port_state->{'stream'}, $now[-1]{'stream'},
		'the state names the same-port re-announced stream id');
	is($same_port_state->{'sink_port'}, $port,
		'and keeps the unchanged port');
	is($same_port_state->{'native_token'}, $seek_token,
		'and the same run token');
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)),
		$streams_before_same_port_state, 'a same-port state does not re-announce');
	ok(!scalar(pending_connections($listener)), 'the seek never dials the sink');

	# A changed sink port is announced with a fresh id, and still not dialled.
	my $next_listener = start_stream_server();
	my $next_port = $next_listener->sockport;
	open $pfh, '>', $port_file or die "rewrite $port_file: $!";
	print {$pfh} $next_port, "\n";
	close $pfh;
	# The engine reads this file on the next status ask.
	my $streams_before_change = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 10,
	}));
	my @after = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	isnt($after[-1]{'stream'}, $now[-1]{'stream'},
		'a changed port re-announces with a fresh stream id');
	is($after[-1]{'sink_port'}, $next_port, 'and the new sink port');
	my $changed_token = $after[-1]{'native_token'} // '';
	like($changed_token, qr/\A[A-Za-z0-9_-]{32,64}\z/,
		'a new sink port mints a fresh run token');
	isnt($changed_token, $seek_token, 'different from the old stream token');
	ok(!-e native_record_path($seek_token), 'the previous bind record is removed');
	my $changed_record = native_record_read(native_record_path($changed_token));
	ok($changed_record, 'the rebound run record exists');
	is($changed_record->{'port'}, $next_port, 'and names the new sink port');
	is($changed_record->{'stream'}, $after[-1]{'stream'}, 'with the new stream id');
	is(scalar(@after), $streams_before_change + 1,
		'the changed port adds exactly one stream frame');
	my ($changed_state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($changed_state->{'stream'}, $after[-1]{'stream'},
		'the state reply names the re-announced stream');
	is($changed_state->{'sink_port'}, $next_port,
		'and the state reply carries the new live port');
	is($changed_state->{'stream_sink'}, 1, 'with the rebound sink present');
	is($changed_state->{'native_token'}, $changed_token,
		'and the rebound run token');
	ok(!scalar(pending_connections($next_listener)),
		'a port change never dials the sink either');

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'leaving stops the engine this route started');
	ok(!-e native_record_path($changed_token), 'leaving drops the run record');
	is_deeply([ native_record_files() ], [], 'no native record is left behind');
}

# --- a native run without a port refuses instead of hanging ------------------
{
	local $Manager::studio_video_poll_tries = 3;
	local $Manager::studio_video_poll_delay = 0.02;
	my $listener = start_stream_server();
	my ($path, $log) = start_engine(mode => 'fresh', port => 0);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p',
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));

	ok(pump_until(sub { $c->{'finished'} }, 2),
		'a native start with no sink port closes rather than hangs');
	my @errors = grep { ($_->{'type'} // '') eq 'error' } sent_texts($c);
	ok(@errors, 'it sends an error frame');
	is($errors[-1]{'error'}, 'the native video stream has no sink port',
		'with the native no-port sentence');
	ok($errors[-1]{'native'}, 'the failure is marked native for the page fallback');
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)), 0,
		'a failed native start never announces a stream');
	is((engine_actions($log))[-1], 'stop',
		'and the run it started is stopped');
}

# --- a non-native start replaces a native run on the same socket ------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the native run announces first');
	my ($native_stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	ok($native_stream->{'native'}, 'the first frame is native');
	my $native_token = $native_stream->{'native_token'} // '';
	like($native_token, qr/\A[A-Za-z0-9_-]{32,64}\z/,
		'the native run has a token record');
	ok(-f native_record_path($native_token), 'which exists before the fallback');

	# The page's shell refused the show; it asks for the ordinary relay on the
	# same socket, without `native`.
	my $actions_before = scalar(engine_actions($log));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start',
	}));
	ok(pump_until(sub {
		my @streams = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		return @streams > 1;
	}), 'a non-native start on the same socket takes the relay');
	my @streams = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	my $relay_stream = $streams[-1];
	ok(!exists $relay_stream->{'native'}, 'the fallback stream is not native');
	ok(!exists $relay_stream->{'sink_port'}, 'and carries no sink port');
	ok(!exists $relay_stream->{'native_token'}, 'and no native token');
	ok(!-e native_record_path($native_token),
		'the native-off rebuild removes the old record');
	is_deeply([ native_record_files() ], [],
		'a non-native run has no native record');
	isnt($relay_stream->{'stream'}, $native_stream->{'stream'},
		'with a fresh stream id for the rebuilt run');
	my @actions = engine_actions($log);
	is_deeply([ @actions[$actions_before .. $actions_before + 5] ],
		[qw(stop status plan seek start status)],
		'the native run is stopped and rebuilt as the ordinary relay');

	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "fmp4-after-native";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'the relay dials the sink');
		my @binaries = sent_binaries($c);
		is($binaries[0]{'binary'}, 'fmp4-after-native', 'and carries its exact bytes');
	}

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'leaving stops the replacement run');
}

# --- a stop drops the native run's record -----------------------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the native run announces before the person stops it');
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	my $token = $stream->{'native_token'} // '';
	ok(-f native_record_path($token), 'the run record exists');

	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'stop',
	}));
	ok($c->{'finished'}, 'stop finishes the socket');
	ok(!-e native_record_path($token), 'and drops the run record');
	is_deeply([ native_record_files() ], [], 'no capability is left on disk');
	is((engine_actions($log))[-1], 'stop', 'and the engine run is stopped');
}

# --- a stop during a pending native poll cancels the wait -------------------
{
	local $Manager::studio_video_poll_tries = 5;
	local $Manager::studio_video_poll_delay = 0.02;
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, status_hold => 1);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));
	# The first poll ran inside the start and found no port yet; its retry is
	# pending. Stop before that retry, then let the loop run past it.
	my $status_before_stop = scalar(grep { $_ eq 'status' } engine_actions($log));
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)), 0,
		'no stream is announced before the port arrives');
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'stop',
	}));
	ok($c->{'finished'}, 'stop finishes the socket');
	my $deadline = time + 0.15;
	Mojo::IOLoop->one_tick(0.01) while time < $deadline;
	my @after = engine_actions($log);
	is(scalar(grep { $_ eq 'status' } @after), $status_before_stop,
		'the pending native poll is cancelled by stop');
	is(scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c)), 0,
		'and no stream is re-announced after stop');
	is_deeply([ grep { $_ eq 'stop' } @after ], [ 'stop' ],
		'the run is stopped once');
}

# --- a native state ask after the engine stops releases the run ------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my $running_file = "$dir/running.txt";
	my ($path, $log) = start_engine(mode => 'fresh', port => $port, running_file => $running_file);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 3, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the native run announces before the engine stops');
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	my $stop_token = $stream->{'native_token'} // '';
	like($stop_token, qr/\A[A-Za-z0-9_-]{32,64}\z/,
		'the native run is record-bearing before it stops');
	ok(-f native_record_path($stop_token), 'and the record exists');

	# Another program (or a crash) stops the engine; the native route has no
	# relay close to tell it, so the state ask is the place it learns.
	open my $rfh, '>', $running_file or die "write $running_file: $!";
	print {$rfh} "0\n";
	close $rfh;
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 20,
	}));
	my ($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	ok($state, 'a state ask after the engine stopped is answered');
	ok($state->{'native'}, 'the reply still names the native mode');
	is($state->{'sink_port'}, 0, 'with no live sink port');
	is($state->{'started'}, 0, 'and the route no longer claims a run');
	is($state->{'running'}, 0, 'because the engine is stopped');
	is($state->{'stream_sink'}, 0, 'with no stream sink');
	is($state->{'stream'}, $stream->{'stream'}, 'while keeping the last stream id');
	ok(!exists $state->{'native_token'}, 'and no revoked run token');
	ok(!-e native_record_path($stop_token),
		'a stopped engine drops the native record');

	# The run was released, so a later start is not dropped as a second start.
	unlink $running_file;
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start',
	}));
	ok(pump_until(sub {
		my @streams = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		return @streams > 1;
	}), 'a later start rebuilds after the engine stop');
	my @streams = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	ok(!exists $streams[-1]{'native'}, 'the rebuilt run takes the ordinary relay');
	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "fmp4-after-stop";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'and dials the sink');
	}

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'leaving stops the rebuilt engine run');
}

# --- a native audio-engine state is the jawn-audio master clock ------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my $pos_file = "$dir/audio-position.txt";
	open my $pfh, '>', $pos_file or die "write $pos_file: $!";
	print {$pfh} "10.5\n";
	close $pfh;
	my ($vpath, $vlog) = start_engine(mode => 'fresh', port => $port);
	my ($apath, $alog) = start_audio_engine(position_file => $pos_file);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $vpath;
	local $ENV{JAWNOS_AUDIO_SOCKET} = $apath;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 10.5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1, audio_engine => 1,
	}));
	my ($probe) = grep { ($_->{'type'} // '') eq 'probe' } sent_texts($c);
	ok($probe && $probe->{'audio_engine'}, 'the hello keeps the audio-engine path');

	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the native audio-engine run announces its stream');
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	ok($stream->{'native'}, 'the stream stays native');
	my ($audio_plan) = grep { ($_->{'action'} // '') eq 'plan' && ref $_->{'plan'} eq 'HASH' } reverse engine_requests($vlog);
	ok($audio_plan, 'the audio-engine run asked the engine to plan');
	is($audio_plan->{'plan'}{'mux_audio'}, 0, 'and its plan leaves the sound to jawn-audio');

	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 30,
	}));
	my ($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	ok($state, 'the native audio-engine state is answered');
	is($state->{'time'}, 10.5, 'time is the jawn-audio master position');
	is($state->{'paused'}, 0, 'the playing transport is not paused');
	is($state->{'rate'}, 1, 'rate is the realtime 1.0');
	is($state->{'audio_live'}, 1, 'audio_live marks the playing transport live');
	ok($state->{'native'}, 'the native marker stays');
	is($state->{'sink_port'}, $port, 'with the sink port');
	is($state->{'stream'}, $stream->{'stream'}, 'and the stream id');
	is($state->{'started'}, 1, 'started is still named');
	is($state->{'running'}, 1, 'running is still named');
	is($state->{'owner'}, 1, 'owner is still named');
	is($state->{'stream_sink'}, 1, 'stream_sink is still named');

	# Move the master independently of the route's remembered second; the
	# reply must follow the engine, not the start second.
	open $pfh, '>', $pos_file or die "rewrite $pos_file: $!";
	print {$pfh} "17.25\n";
	close $pfh;
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 31,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'time'}, 17.25, 'a changed master position is read from the engine');
	is($state->{'audio_live'}, 1, 'a readable playing transport stays live');

	# A seek restarts the stream at the new second; the engine reports it.
	my $streams_before_seek = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'seek', time => 30,
	}));
	ok(pump_until(sub {
		my $now = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		return $now > $streams_before_seek;
	}), 'a native audio-engine seek re-announces the stream');
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 32,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'time'}, 30, 'a seek reports the master position at the new second');
	is($state->{'paused'}, 0, 'and the restarted transport is playing');
	is($state->{'audio_live'}, 1, 'and the seeked transport is live');

	my @starts = grep { ($_->{'cmd'} // '') eq 'transport' && ($_->{'action'} // '') eq 'start' }
		audio_requests($alog);
	ok(scalar(grep { defined $_->{'position'} && $_->{'position'} == 30 } @starts),
		'the seek restarted the audio transport at the same second');

	# jawn-audio owns this run's clock, so the route must not clear the master
	# the supervisor is about to feed; a stray clear would fight that feed.
	pump_for(0.3);
	ok(!scalar(grep { $_ eq 'clock' } engine_actions($vlog)),
		'the audio-engine route never clears the supervisor\'s master');

	# Another program stops the transport under this run: the route still holds
	# audio_started, but a stopped session it did not pause is not live. Its
	# position stays readable for display.
	my $external_stop = JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 5);
	ok(ref $external_stop eq 'HASH' && $external_stop->{'ok'},
		'the fake transport can be stopped externally');
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 34,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'audio_live'}, 0, 'an externally stopped transport is not live');
	is($state->{'time'}, 30, 'but its last position is still displayed');
	is($state->{'paused'}, 1, 'and the stopped transport reads as paused');

	# A pause stops the transport; the engine keeps the stopped position.
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'pause', time => 31,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 33,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'time'}, 30, 'a paused run still reports the master position');
	is($state->{'paused'}, 1, 'and marks the transport paused');
	is($state->{'rate'}, 1, 'with the same realtime rate');
	is($state->{'audio_live'}, 1, 'a route-intended pause stays live');

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($vlog))[-1], 'stop', 'leaving stops the video engine');
	my @audio_actions = map { $_->{'action'} // '' } audio_requests($alog);
	is($audio_actions[-1], 'stop', 'and stops the audio transport');
}

# --- an MSE audio-engine run also leaves the clock to the supervisor -------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($vpath, $vlog) = start_engine(mode => 'fresh', port => $port);
	my ($apath, $alog) = start_audio_engine(position => 4);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $vpath;
	local $ENV{JAWNOS_AUDIO_SOCKET} = $apath;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 4, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', audio_engine => 1,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start',
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the MSE audio-engine run announces its relay stream');
	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "fmp4-audio-master";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'its relay still carries the picture');
	}

	# Let one clear window pass; a wrongly scheduled clear would fire here.
	pump_for(0.3);
	ok(!scalar(grep { $_ eq 'clock' } engine_actions($vlog)),
		'an MSE audio-engine run never clears the supervisor\'s master');

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($vlog))[-1], 'stop', 'leaving stops the MSE run');
	my @audio_actions = map { $_->{'action'} // '' } audio_requests($alog);
	is($audio_actions[-1], 'stop', 'and stops the audio transport');
}

# --- a lost audio engine marks the native clock not live -------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my $pos_file = "$dir/audio-lost-position.txt";
	open my $pfh, '>', $pos_file or die "write $pos_file: $!";
	print {$pfh} "12.5\n";
	close $pfh;
	my $fail_file = "$dir/audio-fail.txt";
	my ($vpath, $vlog) = start_engine(mode => 'fresh', port => $port);
	my ($apath, $alog, $apid) = start_audio_engine(
		position_file => $pos_file, fail_file => $fail_file);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $vpath;
	local $ENV{JAWNOS_AUDIO_SOCKET} = $apath;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 12.5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', native => 1, audio_engine => 1,
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'start', native => 1,
	}));
	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the native audio-engine run starts before the engine is lost');

	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 40,
	}));
	my ($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'audio_live'}, 1, 'the started transport is live');
	is($state->{'time'}, 12.5, 'with its position');

	# The master advances while both the route and the engine still answer.
	open $pfh, '>', $pos_file or die "rewrite $pos_file: $!";
	print {$pfh} "21.75\n";
	close $pfh;
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 41,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'time'}, 21.75, 'the live position is remembered');
	is($state->{'audio_live'}, 1, 'and the transport remains live');

	# The engine now answers every command with an error.
	open my $ffh, '>', $fail_file or die "write $fail_file: $!";
	print {$ffh} "1\n";
	close $ffh;
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 42,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'audio_live'}, 0, 'an errored audio engine is not live');
	is($state->{'time'}, 21.75, 'and the last remembered position is kept');
	is($state->{'rate'}, 1, 'while the realtime rate stays named');

	# The same socket recovers: the marker follows the status again.
	unlink $fail_file;
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 43,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'audio_live'}, 1, 'a recovered engine is live again');
	is($state->{'time'}, 21.75, 'at the same remembered position');

	# The socket disappears entirely: no clock, but the display keeps its last
	# position and the marker says the master cannot be trusted.
	kill 'KILL', $apid;
	waitpid($apid, 0);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 44,
	}));
	($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	is($state->{'audio_live'}, 0, 'an unreadable audio socket is not live');
	is($state->{'time'}, 21.75, 'and still shows the last remembered position');
	is($state->{'paused'}, 0, 'with the pause intent it had');
	ok($state->{'native'}, 'while the native marker stays');
	is($state->{'sink_port'}, $port, 'and the sink port stays');

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($vlog))[-1], 'stop', 'leaving still stops the video engine');
}

# --- a start without native keeps the MSE relay, byte for byte --------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = NativeFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p',
	}));
	$c->{'handlers'}{'text'}->($c, encode_json({ type => 'control', action => 'start' }));

	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'a non-native start announces its stream');
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
	ok(!exists $stream->{'native'}, 'the relay stream frame has no native marker');
	ok(!exists $stream->{'sink_port'}, 'and no sink port');
	ok(!exists $stream->{'native_token'}, 'and no native token');
	my ($relay_plan) = grep { ($_->{'action'} // '') eq 'plan' && ref $_->{'plan'} eq 'HASH' } reverse engine_requests($log);
	ok($relay_plan, 'the browser-audio run planned the engine');
	is($relay_plan->{'plan'}{'mux_audio'}, 1, 'and its plan keeps the sound in the muxed stream');
	is_deeply([ native_record_files() ], [], 'a non-native start writes no record');

	# A non-native state reply keeps its old shape: no native fields.
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'control', action => 'state', seq => 11,
	}));
	my ($state) = grep { ($_->{'type'} // '') eq 'state' } reverse sent_texts($c);
	ok($state, 'a non-native state ask is answered');
	ok(!exists $state->{'native'}, 'the relay state reply has no native marker');
	ok(!exists $state->{'sink_port'}, 'and no sink port');
	ok(!exists $state->{'native_token'}, 'and no native token');
	ok(!exists $state->{'rate'}, 'and no rate field');
	ok(!exists $state->{'audio_live'}, 'and no audio_live field');
	is($state->{'stream'}, $stream->{'stream'}, 'but it still names the stream');
	is($state->{'stream_sink'}, 1, 'and the relay sink');

	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "fmp4-native-regression";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'the loopback bytes are relayed');
		my @binaries = sent_binaries($c);
		is($binaries[0]{'binary'}, 'fmp4-native-regression',
			'exact engine bytes, unreformatted, on the ordinary path');
	}

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'leaving still stops the engine');
}

done_testing();
