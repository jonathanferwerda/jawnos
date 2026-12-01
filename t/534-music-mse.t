# tests-for: perl/Music/04_music_websockets.pl perl/hooks.pl perl/help/topics_apps.pl lib/JawnOS/Video/Engine.pm
# covers:    the Music MSE websocket: an unapproved session is refused, a
#            non-media file is refused with the source helper's sentence, the
#            engine is checked for a stale stream or a busy program, the plan /
#            seek / start order and the stream-sink status poll, the clock clear
#            that releases a nonzero start's pinned master (and the absence of a
#            seek for a zero start), the recurring clear after an in-place seek
#            that stops on the next fragment, the stream reply and the raw binary
#            relay, an in-place seek that keeps the run and the relay (no re-dial),
#            a close that stops the engine, a busy engine that is left alone, a stale
#            stream run that is replaced, and a missing engine that answers with a
#            sentence. The engine is a fake Unix socket and the sink is a fake TCP
#            listener; no jawn-video binary is required.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use Cwd qw(abs_path);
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

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

# --- a media file and the two containment answers ---------------------------
my $dir = tempdir(CLEANUP => 1);
my $video = "$dir/track.mp4";
open my $vfh, '>', $video or die "create $video: $!";
print {$vfh} "\0" x 128;
close $vfh;
my $video_abs = abs_path($video);

# The real source helper is used; only the media-root test is stubbed, so the
# route's validation is not replaced by a test double.
package subs;
our $media_allowed = 1;
sub media_path_allowed { return $media_allowed }
sub random_string_creator { return 'mse' . int(rand(1_000_000)) }

package main;

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package MseFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package MseFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return MseFakeRoutes->new(shift) }
}

$APP = MseFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# --- the stream port helper --------------------------------------------------
{
	is(Manager::studio_video_stream_port({
		ok    => 1,
		sinks => [
			{ name => 'preview', port => 1111 },
			{ name => 'stream',  port => 2222, format => 'fmp4' },
		],
	}), 2222, 'the stream port is read by name');

	is(Manager::studio_video_stream_port({
		ok    => 1,
		sinks => [ { name => 'preview', port => 1111 } ],
	}), 0, 'a preview alone has no stream port');

	is(Manager::studio_video_stream_port({ ok => 0, error => 'no engine' }), 0,
		'a stopped engine has no stream port');
	is(Manager::studio_video_stream_port(undef), 0, 'no status has no stream port');
	is(Manager::studio_video_stream_port({
		ok    => 1,
		sinks => [ { name => 'stream', port => 70000 } ],
	}), 0, 'an out-of-range stream port is refused');
}

# --- the stale-run check is by name, even before the port binds -------------
{
	ok(Manager::studio_video_has_stream_sink({
		ok => 1, sinks => [ { name => 'preview', port => 1111 }, { name => 'stream', port => 0 } ],
	}), 'a stream sink with no port yet still names a stale Music run');
	ok(!Manager::studio_video_has_stream_sink({
		ok => 1, sinks => [ { name => 'preview', port => 1111 }, { name => 'broadcast', port => 2222 } ],
	}), 'a preview and broadcast have no stream sink');
	ok(!Manager::studio_video_has_stream_sink({ ok => 0, error => 'no engine' }),
		'a stopped engine has no stream sink');
	ok(!Manager::studio_video_has_stream_sink(undef), 'no status has no stream sink');
}

# --- fake browser ------------------------------------------------------------
{
	package MseFakeTx;
	sub new { return bless { sent => [], write => '' }, shift }
	sub send {
		my ($self, $message) = @_;
		push @{ $self->{'sent'} }, $message;
		return 1;
	}
}
{
	package MseFakeController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			auth     => $args{'auth'},
			rendered => 0,
			handlers => {},
			finished => 0,
			tx       => MseFakeTx->new,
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

# Mojo's loop is the real one; these pump it for at most a few seconds so the
# poll timer, the loopback dial and the stream read each get a turn.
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
				if ($running) {
					my $sinks = ($mode eq 'busy')
						? [ { name => 'preview', port => 1111 } ]
						: [ { name => 'stream', port => $port, format => 'fmp4' } ];
					$reply = { ok => 1, running => 1, sinks => $sinks };
				}
				else {
					$reply = { ok => 1, running => 0, sinks => [] };
				}
			}
			elsif ($action eq 'plan') { $reply = { ok => 1 } }
			elsif ($action eq 'seek')  { $reply = { ok => 1 } }
			elsif ($action eq 'clock') { $reply = { ok => 1 } }
			elsif ($action eq 'start') { $running = 1; $reply = { ok => 1, running => 1 } }
			elsif ($action eq 'stop')  { $running = 0; $reply = { ok => 1, running => 0 } }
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

my $route = $APP->{routes}{'/manager/music/video/mse'};
ok(ref $route eq 'CODE', 'the MSE websocket route is registered');

# --- auth refusal ------------------------------------------------------------
{
	my ($path, $log) = start_engine(mode => 'fresh');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	my $c = MseFakeController->new(auth => undef);
	$route->($c);
	is($c->{'rendered'}, 403, 'an unapproved session is refused with 403');
	is(scalar engine_actions($log), 0, 'and the engine is never asked anything');
}

# --- a non-media file is refused with the source sentence --------------------
{
	my ($path, $log) = start_engine(mode => 'fresh');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 0 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	}));

	my @texts = sent_texts($c);
	is(scalar @texts, 1, 'one refusal sentence is sent');
	is($texts[0]{'type'}, 'error', 'it is an error frame');
	is($texts[0]{'error'}, 'the video source is outside the media folders',
		'the source helper names the reason');
	ok($c->{'finished'}, 'and the socket closes for the fallback');
	is(scalar engine_actions($log), 0, 'the engine is never planned');
}

# --- plan, seek, start, then the stream relay -------------------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 12.5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	}));

	ok(pump_until(sub {
		my @texts = sent_texts($c);
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } @texts);
	}), 'the stream reply is sent once the sink port is known');

	my @texts = sent_texts($c);
	my ($stream) = grep { ($_->{'type'} // '') eq 'stream' } @texts;
	is($stream->{'type'}, 'stream', 'the reply is a stream frame');
	is($stream->{'format'}, 'fmp4', 'it names fragmented MP4');
	is($stream->{'codec'}, 'avc1.42C01F', 'and the H.264 codec string');
	is($stream->{'start'}, 12.5, 'with the playhead the browser sent');
	ok(($stream->{'stream'} // '') =~ /\S/, 'and a stream id');

	my @requests = engine_requests($log);
	is_deeply([ map { $_->{'action'} } @requests ],
		[qw(status plan seek start status clock)],
		'the engine is asked status, plan, seek, start, status for the port, then a clock clear at relay open');
	ok(scalar(grep { ($_->{'action'} // '') eq 'clock' } @requests),
		'a nonzero start clears the pinned master once the relay opens');
	my ($plan) = grep { ($_->{'action'} // '') eq 'plan' } @requests;
	is_deeply($plan->{'plan'}{'source'}, { kind => 'ffmpeg', path => $video_abs },
		'the plan names the Music file by its resolved path');
	is_deeply($plan->{'plan'}{'sinks'},
		[ { kind => 'stream', port => 0, format => 'fmp4' } ],
		'and asks for one fMP4 stream sink');
	is_deeply($plan->{'plan'}{'inserts'}, [], 'with no inserts of its own');
	my ($seek) = grep { ($_->{'action'} // '') eq 'seek' } @requests;
	is($seek->{'master_sample'}, 600000, 'the seek is int(time * 48000)');
	is($seek->{'rate'}, 48000, 'at 48 kHz');

	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "fmp4-chunk-one";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'the loopback bytes are relayed');
		my @binaries = sent_binaries($c);
		is($binaries[0]{'binary'}, 'fmp4-chunk-one', 'exact engine bytes, unreformatted');
	}

	# --- a seek keeps the run and the relay, and sends a new stream reply ---
	{
		my $before = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
		my $actions_before = scalar(engine_actions($log));
		$c->{'handlers'}{'text'}->($c, encode_json({
			type => 'control', action => 'seek', time => 30,
		}));
		ok(pump_until(sub {
			my $now = scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
			return $now > $before;
		}), 'a seek sends a second stream reply');
		my @now = grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c);
		is($now[-1]{'start'}, 30, 'with the new playhead');

		my @actions = engine_actions($log);
		my @after = @actions[$actions_before .. $#actions];
		ok(scalar(grep { $_ eq 'seek' } @after),
			'a seek seeks the running worker in place');
		ok(!scalar(grep { $_ eq 'plan' || $_ eq 'stop' || $_ eq 'status' } @after),
			'with no status poll, stop or replan');
		is($after[1] // '', 'clock', 'a clock clear follows the seek at once');
		my @seeks = grep { ($_->{'action'} // '') eq 'seek' } engine_requests($log);
		is($seeks[-1]{'master_sample'}, 1440000, 'the in-place seek goes to int(30 * 48000)');

		# The engine keeps the loopback client across the seek, so the route
		# keeps its relay: no new connection is dialled, and the same socket
		# carries the new fragment.
		my $select = IO::Select->new($listener);
		is(scalar(@{[ $select->can_read(0.2) ]}), 0, 'the live relay is kept, not re-dialled');
		# The seek's clock clears repeat until the relay reads the new fragment;
		# pump the loop so the recurring clear fires, then prove the read stops it.
		my $clocks = sub { scalar(grep { ($_->{'action'} // '') eq 'clock' } engine_requests($log)) };
		my $clocks_before = $clocks->();
		pump_until(sub { $clocks->() > $clocks_before }, 0.6);
		cmp_ok($clocks->(), '>', $clocks_before,
			'the clock clear repeats while the new fragment is pending');

		if ($conn) {
			print {$conn} "fmp4-chunk-two";
			ok(pump_until(sub { scalar(sent_binaries($c)) >= 2 }), 'the same connection relays the new stream');
			my @binaries = sent_binaries($c);
			is($binaries[1]{'binary'}, 'fmp4-chunk-two', 'the same connection carries the new bytes');
			# The first new bytes stop the burst; drive one timer so the loop
			# returns, and prove the recurring clear did not fire again.
			my $clocks_at_read = $clocks->();
			my $sentinel = 0;
			Mojo::IOLoop->timer(0.3 => sub { $sentinel = 1 });
			pump_until(sub { $sentinel }, 1);
			is($clocks->(), $clocks_at_read, 'the first new fragment stops the recurring clock clears');
		}
	}

	# --- close stops the engine this route started -------------------------
	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'leaving stops the engine this route started');
}

# --- a zero start keeps the wall clock: no seek, and plan before start -------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'fresh', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, encode_json({
		type => 'hello', file => $video, time => 0, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	}));

	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'a zero start still announces its stream');

	my @actions = engine_actions($log);
	is_deeply(\@actions, [qw(status plan start status clock)],
		'a zero start plans, starts and clears the clock, with no seek');
	ok(!scalar(grep { $_ eq 'seek' } @actions), 'a fresh start at zero sends no seek');
	my ($plan_at, $start_at) = (-1, -1);
	for (my $i = 0; $i < @actions; $i++) {
		$plan_at = $i if $actions[$i] eq 'plan';
		$start_at = $i if $actions[$i] eq 'start';
	}
	cmp_ok($plan_at, '<', $start_at, 'the plan precedes the start');

	my $conn = accept_stream($listener);
	if ($conn) { binmode $conn; $conn->autoflush(1); }
	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'a zero start still stops the engine on leave');
}

# --- a busy engine is refused, never stopped ---------------------------------
{
	my ($path, $log) = start_engine(mode => 'busy');
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());

	my @texts = sent_texts($c);
	is(scalar @texts, 1, 'one refusal sentence is sent');
	is($texts[0]{'type'}, 'error', 'it is an error frame');
	is($texts[0]{'error'}, 'the video engine is busy with another program',
		'a Studio run is left alone');
	ok($c->{'finished'}, 'and the browser can fall back');
	is_deeply([ engine_actions($log) ], [qw(status)],
		'only the status check was made: no stop, no plan');
}

# --- a stale Music stream is stopped and replaced ----------------------------
{
	my $listener = start_stream_server();
	my $port = $listener->sockport;
	my ($path, $log) = start_engine(mode => 'stale', port => $port);
	local $ENV{JAWNOS_VIDEO_SOCKET} = $path;
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());

	ok(pump_until(sub {
		return scalar(grep { ($_->{'type'} // '') eq 'stream' } sent_texts($c));
	}), 'the replacement stream replies');

	is_deeply([ engine_actions($log) ],
		[qw(status stop plan seek start status clock)],
		'a stale stream run is stopped before the replacement is planned, then the clock clears');

	my $conn = accept_stream($listener);
	if ($conn) {
		binmode $conn;
		$conn->autoflush(1);
		print {$conn} "replacement";
		ok(pump_until(sub { scalar(sent_binaries($c)) }), 'the replacement relays');
	}

	$c->{'handlers'}{'finish'}->($c);
	is((engine_actions($log))[-1], 'stop', 'and leaving still stops it');
}

# --- a missing engine is one sentence, not a hung socket ---------------------
{
	local $ENV{JAWNOS_VIDEO_SOCKET} = "$dir/not-here.sock";
	local *subs::media_path_allowed = sub { 1 };

	my $c = MseFakeController->new(auth => 'approved');
	$route->($c);
	$c->{'handlers'}{'text'}->($c, hello_json());

	my @texts = sent_texts($c);
	is(scalar @texts, 1, 'a missing engine answers once');
	is($texts[0]{'type'}, 'error', 'with an error frame');
	like($texts[0]{'error'}, qr/not running on this machine/,
		'and the engine client names the missing engine');
	ok($c->{'finished'}, 'the socket closes so the ordinary player can play');
}

# --- the gate exemption and the help sentence --------------------------------
{
	my $hooks = slurp("$root/perl/hooks.pl");
	like($hooks, qr{\$path eq '/manager/music/video/mse'},
		'the MSE path is exempt from the login gate');
	like($hooks, qr{\$path eq '/manager/music/video' \|\|[\s\S]*?/manager/music/video/mse},
		'beside the existing Music video exemption');
}

{
	require "$root/perl/help.pl";
	my $topic = $help::topic{'music'};
	ok(ref $topic eq 'HASH', 'the Music help topic exists');
	my $body = join("\n", @{ $topic->{'body'} || [] });
	like($body, qr/through the engine's live picture stream/,
		'the help says the engine draws the live picture');
	like($body, qr/ordinary player remains the fallback/,
		'and that the ordinary player is the fallback');
	my $video_topic = $help::topic{'video'};
	if (ref $video_topic eq 'HASH') {
		my $video_body = join("\n", @{ $video_topic->{'body'} || [] });
		unlike($video_body, qr/MSE/, 'the separate Video player topic is untouched');
	}
}

# The same hello shape every scenario sends.
sub hello_json {
	return encode_json({
		type => 'hello', file => $video, time => 5, playing => 1,
		rate => 1, width => 1280, height => 720, fps => 24,
		quality => '720p', enhance => {},
	});
}

done_testing();
