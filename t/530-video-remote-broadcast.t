# tests-for: perl/Music/03_remote_video.pl perl/Music/04_music_websockets.pl public/js/music.js perl/help/topics_apps.pl docs/video-engine.md
# covers:    The remote signed-WSS program broadcast: the source hello's format,
#            the peer source open_info's format, the Studio program route
#            opening only enabled mvo peers with a null context, the JVID
#            forward and close, the receiver's JVID branch, the help sentence
#            and the docs note.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use Socket qw(AF_UNIX SOCK_STREAM SOL_SOCKET SO_SNDBUF);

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

# --- load the two websocket files without a Mojolicious app ------------------
our $APP;
{
	package VideoRemoteFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub _store {
		my ($self, $path, $cb) = @_;
		$self->{'app'}->{'routes'}->{$path} = $cb;
		return $self;
	}
	sub websocket { return $_[0]->_store($_[1], $_[2]) }
	sub get { return $_[0]->_store($_[1], $_[2]) }
	sub post { return $_[0]->_store($_[1], $_[2]) }
}
{
	package VideoRemoteFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return VideoRemoteFakeRoutes->new(shift) }
}

# --- small fakes for the peer source, the controller and the null context ----
{
	package VideoRemoteFakeTx;
	sub new { return bless { sent => [], handlers => {}, write => '' }, shift }
	sub is_websocket { return 1 }
	sub send { my ($self, $msg) = @_; push @{ $self->{'sent'} }, $msg; return 1 }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub finish { return 1 }
}
{
	package VideoRemoteFakeCtx;
	sub new { my ($class, %args) = @_; return bless { tx => ($args{'tx'} || VideoRemoteFakeTx->new) }, $class }
	sub tx { return $_[0]->{'tx'} }
}
{
	package VideoRemoteFakeUA;
	sub new {
		my ($class, %args) = @_;
		return bless { tx => ($args{'tx'} || VideoRemoteFakeTx->new), url => '' }, $class;
	}
	sub connect_timeout { return $_[0] }
	sub request_timeout { return $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub insecure { return $_[0] }
	sub on { return $_[0] }
	sub websocket {
		my ($self, $url, $cb) = @_;
		$self->{'url'} = $url;
		$cb->($self, $self->{'tx'});
		return $self->{'tx'};
	}
}
{
	package VideoRemoteDbResult;
	sub new { my ($class, @rows) = @_; return bless { rows => \@rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}
{
	package VideoRemoteSinkTx;
	sub new {
		my ($class, %args) = @_;
		return bless { sent => [], write => ($args{'write'} // ''), handlers => {}, connection => $args{'connection'} }, $class;
	}
	sub send { my ($self, $msg) = @_; push @{ $self->{'sent'} }, $msg; return 1 }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub connection { return $_[0]->{'connection'} }
}
{
	package VideoRemoteFakePeerStream;
	sub handle { return $_[0]->{'handle'} }
}
{
	package VideoRemoteFakeLoop;
	sub new { my ($class, $handle) = @_; return bless { handle => $handle }, $class }
	sub stream { my ($self, $id) = @_; return bless { handle => $self->{'handle'} }, 'VideoRemoteFakePeerStream' }
}
{
	package VideoRemoteFakeStream;
	sub new { return bless { handlers => {}, closed => 0 }, shift }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub close { $_[0]->{'closed'} = 1; return 1 }
}
{
	package VideoRemoteFakeController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			auth     => $args{'auth'},
			params   => $args{'params'} || {},
			rendered => 0,
			handlers => {},
			finished => 0,
			tx       => ($args{'tx'} || VideoRemoteFakeTx->new),
		}, $class;
	}
	sub session { return $_[0]->{'auth'} }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name} }
	sub rendered { my ($self, $code) = @_; $self->{'rendered'} = $code; return $self }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub tx { return $_[0]->{'tx'} }
	sub finish { $_[0]->{'finished'} = 1; return $_[0] }
}

package main;

$APP = VideoRemoteFakeApp->new;
*Manager::app = sub { $APP };

my $loaded_video = do "$root/perl/Music/03_remote_video.pl";
is($@, '', 'the remote video file compiles');
ok($loaded_video, 'the remote video file loads');

my $loaded_ws = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded_ws, 'the websocket file loads');

# --- the source hello tells the receiver it is sending JVID ------------------
{
	my @uas;
	no warnings 'redefine';
	local *Mojo::UserAgent::new = sub {
		my $ua = VideoRemoteFakeUA->new;
		push @uas, $ua;
		return $ua;
	};
	local *Manager::music_source_row = sub {
		return { uuid => 'uuid-peer', device => 'computer', ip => '10.0.0.9', fqdn => 'peer.test' };
	};
	local *Manager::music_video_source_uri = sub {
		return ('wss://peer.test/manager/music/video', 0);
	};
	local *subs::signatorial_designer = sub { return 'source-sign' };

	my $ctx = VideoRemoteFakeCtx->new;
	my $st = {
		stream  => 'program-stream',
		clients => {},
		want    => { 'peer.test' => 1 },
		hello   => { title => 'Studio program', width => 0, height => 0, fps => 15, format => 'jvid', delay_ms => 0 },
	};
	Manager::music_video_source_client_open($ctx, $st, 'peer.test');

	my $hello;
	for my $msg (@{ $uas[0]->{'tx'}->{'sent'} }) {
		next unless ref $msg eq 'HASH' && ($msg->{'text'} // '');
		my $d = eval { decode_json($msg->{'text'}) };
		$hello = $d if $d && ($d->{'type'} // '') eq 'hello';
	}
	ok($hello, 'the peer receives a hello');
	is($hello->{'format'}, 'jvid', 'the hello carries the state format');
	is($hello->{'stream'}, 'program-stream', 'with the program stream id');
	ok($st->{'clients'}->{'peer.test'}, 'the client is tracked');
	is($st->{'clients'}->{'peer.test'}->{'ready'}, 0, 'and starts not ready');
}

# --- a peer the resolver cannot prove reports the reason, never silence ------
# The live source sent the stream reply and then no `peer` event at all for
# minutes, because the file returned before it dialled and before any send
# (v0.1.4179). A missing route or a listener that answered nothing must name the
# reason on the source socket.
{
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return 'source-sign' };
	local *Mojo::IOLoop::timer = sub { return };
	local *Manager::music_source_row = sub {
		return { uuid => 'uuid-peer', device => 'computer', ip => '100.64.0.1', fqdn => 'peer.test', connection => 'active' };
	};
	my @cases = (
		[ 'a listener that answered nothing', sub { return ('wss://peer.test/manager/music/video', 0, 0) }, 'no listener' ],
		[ 'no address at all',                sub { return () },                                          'no address' ],
	);
	for my $case (@cases) {
		my ($name, $uri, $want) = @$case;
		local *Manager::music_video_source_uri = $uri;
		my $ctx = VideoRemoteFakeCtx->new;
		my $st = { stream => 's', clients => {}, want => { 'peer.test' => 1 }, hello => {} };
		Manager::music_video_source_client_open($ctx, $st, 'peer.test');
		my @decoded = map { eval { decode_json($_->{'text'}) } || {} }
			grep { ref $_ eq 'HASH' && defined $_->{'text'} } @{ $ctx->tx->{'sent'} };
		my ($peer) = grep { ($_->{'type'} // '') eq 'peer' } @decoded;
		ok($peer, "$name: a peer event is sent");
		is($peer ? $peer->{'state'} : undef, 'error', "$name: it is an error state");
		is($peer ? $peer->{'error'} : undef, $want, "$name: carrying the short reason");
		my ($err) = grep { ($_->{'type'} // '') eq 'error' } @decoded;
		is($err ? $err->{'error'} : undef, $want, "$name: the existing error shape carries the same reason");
		ok(!$st->{'clients'}->{'peer.test'}, "$name: no dead client is tracked");
	}
}

# --- the peer source branch carries format into the receiver's open info ----
{
	my @commands;
	no warnings 'redefine';
	local *subs::db_select = sub { return VideoRemoteDbResult->new({ pubkey => 'pk', uuid => 'uuid-peer' }) };
	local *subs::peer_verify = sub { return 1 };
	local *subs::random_string_creator = sub { return 'generated' };
	local *Mojo::IOLoop::timer = sub { return };
	local *Manager::music_video_receiver_command = sub {
		my ($id, $info, $open) = @_;
		push @commands, { id => $id, info => $info, open => $open };
	};

	my $c = VideoRemoteFakeController->new(
		auth   => 'approved',
		params => { peer => 1, signatorial => 'peer-sign', stream => 'peerstream' },
	);
	$APP->{'routes'}->{'/manager/music/video'}->($c);
	$c->{'handlers'}->{'text'}->($c, encode_json({
		type => 'hello', format => 'jvid', title => 'Program', width => 0, height => 0, fps => 15,
	}));
	is(scalar(@commands), 1, 'the hello opens the receiver once');
	is($commands[0]->{'open'}, 1, 'as an open command');
	is($commands[0]->{'info'}->{'format'}, 'jvid', 'the open info carries the format');
}

# --- the Studio program route fans JVID out to enabled mvo peers -------------
{
	my @dialled;
	my @opened;
	my @forwarded;
	my @closed;
	my $stream = VideoRemoteFakeStream->new;

	no warnings 'redefine';
	local *Mojo::IOLoop::client = sub {
		my ($class, $args, $cb) = @_;
		push @dialled, $args;
		$cb->(undef, undef, $stream);
		return;
	};
	local *Mojo::IOLoop::timer = sub { return };
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, sinks => [ { name => 'broadcast', port => 2468 } ] };
	};
	local *subs::random_string_creator = sub { return 'remote-stream' };
	local *Manager::music_video_machines = sub {
		return [
			{ key => 'peer.on', enabled => 1 },
			{ key => 'peer.off', enabled => 0 },
			{ key => 'peer.also', enabled => 1 },
		];
	};
	local *Manager::music_video_source_client_open = sub {
		my ($ctx, $st, $key) = @_;
		push @opened, { ctx => $ctx, st => $st, key => $key };
	};
	local *Manager::music_video_source_close = sub {
		my ($st) = @_;
		push @closed, $st;
	};
	local *Manager::music_video_program_forward = sub {
		my ($st, $frame) = @_;
		push @forwarded, { st => $st, frame => $frame };
	};

	my $c = VideoRemoteFakeController->new(auth => 'approved');
	$APP->{'routes'}->{'/manager/studio/video/program'}->($c);

	is(scalar(@dialled), 1, 'the viewer dials the broadcast sink once');
	is($dialled[0]->{'port'}, 2468, 'to the broadcast port');
	is(scalar(@opened), 2, 'only the two enabled peers are opened');
	my %keys = map { $_->{'key'} => 1 } @opened;
	ok($keys{'peer.on'} && $keys{'peer.also'}, 'both enabled keys are opened');
	ok(!$keys{'peer.off'}, 'the disabled peer is not opened');
	isa_ok($opened[0]->{'ctx'}, 'Manager::VideoNullCtx');

	my $null_tx = $opened[0]->{'ctx'}->tx;
	ok($null_tx->is_websocket, 'the null tx answers is_websocket');
	ok($null_tx->send({ text => 'discarded' }), 'and its send discards');

	my $remote = $opened[0]->{'st'};
	is($remote->{'hello'}->{'format'}, 'jvid', 'the remote source asks for JVID');
	is($remote->{'hello'}->{'fps'}, 15, 'at fifteen frames a second');
	is($remote->{'stream'}, 'remote-stream', 'on a generated stream id');
	ok($opened[0]->{'st'} == $opened[1]->{'st'}, 'both peers share one remote state');
	is($remote->{'browser'}, $opened[0]->{'ctx'}, 'the retry path gets the null context too');
	is_deeply([ sort keys %{ $remote->{'want'} } ], [ 'peer.also', 'peer.on' ], 'only enabled peers are wanted');

	my $frame = 'JVID'
		. pack('n', 1) . pack('n', 0)
		. pack('N', 2) . pack('N', 2) . pack('N', 8)
		. pack('N', 0) . pack('N', 0) . pack('N', 0)
		. ("\x01\x02\x03\x04\x05\x06\x07\x08" x 2);
	is(length($frame), 48, 'the test frame is a 32-byte header plus stride times height');
	$stream->{'handlers'}->{'read'}->($stream, $frame);

	is(scalar(@forwarded), 1, 'the program frame is forwarded to the peers');
	is($forwarded[0]->{'st'}, $remote, 'against this viewer\'s remote state');
	is($forwarded[0]->{'frame'}, $frame, 'as the engine\'s own bytes');

	my $binary = grep { ref $_ eq 'HASH' && defined $_->{'binary'} } @{ $c->tx->{'sent'} };
	is($binary, 1, 'the same frame still reaches the local Studio viewer');

	$c->{'handlers'}->{'finish'}->($c);
	is(scalar(@closed), 1, 'leaving the viewer closes its remote peers');
	is($closed[0], $remote, 'and closes the same remote state');
}

# --- the route passes the engine's chosen format into the remote hello -------
{
	my @opened;
	my $stream = VideoRemoteFakeStream->new;

	no warnings 'redefine';
	local *Mojo::IOLoop::client = sub {
		my ($class, $args, $cb) = @_;
		$cb->(undef, undef, $stream);
		return;
	};
	local *Mojo::IOLoop::timer = sub { return };
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, sinks => [ { name => 'broadcast', port => 2468, format => 'mjpeg' } ] };
	};
	local *subs::random_string_creator = sub { return 'remote-stream' };
	local *Manager::music_video_machines = sub {
		return [ { key => 'peer.on', enabled => 1 } ];
	};
	local *Manager::music_video_source_client_open = sub {
		my ($ctx, $st, $key) = @_;
		push @opened, { ctx => $ctx, st => $st, key => $key };
	};
	local *Manager::music_video_source_close = sub { return };
	local *Manager::music_video_program_forward = sub { return };

	my $c = VideoRemoteFakeController->new(auth => 'approved');
	$APP->{'routes'}->{'/manager/studio/video/program'}->($c);

	is(scalar(@opened), 1, 'one enabled peer is opened');
	is($opened[0]->{'st'}->{'hello'}->{'format'}, 'mjpeg',
		'the remote hello carries the engine\'s chosen format, not a viewer guess');
}

# --- only a ready peer with room gets a program frame -----------------------
{
	my $ready = VideoRemoteSinkTx->new;
	my $waiting = VideoRemoteSinkTx->new;
	my $down = VideoRemoteSinkTx->new;
	my $blocked = VideoRemoteSinkTx->new(write => 'x' x 1_000_001);
	my $st = { clients => {
		ready   => { up => 1, ready => 1, tx => $ready },
		waiting => { up => 1, ready => 0, tx => $waiting },
		down    => { up => 0, ready => 1, tx => $down },
		blocked => { up => 1, ready => 1, tx => $blocked },
	} };
	Manager::music_video_program_forward($st, 'PROGRAM');
	is_deeply($ready->{'sent'}, [ { binary => 'PROGRAM' } ], 'a ready peer gets the binary frame');
	is(scalar(@{ $waiting->{'sent'} }), 0, 'a peer whose receiver is not ready is skipped');
	is(scalar(@{ $down->{'sent'} }), 0, 'a down peer is skipped');
	is(scalar(@{ $blocked->{'sent'} }), 0, 'a peer with a megabyte queued is skipped');
}

# --- backpressure: one newest frame per peer, not a drop every 33 ms ---------
# The engine produced 30 fps, yet a busy peer's socket collected whole frames
# until the old 1 MB guard dropped them; the peer saw a few fps. The table
# drives the shared helper with a fake tx whose {write} length is settable, so
# a merely busy socket (1 KB queued, far below that old guard) still counts.
{
	my @cases = (
		{
			name => 'idle peer sends at once and clears the slot',
			frames => ['A'], sent => ['A'], pending => undef,
		},
		{
			name => 'busy peer keeps only the newest frame',
			queued => 1000, frames => ['A', 'B'], sent => [], pending => 'B',
		},
		{
			name => 'busy then idle sends the newest, never the old',
			queued => 1000, frames => ['A'],
			then => ['', ['B']], sent => ['B'], pending => undef,
		},
		{
			name => 'not ready keeps no slot', ready => 0,
			queued => 1000, frames => ['A'], sent => [], pending => undef,
		},
		{
			name => 'down keeps no slot', up => 0,
			queued => 1000, frames => ['A'], sent => [], pending => undef,
		},
	);

	foreach my $case (@cases) {
		my $tx = VideoRemoteSinkTx->new(write => ('x' x ($case->{'queued'} // 0)));
		my $cl = {
			up => ($case->{'up'} // 1), ready => ($case->{'ready'} // 1), tx => $tx,
		};
		Manager::music_video_peer_frame($cl, $_) for @{ $case->{'frames'} };
		if ($case->{'then'}) {
			my ($write, $more) = @{ $case->{'then'} };
			$tx->{'write'} = $write;
			Manager::music_video_peer_frame($cl, $_) for @{ $more };
		}
		is_deeply([ map { $_->{'binary'} } @{ $tx->{'sent'} } ], $case->{'sent'},
			$case->{'name'} . ' - sent');
		is($cl->{'pending'}, $case->{'pending'}, $case->{'name'} . ' - pending slot');
	}

	# The tx drain event flushes the one held frame once frames stop.
	my $tx = VideoRemoteSinkTx->new(write => 'x' x 1000);
	my $cl = { up => 1, ready => 1, tx => $tx };
	Manager::music_video_peer_frame($cl, 'A');
	is($cl->{'pending'}, 'A', 'a busy peer holds exactly one frame');
	ok($tx->{'handlers'}->{'drain'}, 'and watches the tx drain');
	$tx->{'write'} = '';
	$tx->{'handlers'}->{'drain'}->($tx);
	is_deeply([ map { $_->{'binary'} } @{ $tx->{'sent'} } ], ['A'],
		'the drain sends the held frame without another frame');
	is($cl->{'pending'}, undef, 'and clears the slot');

	# One busy peer must not stop an idle one: the loop is per client.
	my $busy = VideoRemoteSinkTx->new(write => 'x' x 1000);
	my $idle = VideoRemoteSinkTx->new;
	my $st = { clients => {
		busy => { up => 1, ready => 1, tx => $busy },
		idle => { up => 1, ready => 1, tx => $idle },
	} };
	Manager::music_video_program_forward($st, 'F');
	is_deeply([ map { $_->{'binary'} } @{ $idle->{'sent'} } ], ['F'], 'the idle peer still sends');
	is(scalar @{ $busy->{'sent'} }, 0, 'the busy peer sends nothing yet');
	is($st->{'clients'}->{'busy'}->{'pending'}, 'F', 'the busy peer keeps the newest frame');

	# Regression proof: the old drop-newest guard skipped only above 1 MB, so a
	# merely busy socket still got every frame and kept no slot. The cases above
	# expect the opposite, so they fail against that guard.
	my $legacy = VideoRemoteSinkTx->new(write => 'x' x 1000);
	my $legacy_st = { clients => { k => { up => 1, ready => 1, tx => $legacy } } };
	foreach my $key (keys %{ $legacy_st->{'clients'} }) {
		my $l = $legacy_st->{'clients'}->{$key};
		next unless $l->{'up'} && $l->{'tx'} && $l->{'ready'};
		next if length($l->{'tx'}->{write} // '') > 1_000_000;
		$l->{'tx'}->send({ binary => 'A' });
	}
	is(scalar @{ $legacy->{'sent'} }, 1, 'the old guard sent on a 1 KB-queued socket');
	ok(!exists $legacy_st->{'clients'}->{'k'}->{'pending'},
		'and kept no slot - so the table catches the old behaviour');
}

# --- the peer socket's kernel send buffer is capped at open ------------------
# A bounded SO_SNDBUF is ~2-3 frames at this bitrate, so latency cannot hide in
# the kernel queue below the app's one-frame slot. The helper is driven with a
# real socketpair; the call site and the constant are pinned in the source.
{
	my ($a, $b);
	ok(socketpair($a, $b, AF_UNIX, SOCK_STREAM, 0), 'a socketpair stands in for the peer socket');
	my $loop = VideoRemoteFakeLoop->new($a);
	my $tx = VideoRemoteSinkTx->new(connection => 'conn-1');
	ok(Manager::music_video_peer_cap_send_buffer($loop, $tx, 32 * 1024),
		'the helper sets SO_SNDBUF');
	my $raw = getsockopt($a, SOL_SOCKET, SO_SNDBUF);
	my $got = defined $raw ? unpack('i', $raw) : -1;
	ok($got > 0 && $got <= 2 * 32 * 1024, "the send buffer is bounded (asked 32 KB, got $got)");
	close $a;
	close $b;
	my $src = slurp("$root/perl/Music/03_remote_video.pl");
	like($src, qr/our \$music_video_peer_sndbuf = 128 \* 1024;/,
		'the production cap is ~128 KB (~2-3 frames)');
	like($src, qr/&music_video_peer_cap_send_buffer\(\$ua->ioloop, \$tx\) if \$ua->can\('ioloop'\);/,
		'and it is applied when the peer client socket opens');
}

# --- the source carries the format and the remote relay ---------------------
my $video_src = slurp("$root/perl/Music/03_remote_video.pl");
like($video_src, qr/format => \(\$st->\{'hello'\}->\{'format'\} \|\| ''\)/,
	'the source hello takes the format from the state');
like($video_src, qr/ws_port => \(\$rm->\{'ws_port'\} \|\| \$st->\{'hello'\}->\{'ws_port'\} \|\| ''\)/,
	'the source hello carries the peer ws worker port');
like($video_src, qr/sub music_video_program_forward\(\$st, \$frame\)/,
	'the program forward helper exists');
like($video_src, qr/&music_video_peer_frame\(\$st->\{'clients'\}->\{\$key\}, \$frame\);\s*\n\s*\}\s*\n\}/,
	'it sends each peer through the one-slot helper');
like($video_src, qr/unless \(\$cl->\{'up'\} && \$cl->\{'ready'\}\) \{/,
	'the helper sends only to an up, ready peer');
my $handler_at = index($video_src, '$tx->on(text => sub');
my $hello_at = index($video_src, 'eval { $tx->send({text => encode_json($hello)}); }');
ok($handler_at >= 0 && $hello_at > $handler_at,
	'the peer text handler is installed before the hello');

my $ws_src = slurp("$root/perl/Music/04_music_websockets.pl");
like($ws_src, qr/format => \(\$d->\{'format'\} \|\| ''\)/,
	'the peer open info carries the format');
like($ws_src, qr/ws_port => \(\$d->\{'ws_port'\} \|\| ''\)/,
	'and the peer ws worker port');
like($ws_src, qr/\$remote = \{\s*\n\s*stream => &subs::random_string_creator\(20\),/,
	'the program route builds a remote source state');
like($ws_src, qr/format => \$format/, 'the remote hello takes the engine\'s broadcast format');
like($ws_src, qr/&music_video_source_client_open\(\$null_ctx, \$remote, \$row->\{'key'\}\);/,
	'and opens each enabled peer with the null context');
like($ws_src, qr/&music_video_program_forward\(\$remote, \$frame\) if \$remote;/,
	'the read loop forwards the engine frame after the local viewer');
like($ws_src, qr/&music_video_source_close\(\$remote\);/,
	'and the viewer close closes the remote peers');
like($ws_src, qr/package Manager::VideoNullCtx;/,
	'the null context is defined locally');

# --- the receiver draws JVID as it arrives ----------------------------------
my $js = slurp("$root/public/js/music.js");
like($js, qr/r\.format = String\(info\.format \|\| 'mjpeg'\);/,
	'the receiver remembers the stream format');
like($js, qr/magic\[0\] === 0x4A && magic\[1\] === 0x56 && magic\[2\] === 0x49 && magic\[3\] === 0x44/,
	'the frame reader branches on the JVID magic');
like($js, qr/jv\.getUint16\(4, false\)/, 'it reads the version big-endian');
like($js, qr/jv\.getUint32\(8, false\)/, 'the width big-endian');
like($js, qr/jv\.getUint32\(12, false\)/, 'the height big-endian');
like($js, qr/jv\.getUint32\(16, false\)/, 'the stride big-endian');
like($js, qr/stride < w \* 4/, 'it refuses a stride narrower than the width');
like($js, qr/buf\.byteLength < 32 \+ stride \* h/, 'and a short frame');
like($js, qr/putImageData\(image, 0, 0\)/, 'it paints the frame directly');
like($js, qr/0x4D564944/, 'the MVID path is unchanged');

my ($frame_fn) = $js =~ /(function musicVideoReceiverFrame\(buf\) \{.*?\n\})/s;
ok(defined $frame_fn, 'the frame reader is one function');
my ($jvid_branch) = $frame_fn =~ /(if \(magic\[0\].*?\n\t\})/s;
ok(defined $jvid_branch, 'the JVID branch is present');
unlike($jvid_branch, qr/r\.queue\.push/,
	'JVID frames are not put into the lip-sync queue');
like($jvid_branch, qr/musicVideoReceiverWait\(''\)/, 'and the wait label is cleared');
like($frame_fn, qr/r\.queue\.push\(item\)/, 'the MVID path still queues for drawing');

# --- the help topic and the docs -------------------------------------------
require "$root/perl/help.pl";
my $topic = $help::topic{'studio'};
ok(ref $topic eq 'HASH', 'the studio help topic exists');
my $body = join("\n", @{ $topic->{'body'} || [] });
like($body, qr/Broadcast also reaches the machines enabled in Music's remote video targets/,
	'the help says Broadcast reaches the enabled remote video targets');
like($body, qr/they show the engine program/, 'and that they show the engine program');

my $docs = slurp("$root/docs/video-engine.md");
like($docs, qr/signed `remote_machines` rail/, 'the docs name the signed rail');
like($docs, qr/either\s+`JVID` or `MVID`/, 'and both program framings');
like($docs, qr/no manager\s+decode or re-encode/, 'and that the manager does not decode');
like($docs, qr/no new public port/, 'with no new public port');
like($docs, qr/Raw RGBA is larger\s+than Motion JPEG/, 'and names the bandwidth tradeoff');
unlike($docs, qr/signed-WSS live stream to\s+a remote machine is still a later phase/,
	'the old still-future note is gone');

done_testing();
