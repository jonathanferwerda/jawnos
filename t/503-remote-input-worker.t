# tests-for: perl/Websocket.pl lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Core2_worker_boot.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm
# covers:    The remote input control socket is held by the websocket worker.
#            A request worker's dial callback never ran, so the fast path never
#            became ready and every batch paid the signed HTTP route. A batch is
#            now forwarded to the worker as a control frame (never to a page),
#            queued while the dial runs, and flushed in order when hello
#            arrives. A refused or silent dial sends the queue over the signed
#            route instead and tells the tab socket => 0.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use Time::HiRes ();

require JawnOS::Manager::Part28;

# The worker answers the tab through Websocket::send. Record the frames and let
# each case decide whether a listener took the forward.
{
	package Websocket;
	our @sent;
	our $accepted = 1;
	sub send {
		my ($app, $msg) = @_;
		push @sent, [ $app, $msg ];
		return $accepted;
	}
}

{
	package FakeUA;
	sub new { bless { insecure => 0, websockets => [], posts => [] }, shift }
	sub insecure { $_[0]->{'insecure'} = $_[1] if @_ > 1; $_[0] }
	sub cookie_jar { $_[0]->{'jar'} ||= {} }
	sub connect_timeout { $_[0] }
	sub inactivity_timeout { $_[0] }
	sub request_timeout { $_[0] }
	sub on { my ($self, $event, $cb) = @_; $self->{'start'} = $cb if $event eq 'start'; $self }
	sub websocket {
		my ($self, $url, $cb) = @_;
		push @{$self->{'websockets'}}, $url;
		$self->{'callback'} = $cb;
		return $self;
	}
	sub post {
		my ($self, @args) = @_;
		push @{$self->{'posts'}}, [ @args ];
		return 1;
	}

	package FakeSocket;
	sub new { bless { frames => [], handlers => {} }, shift }
	sub on { my ($self, $event, $cb) = @_; $self->{'handlers'}->{$event} = $cb; $self }
	sub send { push @{$_[0]->{'frames'}}, $_[1]; return 1 }
	sub finish { $_[0]->{'finished'} = 1 }
	sub fire {
		my ($self, $event, @args) = @_;
		my $cb = $self->{'handlers'}->{$event};
		$cb->($self, @args) if $cb;
		return 1;
	}

	package FakeRes;
	sub new { my ($class, %args) = @_; bless { %args }, $class }
	sub is_websocket { $_[0]->{'websocket'} ? 1 : 0 }
	sub websocket { $_[0]->{'websocket'} }
	sub code { $_[0]->{'code'} // 101 }
	sub is_success { $_[0]->{'success'} ? 1 : 0 }
	sub body { $_[0]->{'body'} // '{}' }

	package FakeWSX;
	sub new { my ($class, $socket) = @_; bless { socket => $socket }, $class }
	sub is_websocket { defined $_[0]->{'socket'} ? 1 : 0 }
	sub error { $_[0]->{'error'} }
	sub res { FakeRes->new(websocket => $_[0]->{'socket'}, code => ($_[0]->{'socket'} ? 101 : 403)) }

	package FakeHTTPX;
	sub new { my ($class, $body) = @_; bless { body => $body }, $class }
	sub result { FakeRes->new(success => 1, body => $_[0]->{'body'}, code => 200) }

	package FakeLog;
	sub info { }
	sub error { }
}

sub read_source {
	my ($path) = @_;
	return read_file("$FindBin::Bin/../$path");
}

# --- the queue carries the events until hello ------------------------------
{
	local %Manager::remote_input_ws = ();
	local %Manager::remote_input_ws_failed = ();
	local @Websocket::sent = ();
	my @uas;
	my @pings;
	my @timers;
	my @removed;
	my $rm = { uuid => 'peer-1', signatorial => 'ab' x 8, ip => '10.0.0.6', manager => 'https://10.0.0.5:45545/manager', hostname => 'Peer' };
	my $socket = FakeSocket->new;
	{
		no warnings 'redefine';
		local *Mojo::UserAgent::new = sub { my $ua = FakeUA->new; push @uas, $ua; $ua };
		local *Manager::remote_useragent_maker = sub { undef };
		local $Manager::log = bless {}, 'FakeLog';
		local *subs::peer_secure_url = sub { return ('https://10.0.0.5:45551/manager', 1) };
		local *subs::peer_tls_verify = sub { return 1 };
		local *subs::signatorial_designer = sub { return 'self-sig' };
		local *Mojo::IOLoop::timer = sub { push @timers, $_[1]; return 'timer-1' };
		local *Mojo::IOLoop::recurring = sub { push @pings, $_[1]; return 'ping-1' };
		local *Mojo::IOLoop::remove = sub { push @removed, $_[1]; return 1 };

		is(Manager::remote_input_socket_for($rm, 'tab-1', encode_json([ { t => 'move_rel', dx => 5, dy => 5 } ])), 0,
			'the first batch starts the dial instead of using HTTP');
		is(scalar @uas, 1, 'the manager route is dialled first');
		like($uas[0]->{'websockets'}->[0] // '', qr{^wss://10\.0\.0\.5:45551/manager/remote_input/ws\?signatorial=self-sig$},
			'at the address sync last reached');
		is(Manager::remote_input_socket_for($rm, 'tab-1', encode_json([ { t => 'move_rel', dx => 5, dy => 5 } ])), 0,
			'a second batch while dialling is held, not dropped');

		# The first route refuses; the chain moves to the row ip at once.
		$uas[0]->{'callback'}->($uas[0], FakeWSX->new(undef));
		is(scalar @uas, 2, 'a refused route hands straight to the next address');
		like($uas[1]->{'websockets'}->[0] // '', qr{^wss://10\.0\.0\.6:45551/manager/remote_input/ws\?signatorial=self-sig$},
			'which is the row ip');
		my $connect = $uas[1]->{'callback'};
		$connect->($uas[1], FakeWSX->new($socket));
		is(scalar @{$socket->{'frames'}}, 1, 'the client asks for hello once it is listening');
		is(decode_json($socket->{'frames'}->[0])->{'t'}, 'hello', 'with the hello request');
		ok((grep { $_ == 10 } @timers), 'the dial gives up after ten seconds');
		ok((grep { $_ == 6 } @timers), 'and hello must arrive within six');
		ok((grep { $_ == 1.2 } @timers), 'the next address starts while the first is still connecting');

		$socket->fire('message', '{"t":"hello","backend":"xdotool","screen":[1920,1080],"caps":{"pointer":1}}');
		is(scalar @{$socket->{'frames'}}, 2, 'the answer releases the held batch as one more frame');
		my $frame = decode_json($socket->{'frames'}->[1]);
		is(scalar @{$frame->{'events'}}, 1, 'adjacent relative moves coalesce');
		is($frame->{'events'}->[0]->{'dx'}, 10, 'with their deltas summed');
		is($frame->{'events'}->[0]->{'dy'}, 10, 'on both axes');
		is(scalar @pings, 1, 'and the keepalive starts');
		is($pings[0], 5, 'every five seconds');
		is($removed[0], 'timer-1', 'the hello timeout is removed');

		my ($hello) = grep { ($_->[1]->{'type'} // '') eq 'remote_input_result' && $_->[1]->{'socket'} == 1 } @Websocket::sent;
		ok($hello, 'the tab hears that the socket is ready');
		is($hello->[1]->{'destination'}, 'tab-1', 'addressed to the sending tab');
		is($hello->[1]->{'backend'}, 'xdotool', 'with the peer backend');
		is($hello->[1]->{'caps'}->{'pointer'}, 1, 'and its capabilities');

		is(Manager::remote_input_socket_for($rm, 'tab-1', encode_json([ { t => 'type', s => 'hi' } ])), 1,
			'with the socket ready a batch leaves immediately');
		is(scalar @{$socket->{'frames'}}, 3, 'as its own frame');
		is(decode_json($socket->{'frames'}->[2])->{'events'}->[0]->{'s'}, 'hi', 'with the typed text');

		$socket->fire('message', '{"t":"clipboard","text":"hello"}');
		my ($clip) = reverse grep { $_->[1]->{'clipboard'} } @Websocket::sent;
		ok($clip, 'a clipboard answer reaches the tab');
		is($clip->[1]->{'destination'}, 'tab-1', 'through the tab that sent the batch');
	}
}

# --- a refused dial falls back to the signed route -------------------------
{
	local %Manager::remote_input_ws = ();
	local %Manager::remote_input_ws_failed = ();
	local @Websocket::sent = ();
	my @uas;
	my $http_ua = FakeUA->new;
	my $rm = { uuid => 'peer-2', signatorial => 'cd' x 8, manager => 'https://10.0.0.6:45545/manager', hostname => 'Peer2' };
	{
		no warnings 'redefine';
		local *Mojo::UserAgent::new = sub { my $ua = FakeUA->new; push @uas, $ua; $ua };
		local *Manager::remote_useragent_maker = sub { return { ua => $http_ua } };
		local $Manager::log = bless {}, 'FakeLog';
		local *subs::peer_secure_url = sub { return ('https://10.0.0.6:45551/manager', 1) };
		local *subs::peer_tls_verify = sub { return 1 };
		local *subs::signatorial_designer = sub { return 'self-sig' };
		local *Mojo::IOLoop::timer = sub { return 'timer-x' };
		local *Mojo::IOLoop::recurring = sub { return 'ping-x' };
		local *Mojo::IOLoop::remove = sub { return 1 };

		is(Manager::remote_input_socket_for($rm, 'tab-2', encode_json([ { t => 'wheel', dy => -1 } ])), 0,
			'the first batch dials');
		my $connect = $uas[0]->{'callback'};
		$connect->($uas[0], FakeWSX->new(undef));
		is(scalar @{$http_ua->{'posts'}}, 1, 'a refused socket sends the held batch over the signed route');
		my $form = $http_ua->{'posts'}->[0]->[2];
		is($form->{'events'}, encode_json([ { t => 'wheel', dy => -1 } ]), 'with the queued events');

		my $answer = $http_ua->{'posts'}->[0]->[3];
		$answer->($http_ua, FakeHTTPX->new('{"ok":1,"applied":1,"backend":"xdotool"}'));
		my ($result) = reverse grep { ($_->[1]->{'type'} // '') eq 'remote_input_result' } @Websocket::sent;
		ok($result, 'the tab hears the fallback result');
		is($result->[1]->{'socket'}, 0, 'and knows the socket is not carrying input');
		is($result->[1]->{'applied'}, 1, 'with what the peer applied');
	}
}

# --- the signed route falls through to the tailnet --------------------------
{
	local %Manager::remote_input_ua = ();
	local %Manager::remote_input_http_best = ();
	{
		package FakeHTTPUA;
		our @posts;
		sub new { bless {}, shift }
		sub inactivity_timeout { $_[0] }
		sub request_timeout { $_[0] }
		sub post {
			my ($self, $url) = @_;
			push @posts, $url;
			return bless { ok => ($url =~ m{^https://100\.64\.0\.9:45545/} ? 1 : 0) }, 'FakeHTTPRes';
		}
		package FakeHTTPRes;
		sub result { $_[0] }
		sub is_success { $_[0]->{'ok'} }
		sub code { $_[0]->{'ok'} ? 200 : 522 }
		sub body { '{"ok":1,"applied":1}' }
	}
	local *Manager::remote_useragent_maker = sub { return { ua => FakeHTTPUA->new } };
	local *subs::signatorial_designer = sub { return 'self-sig' };
	my $rm = { uuid => 'peer-9', hostname => 'Peer9', manager => 'https://10.0.0.9:45545', ip => '10.0.0.8', tailnet_ip => '100.64.0.9' };
	my $r = Manager::remote_input_http($rm, '[]');
	is($r->{'ok'}, 1, 'the tailnet answers after the LAN routes fail');
	is_deeply(\@FakeHTTPUA::posts, [
		'https://10.0.0.9:45545/manager/remote_input',
		'https://100.64.0.9:45545/manager/remote_input',
	], 'the manager route is tried, then the tailnet answers');
	is($Manager::remote_input_http_best{'peer-9|https://10.0.0.9:45545'}, 'https://100.64.0.9:45545',
		'and the base that answered is remembered for the next batch');
}

# --- the dial knows every route the row advertises -------------------------
{
	is_deeply([ Manager::remote_input_hosts({ ip => '10.0.0.8', tailnet_ip => '100.64.0.9', manager => 'https://10.0.0.9:45545', fqdn => '10.0.0.8' }) ],
		[ '10.0.0.9', '100.64.0.9', '10.0.0.8' ],
		'the route sync reached, the tailnet, then the row ip, deduped');
	is_deeply([ Manager::remote_input_hosts({ manager => 'https://127.0.0.1:45545', ip => '127.0.0.1' }) ],
		[], 'a loopback-only row has no dialable host');
}

# --- a young dial holds the batch; a refused peer takes the signed route ---
{
	local @Websocket::sent = ();
	my @handed;
	local *Manager::remote_input_machine = sub { return { uuid => 'peer-3', manager => 'https://10.0.0.7:45545/manager' } };
	local *Manager::remote_input_socket_for = sub { push @handed, [ @_ ]; return 0 };
	local *Manager::remote_input_http = sub { die 'a young dial holds the batch; HTTP must not send it twice' };
	my $result = Manager::remote_input_send({
		uuid => 'peer-3', browser_tab_id => 'tab-3',
		events => [ { t => 'move_rel', dx => 1, dy => 2 } ],
	});
	is($result->{'queued'}, 1, 'a batch held by a young dial is queued');
	is($result->{'socket'}, 0, 'and reported as not yet on the socket');
	is($handed[0]->[0]->{'uuid'}, 'peer-3', 'the peer is handed to the local dial');
	is($handed[0]->[1], 'tab-3', 'with the tab that sent it');
	is($handed[0]->[2], encode_json([ { t => 'move_rel', dx => 1, dy => 2 } ]), 'and the batch as JSON');
	is(scalar @Websocket::sent, 0, 'nothing is forwarded to another process');
}

# --- a peer with no socket right now uses the signed route ------------------
{
	local @Websocket::sent = ();
	local *Manager::remote_input_machine = sub { return { uuid => 'peer-4', manager => 'https://10.0.0.8:45545/manager' } };
	local *Manager::remote_input_socket_for = sub { return -1 };
	local *Manager::remote_input_http = sub { return { ok => 1, applied => 1, backend => 'dotool' } };
	my $result = Manager::remote_input_send({ uuid => 'peer-4', events => [ { t => 'key', k => 'a' } ] });
	is($result->{'socket'}, 0, 'the signed route is reported as socket 0');
	is($result->{'applied'}, 1, 'and its answer is passed through');
}

# --- the worker entry point passes the batch to the queue ------------------
{
	local %Manager::remote_input_ws = ();
	local %Manager::remote_input_ws_failed = ();
	my @got;
	my @flushed;
	{
		no warnings 'redefine';
		local *Manager::remote_input_machine = sub { return { uuid => 'peer-5', manager => 'https://10.0.0.9:45545/manager' } };
		local *Manager::remote_input_socket_for = sub { my ($rm, $tab, $events) = @_; push @got, [ $tab, $events ]; return 1 };
		local *Manager::remote_input_http_flush = sub { push @flushed, $_[0]; return 1 };
		is(Manager::remote_input_worker({ remote_uuid => 'peer-5', browser_tab_id => 'tab-5', events => '[{"t":"key","k":"b"}]' }), 1,
			'the worker accepts the forwarded batch');
		is($got[0]->[0], 'tab-5', 'the tab is carried through');
		is($got[0]->[1]->[0]->{'k'}, 'b', 'and the decoded events');
		is(scalar @flushed, 0, 'a ready socket needs no HTTP fallback');
	}
}

# --- the queue is bounded, and the newest events survive -------------------
{
	local %Manager::remote_input_ws = ();
	my $entry = $Manager::remote_input_ws{'peer-6'} = { pending => [] };
	my @events = map { { t => 'move_rel', dx => 1, dy => 0 } } 1 .. 700;
	Manager::remote_input_queue($entry, \@events);
	is(scalar @{$entry->{'pending'}}, 480, 'a long dial cannot grow the queue without bound');
	is($entry->{'pending'}->[-1]->{'dx'}, 1, 'the newest event is kept');
}

# --- the source wiring ------------------------------------------------------
{
	my $websocket = read_source('perl/Websocket.pl');
	my $boot = read_source('lib/JawnOS/Manager/Core2_worker_boot.pm');
	my $part28 = read_source('lib/JawnOS/Manager/Part28.pm');
	my $remote_route = read_source('lib/JawnOS/Controller/manager_misc11.pm');
	like($remote_route, qr/ack => 1/,
		'the target advertises an acknowledgement for each batch');
	like($part28, qr/\$kind eq 'ack'[\s\S]{0,400}?remote_input_socket_flush/,
		'an ack releases the batch that accumulated while it applied the last one');

	like($websocket, qr/sub send\(\) \{.*?remote_input_exec.*?return &subs::unix_socket_sender.*?database_grabber/s,
		'the sender returns a control frame to the websocket worker before any page delivery');
	like($boot, qr/remote_input_exec.*?Manager::remote_input_worker.*?next;/s,
		'the websocket worker claims the frame and does not push it to a page');
	like($part28, qr/sub remote_input_send.*?remote_input_socket_for.*?if \$state == 1.*?remote_input_http\(/s,
		'remote_input_send dials locally and falls back to the signed route only when the socket is down');
	like($part28, qr/'remote input socket ready for '/, 'the ready log line is kept for the live check');
	like($part28, qr/\$socket \|\|= \$tx if \$tx && eval \{ \$tx->is_websocket \}/,
		'a Mojolicious 9 websocket transaction is adopted directly');
	like($part28, qr/sub remote_input_probe_ack/, 'the sender records the probe answer');
	like($remote_route, qr/remote input probe target /, 'the target logs its own half');
}

# --- only one batch is on the wire until the peer acks ---------------------
{
	local %Manager::remote_input_ws = ();
	my $sock = FakeSocket->new;
	my $entry = $Manager::remote_input_ws{'peer-7'} = {
		ready => 1, socket => $sock, ack_capable => 1,
		pending => [ { t => 'move_rel', dx => 1, dy => 0 }, { t => 'move_rel', dx => 2, dy => 0 } ],
	};
	is(Manager::remote_input_socket_flush($entry), 1, 'the first batch leaves');
	is(scalar @{$sock->{'frames'}}, 1, 'as one frame');
	my $frame = decode_json($sock->{'frames'}->[0]);
	is(scalar @{$frame->{'events'}}, 1, 'with the pending moves coalesced');
	is($frame->{'events'}->[0]->{'dx'}, 3, 'and their deltas summed');
	Manager::remote_input_queue($entry, [ { t => 'move_rel', dx => 4, dy => 0 }, { t => 'key', k => 'a' } ]);
	is(Manager::remote_input_socket_flush($entry), 0, 'a batch waits while the first is unacked');
	is(scalar @{$sock->{'frames'}}, 1, 'so nothing else is on the wire');
	delete $entry->{'awaiting_ack'};
	is(Manager::remote_input_socket_flush($entry), 1, 'the ack releases what accumulated');
	is(scalar @{$sock->{'frames'}}, 2, 'as the next frame');
	my $next = decode_json($sock->{'frames'}->[1]);
	is(scalar @{$next->{'events'}}, 2, 'with the move and the key');
	is($next->{'events'}->[0]->{'dx'}, 4, 'the movement that arrived during the first batch');
	is($next->{'events'}->[1]->{'k'}, 'a', 'and the key kept in order');
}

# --- the target resolves the input backend once per batch ------------------
{
	require "$FindBin::Bin/../perl/remote_input.pl";
	my @resolved;
	my @injected;
	local *Manager::remote_input_geometry = sub { return [ 1920, 1080 ] };
	local *remote_input::backend = sub { push @resolved, 1; return 'dotool' };
	local *remote_input::inject_batch = sub { push @injected, [ @_ ]; return scalar(@{$_[1]}) };
	my $applied = Manager::remote_input_apply([
		{ t => 'move_rel', dx => 1, dy => 2 },
		{ t => 'key', k => 'a' },
	]);
	is($applied, 2, 'both events are applied');
	is(scalar @resolved, 1, 'the backend is resolved once for the batch, not per event');
	is(scalar @injected, 1, 'and the frame is one batch call, not one per event');
	is($injected[0]->[0], 'dotool', 'with the resolved backend named first');
	is(scalar @{$injected[0]->[1]}, 2, 'carrying both events');
	is($injected[0]->[1]->[0]->[0], 'move_rel', 'in the order they arrived');
	is($injected[0]->[1]->[1]->[0], 'key', 'including the key');
}

# --- a release flushes the frame before it ---------------------------------
{
	local *Manager::remote_input_geometry = sub { return [ 1920, 1080 ] };
	local *remote_input::backend = sub { return 'dotool' };
	my @order;
	local *remote_input::inject_batch = sub { push @order, 'batch'; return scalar(@{$_[1]}) };
	local *remote_input::inject_via = sub { push @order, $_[1]; return 1 };
	my $applied = Manager::remote_input_apply([
		{ t => 'move_rel', dx => 1, dy => 0 },
		{ t => 'release' },
	]);
	is_deeply(\@order, [ 'batch', 'release' ], 'the input is flushed before the release');
	is($applied, 2, 'and both are applied');
}

# --- local input on the target releases only the remote-held state ---------
{
	local %Manager::remote_input_held = ( key => { Shift_L => 1 }, button => { left => 1 } );
	my @batched;
	local *remote_input::inject_batch = sub { push @batched, [ @_ ]; return 1 };
	is(Manager::remote_input_release_held(), 1, 'the remote-held keys and buttons are released');
	is_deeply($batched[0]->[1], [ [ 'keyup', 'Shift_L' ], [ 'mouseup', 'left' ] ],
		'as key and button releases');
	is_deeply(\%Manager::remote_input_held, {}, 'and the held set is cleared');
}

# --- applying a remote hold tracks it for a later local interruption --------
{
	local %Manager::remote_input_held = ();
	local *Manager::remote_input_geometry = sub { return [ 1920, 1080 ] };
	local *remote_input::backend = sub { return 'dotool' };
	local *remote_input::inject_batch = sub { return scalar(@{$_[1]}) };
	Manager::remote_input_apply([
		{ t => 'key', k => 'Shift_L', d => 1 },
		{ t => 'button', b => 'left', d => 1 },
	]);
	is($Manager::remote_input_held{'key'}->{'Shift_L'}, 1, 'a remote-held key is tracked');
	is($Manager::remote_input_held{'button'}->{'left'}, 1, 'and a remote-held button');
	Manager::remote_input_apply([
		{ t => 'key', k => 'Shift_L', d => 0 },
		{ t => 'button', b => 'left', d => 0 },
	]);
	ok(!$Manager::remote_input_held{'key'}->{'Shift_L'}, 'a keyup clears the key');
	ok(!$Manager::remote_input_held{'button'}->{'left'}, 'and a mouseup clears the button');
}

# --- the sender pauses and discards the queue while local input is active ---
{
	local %Manager::remote_input_ws = ();
	local %Manager::remote_input_ws_failed = ();
	my $sock = FakeSocket->new;
	my $rm = { uuid => 'peer-local', manager => 'https://10.0.0.5:45545', ip => '10.0.0.5' };
	my $entry = $Manager::remote_input_ws{'peer-local|https://10.0.0.5:45545'} = {
		ready => 1, socket => $sock, ack_capable => 1,
		pending => [ { t => 'move_rel', dx => 9, dy => 9 } ],
		local_until => Time::HiRes::time() + 10,
	};
	is(Manager::remote_input_socket_for($rm, 'tab-local', '[{"t":"move_rel","dx":5,"dy":5}]'), 1,
		'the batch is accepted while local input is active');
	is(scalar @{$sock->{'frames'}}, 0, 'but nothing is sent');
	is(scalar @{$entry->{'pending'}}, 0, 'and the old motion is discarded');
}
{
	my $entry = { pending => [ { t => 'move_rel', dx => 1, dy => 1 } ] };
	is(Manager::remote_input_socket_local($entry, { local => 1 }), 1, 'a local ack pauses the sender');
	ok($entry->{'local_until'} > Time::HiRes::time(), 'for a moment');
	is_deeply($entry->{'pending'}, [], 'and discards the queued motion');
	is(Manager::remote_input_socket_local($entry, { ack => 1 }), 0, 'an ordinary ack does not pause');
}

# --- an old peer keeps the fire-and-forget path ----------------------------
{
	my $sock = FakeSocket->new;
	my @events = map { ( { t => 'move_rel', dx => 1, dy => 0 }, { t => 'key', k => 'a' } ) } 1 .. 70;
	my $entry = { ready => 1, socket => $sock, ack_capable => 0, pending => \@events };
	is(Manager::remote_input_socket_flush($entry), 1, 'a peer with no ack still gets everything');
	is(scalar @{$sock->{'frames'}}, 2, 'in frames the peer accepts');
}

# --- the probe stamps the target and reports the hop -----------------------
{
	local @Websocket::sent = ();
	local $Manager::log = bless {}, 'FakeLog';
	my $t0 = Time::HiRes::time() * 1000 - 20;
	my $entry = {
		uuid => 'peer-probe', browser_tab_id => 'tab-probe',
		probe_sent => { 9 => Time::HiRes::time() * 1000 - 10 },
	};
	my $probe = Manager::remote_input_probe_start([
		{ t => 'trace', id => 9, t0 => $t0, n => 1, dx => 30, rdx => 20 },
		{ t => 'move_rel', dx => 30, dy => 0 },
	]);
	ok($probe && $probe->{'recv'}, 'the target stamps the batch before applying');
	my $done = Manager::remote_input_probe_finish($probe);
	ok($done && $done->{'done'} >= $done->{'recv'}, 'and after it');
	ok(Manager::remote_input_probe_ack($entry, $done), 'the sender records the answer');
	my ($note) = grep { ($_->[1]->{'type'} // '') eq 'remote_input_result' && $_->[1]->{'probe'} } @Websocket::sent;
	ok($note, 'and hands the sample to the tab');
	is($note->[1]->{'probe'}->{'id'}, 9, 'with the trace id');
	ok($note->[1]->{'probe'}->{'e2e'} >= 0, 'and the end-to-end duration');
	ok($note->[1]->{'probe'}->{'apply'} >= 0, 'and the target apply duration');
}

# --- the dial keeps its user agent alive -----------------------------------
{
	local %Manager::remote_input_ws = ();
	local %Manager::remote_input_ws_failed = ();
	local $Manager::log = bless {}, 'FakeLog';
	my @uas;
	my $rm = { uuid => 'peer-ua', manager => 'https://10.0.0.5:45545/manager', ip => '10.0.0.5' };
	{
		no warnings 'redefine';
		local *Mojo::UserAgent::new = sub { my $ua = FakeUA->new; push @uas, $ua; $ua };
		local *subs::peer_secure_url = sub { return ('https://10.0.0.5:45551/manager', 1) };
		local *subs::peer_tls_verify = sub { return 1 };
		local *subs::signatorial_designer = sub { return 'self-sig' };
		local *subs::peer_port_for = sub { return 45551 };
		local *Mojo::IOLoop::timer = sub { return 'timer-ua' };
		local *Mojo::IOLoop::recurring = sub { return 'ping-ua' };
		local *Mojo::IOLoop::remove = sub { return 1 };
		my $entry = $Manager::remote_input_ws{'peer-ua'} = { uuid => 'peer-ua', pending => [] };
		is(Manager::remote_input_socket_dial($rm, 'peer-ua', $entry), 1, 'the dial starts');
		ok($entry->{'dial_uas'}, 'the dial holds its user agent');
		is($entry->{'dial_uas'}->{'10.0.0.5'}, $uas[0], 'under the address it is dialling');
	}
}

done_testing();
