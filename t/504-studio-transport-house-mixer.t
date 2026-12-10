# tests-for: lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Audio/Engine.pm
# covers:    the transport route borrowing the house mixer (suspend before a
#            start, restore on a refused start, on stop, and on an idle status
#            poll; a start acked `starting` is polled to playing or to its
#            stopped error before the route answers), the live-kit open
#            forwarding the master rack and output
#            cords, the bounded busy retry in the engine client, and a take
#            plan's bypassed insert object.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use IO::Socket::UNIX;
use Mojo::JSON qw(decode_json encode_json);
use JSON::PP ();
use POSIX qw(_exit);
use Time::HiRes qw(time);
use Cwd qw(abs_path getcwd);

# FindBin, not the shared harness: the pre-push guard compiles this file in a
# scratch directory, so nothing may be resolved relative to t/ alone.
my $root = abs_path("$FindBin::Bin/..");
require JawnOS::Audio::Engine;

# --- a mock engine ------------------------------------------------------------
# One line in, one line out. The fixture logs every request before it replies,
# so what went over the socket is provable after a wrapper returns. `busy` says
# the one-client refusal every time, which lets the retry loop be counted.
my @server_pids;
END { kill 'KILL', grep { defined } @server_pids }

sub start_mock {
	my (%opt) = @_;
	my $dir  = tempdir(CLEANUP => 1);
	my $path = "$dir/audio.sock";
	my $log  = "$dir/commands.log";
	open(my $touch, '>', $log) or die "touch $log: $!";
	close $touch;

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		my $listener = IO::Socket::UNIX->new(
			Type => SOCK_STREAM, Local => $path, Listen => 16,
		) or _exit(1);
		while (1) {
			my $client = $listener->accept or next;
			my $line = <$client>;
			unless (defined $line) { close $client; next }
			chomp $line;
			open(my $fh, '>>', $log) or _exit(1);
			print {$fh} $line . "\n";
			close $fh;
			if ($opt{'busy'}) {
				print {$client} '{"ok":false,"error":"a client is already connected"}' . "\n";
			}
			else {
				print {$client} '{"ok":true}' . "\n";
			}
			close $client;
		}
		close $listener;
		_exit(0);
	}

	push @server_pids, $pid;
	my $deadline = time + 3;
	until (-S $path) {
		last if time > $deadline;
		select undef, undef, undef, 0.01;
	}
	die "mock engine did not listen on $path\n" unless -S $path;
	return ($path, $log, $pid);
}

sub logged_requests {
	my ($log) = @_;
	my $text = -e $log ? read_file($log) : '';
	return map { eval { decode_json($_) } } grep { length } split /\n/, $text;
}

sub stop_mock {
	my ($pid) = @_;
	kill 'KILL', $pid;
	waitpid($pid, 0);
	for my $i (0 .. $#server_pids) {
		$server_pids[$i] = undef if $server_pids[$i] == $pid;
	}
	return;
}

# --- a sandbox database for the routes ---------------------------------------
# The take and transport routes touch the app's settings table, so the test
# needs the app's own tree. This is the t/336 shape: a throwaway directory with
# the source symlinked and its own config, kept here so the file still compiles
# with only FindBin and core modules.
sub sandbox_database {
	my $dir = tempdir(CLEANUP => 1);
	symlink("$root/perl", "$dir/perl") or die "symlink perl: $!";
	symlink("$root/lib",  "$dir/lib")  or die "symlink lib: $!";
	make_path("$dir/database", "$dir/.president");
	for my $seed (qw(initial.enc schema.sql)) {
		next unless -e "$root/database/$seed";
		symlink("$root/database/$seed", "$dir/database/$seed")
			or die "symlink database/$seed: $!";
	}
	open(my $fh, '>', "$dir/config.json") or die "config.json: $!";
	print {$fh} JSON::PP->new->canonical->encode({
		device       => 'computer',
		language     => 'en',
		environment  => 'test',
		logfile      => "$dir/manager.log",
		port         => '3000',
		working_port => '3001',
		ws_port      => '3001',
	});
	close $fh;

	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	require './perl/subroutines.pl';
	chdir $cwd or die "chdir $cwd: $!";
	{
		no warnings 'once';
		$subs::install_dir = $dir;
	}
	return $dir;
}

my $sandbox = sandbox_database();
require "$root/lib/JawnOS/Controller/manager_misc9.pm";

ok(Manager->can('action_44033'), 'the controller defines the transport route');
ok(Manager->can('action_44036'), 'and the drums route');

package FakeStudioController;
sub new   { return bless { params => $_[1] }, $_[0] }
sub param { return $_[0]->{'params'}{$_[1]} }
sub render {
	my ($self, @args) = @_;
	while (@args) {
		my $name  = shift @args;
		my $value = shift @args;
		$self->{$name} = $value;
	}
	return;
}
package main;

sub run_transport {
	my (%params) = @_;
	my $fake = FakeStudioController->new({ %params });
	Manager::action_44033($fake);
	$fake->{'status'} = 200 unless defined $fake->{'status'};
	return $fake;
}

sub run_drums {
	my (%params) = @_;
	my $fake = FakeStudioController->new({ %params });
	Manager::action_44036($fake);
	$fake->{'status'} = 200 unless defined $fake->{'status'};
	return $fake;
}

# --- a transport start puts the house mixer down ------------------------------
# Play borrows the engine's one output exactly as a take does. The managed
# house patch is suspended before the start, and a refused start puts it back
# at once because nothing is playing.
{
	my @order;
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		push @order, "transport:$action";
		return { ok => 1, transport => { state => 'stopped' } } if $action eq 'status';
		return { ok => 0, error => 'the output is busy' };
	};
	local *JawnOS::Audio::Engine::audio_engine_listen_stop = sub {
		push @order, 'listen_stop';
		return { ok => 1 };
	};
	local *subs::audio_take_patch_suspend = sub {
		push @order, 'suspend';
		return { ok => 1, suspended => 1 };
	};
	local *subs::audio_take_patch_restore = sub {
		my ($opts) = @_;
		push @order, 'restore:' . (ref $opts eq 'HASH' && $opts->{'only_if_idle'} ? 'idle' : 'now');
		return { ok => 1, restored => 1 };
	};

	my $fake = run_transport(action => 'start', bpm => '120');
	is($fake->{'status'}, 200, 'a refused transport start is still the relayed 200');
	is($fake->{'json'}{'ok'}, 0, 'with the engine refusal unchanged');
	is_deeply(
		\@order,
		[ 'transport:status', 'listen_stop', 'suspend', 'transport:start', 'restore:now' ],
		'a standalone Listen is stopped and the house mixer suspended before the start, and restored when it is refused',
	);
}

# A start that plays keeps the patch down: the restore is owed until stop.
{
	my @order;
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		push @order, "transport:$action";
		return { ok => 1, transport => { state => 'stopped' } } if $action eq 'status';
		return { ok => 1, transport => { state => 'playing' } };
	};
	local *JawnOS::Audio::Engine::audio_engine_listen_stop = sub {
		push @order, 'listen_stop';
		return { ok => 1 };
	};
	local *subs::audio_take_patch_suspend = sub {
		push @order, 'suspend';
		return { ok => 1, suspended => 1 };
	};
	local *subs::audio_take_patch_restore = sub {
		push @order, 'restore';
		return { ok => 1 };
	};

	my $fake = run_transport(action => 'start');
	is($fake->{'json'}{'ok'}, 1, 'a playing start is relayed');
	is_deeply(\@order, [ 'transport:status', 'listen_stop', 'suspend', 'transport:start' ],
		'a start that plays leaves the plan suspended for the stop to restore');
}

# A start that builds on the engine worker acks `starting`; the route polls
# it to `playing` before answering, so the page receives the one fragment
# it always saw, and the mixer stays down throughout.
{
	my @order;
	my $status_calls = 0;
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		push @order, "transport:$action";
		if ($action eq 'status') {
			$status_calls++;
			return { ok => 1, transport => { state => 'stopped' } } if $status_calls == 1;
			return { ok => 1, transport => { state => 'starting' } } if $status_calls == 2;
			return { ok => 1, transport => { state => 'playing', position => 0 } };
		}
		return { ok => 1, transport => { state => 'starting', clips => 1 } };
	};
	local *JawnOS::Audio::Engine::audio_engine_listen_stop = sub {
		push @order, 'listen_stop';
		return { ok => 1 };
	};
	local *subs::audio_take_patch_suspend = sub {
		push @order, 'suspend';
		return { ok => 1, suspended => 1 };
	};
	local *subs::audio_take_patch_restore = sub {
		push @order, 'restore';
		return { ok => 1, restored => 1 };
	};

	my $fake = run_transport(action => 'start', bpm => '120');
	is($fake->{'json'}{'transport'}{'state'}, 'playing',
		'a building start answers with the playing fragment, as before');
	is_deeply(
		\@order,
		[ 'transport:status', 'listen_stop', 'suspend', 'transport:start', 'transport:status', 'transport:status' ],
		'the route polls the building transport to playing and never restores the mixer',
	);
}

# A build that fails settles stopped with the refusal; the route relays
# that refusal in the plain error shape and puts the house mixer back.
{
	my @order;
	my $status_calls = 0;
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		push @order, "transport:$action";
		if ($action eq 'status') {
			$status_calls++;
			return { ok => 1, transport => { state => 'stopped' } } if $status_calls == 1;
			return { ok => 1, transport => { state => 'stopped', error => 'cannot read /gone.wav: no such file' } };
		}
		return { ok => 1, transport => { state => 'starting', clips => 1 } };
	};
	local *JawnOS::Audio::Engine::audio_engine_listen_stop = sub {
		push @order, 'listen_stop';
		return { ok => 1 };
	};
	local *subs::audio_take_patch_suspend = sub {
		push @order, 'suspend';
		return { ok => 1, suspended => 1 };
	};
	local *subs::audio_take_patch_restore = sub {
		push @order, 'restore';
		return { ok => 1, restored => 1 };
	};

	my $fake = run_transport(action => 'start', bpm => '120');
	is($fake->{'json'}{'ok'}, 0, 'a failed build is the route refusal');
	is($fake->{'json'}{'error'}, 'cannot read /gone.wav: no such file',
		'with the worker refusal text unchanged');
	is_deeply(
		\@order,
		[ 'transport:status', 'listen_stop', 'suspend', 'transport:start', 'transport:status', 'restore' ],
		'and the suspended mixer is restored at once',
	);
}

# A retune and a seek never touch the mixer.
{
	my @order;
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		push @order, "transport:$action";
		return { ok => 1, transport => { state => 'playing' } };
	};
	local *JawnOS::Audio::Engine::audio_engine_listen_stop = sub {
		push @order, 'listen_stop';
		return { ok => 1 };
	};
	local *subs::audio_take_patch_suspend = sub { push @order, 'suspend'; return { ok => 1, suspended => 1 } };
	local *subs::audio_take_patch_restore = sub { push @order, 'restore'; return { ok => 1 } };

	my $retune = run_transport(action => 'start', bpm => '90');
	is($retune->{'status'}, 200, 'a retune is 200');
	is_deeply(\@order, [ 'transport:status', 'transport:start' ],
		'a retune of a playing transport never suspends the house mixer');

	@order = ();
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		push @order, "transport:$action";
		return { ok => 1 };
	};
	my $seek = run_transport(action => 'seek', position => '12');
	is($seek->{'status'}, 200, 'a seek is 200');
	is_deeply(\@order, ['transport:seek'], 'a seek never touches the house mixer');

	@order = ();
	my $update = run_transport(action => 'update', master_values_json => '[]');
	is($update->{'status'}, 200, 'an update is 200');
	is_deeply(\@order, ['transport:update'], 'an update never touches the house mixer');
}

# --- stop re-arms the plan only while no take records ------------------------
{
	my ($seen, $count);
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		my ($action) = @_;
		return { ok => 1, transport => { state => 'stopped' } };
	};
	local *subs::audio_take_patch_restore = sub {
		my ($opts) = @_;
		$seen = $opts;
		$count++;
		return { ok => 1, restored => 1 };
	};

	my $fake = run_transport(action => 'stop');
	is($fake->{'status'}, 200, 'a transport stop is 200');
	is($count, 1, 'stop asks for the house plan back');
	ok($seen->{'only_if_idle'}, 'but only while no take records');
	ok(!exists $seen->{'status'},
		'a transport answer is not a status shape, so the restore dials for itself');

	# An engine that answers stop in the status shape hands its `state` over,
	# so a take that still records keeps the plan owed.
	$seen = undef;
	$count = 0;
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		return { ok => 1, state => 'recording' };
	};
	run_transport(action => 'stop');
	is($seen->{'status'}{'state'}, 'recording',
		'a status-shaped stop answer is handed to the restore');
	ok($seen->{'only_if_idle'}, 'and stays an idle-only restore');
}

# --- a status poll restores only a take-less idle engine --------------------
{
	my (@dialled, @restores);
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		push @dialled, "transport:$_[0]";
		return { ok => 1, transport => { state => 'stopped' } };
	};
	local *JawnOS::Audio::Engine::audio_engine_status = sub {
		push @dialled, 'status';
		return { ok => 1, state => 'idle' };
	};
	local *subs::audio_take_patch_restore = sub {
		push @restores, $_[0];
		return { ok => 1, restored => 1 };
	};

	my $fake = run_transport(action => 'status');
	is($fake->{'status'}, 200, 'a status poll is 200');
	is_deeply(\@dialled, [ 'transport:status', 'status' ],
		'a stopped poll dials the transport and then the engine once each');
	is(scalar @restores, 1, 'and asks for the house plan back');
	is_deeply($restores[0], { only_if_idle => 1, status => { ok => 1, state => 'idle' } },
		'the fetched engine status is reused by the restore, not dialled again');

	@dialled = ();
	@restores = ();
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		push @dialled, "transport:$_[0]";
		return { ok => 1, transport => { state => 'playing' } };
	};
	run_transport(action => 'status');
	is_deeply(\@dialled, ['transport:status'], 'a playing poll dials only the transport');
	is(scalar @restores, 0, 'and owes the house nothing');

	@dialled = ();
	@restores = ();
	local *JawnOS::Audio::Engine::audio_engine_transport = sub {
		push @dialled, "transport:$_[0]";
		return { ok => 1, transport => { state => 'stopped' } };
	};
	local *JawnOS::Audio::Engine::audio_engine_status = sub {
		push @dialled, 'status';
		return { ok => 1, state => 'recording' };
	};
	run_transport(action => 'status');
	is(scalar @restores, 0, 'a take that still records keeps the plan owed');
}

# --- a live-kit open carries the rack and the cords --------------------------
{
	my @calls;
	local *JawnOS::Audio::Engine::audio_engine_drums_open = sub {
		push @calls, $_[0];
		return { ok => 1, state => 'open' };
	};

	my $fake = run_drums(
		action => 'open',
		drums_json => '{"length":16,"kit":"studio"}',
		master_json => '["master_comp","master_limiter"]',
		master_values_json => '[{"name":"master_comp","control":"thresh","value":-18}]',
		sends_json => '[{"from":1,"to":2}]',
	);
	is($fake->{'status'}, 200, 'an open with a rack is 200');
	is(ref $calls[0]{'drums'}, 'HASH', 'the kit still travels');
	is_deeply($calls[0]{'master'}, [qw(master_comp master_limiter)],
		'the enabled master inserts are forwarded');
	is_deeply($calls[0]{'master_values'}, [{ name => 'master_comp.thresh', value => -18 }],
		'the rack knobs are forwarded in the contract shape');
	is_deeply($calls[0]{'sends'}, [{ from => 1, to => 2 }],
		'the output cords are forwarded');

	@calls = ();
	my $plain = run_drums(action => 'open', drums_json => '{"length":8}');
	is($plain->{'status'}, 200, 'a plain open is 200');
	ok(!exists $calls[0]{'master'} && !exists $calls[0]{'master_values'}
		&& !exists $calls[0]{'sends'}, 'a plain open sends no rack or cords');

	@calls = ();
	my $bad_rack = run_drums(action => 'open', drums_json => '{"length":8}',
		master_json => '["wobble"]');
	is($bad_rack->{'status'}, 400, 'an unknown master insert is a 400');
	like($bad_rack->{'json'}{'error'}, qr/no such master insert: wobble/,
		'and names the insert');
	is(scalar @calls, 0, 'a bad rack never reaches the engine');

	my $bad_values = run_drums(action => 'open', drums_json => '{"length":8}',
		master_values_json => '[{"name":"master_comp","control":"thresh","value":"loud"}]');
	is($bad_values->{'status'}, 400, 'a malformed rack knob is a 400');
	like($bad_values->{'json'}{'error'}, qr/finite number/, 'and names the rule');
	is(scalar @calls, 0, 'a bad knob never reaches the engine');

	my $bad_sends = run_drums(action => 'open', drums_json => '{"length":8}',
		sends_json => '[{"from":1,"to":1}]');
	is($bad_sends->{'status'}, 400, 'a self-sending cord is a 400');
	like($bad_sends->{'json'}{'error'}, qr/itself/, 'and says why');
	is(scalar @calls, 0, 'a bad cord never reaches the engine');
}

# --- the engine client speaks the open with the rack and cords ---------------
{
	my ($path, $log, $pid) = start_mock();
	local $ENV{JAWNOS_AUDIO_SOCKET} = $path;

	my $answer = JawnOS::Audio::Engine::audio_engine_drums_open({
		drums => { length => 16 },
		master => ['master_comp'],
		master_values => [{ name => 'master_comp.thresh', value => -18 }],
		sends => [{ from => 1, to => 2 }],
	});
	ok($answer->{'ok'}, 'the open is answered');
	my $seen = (logged_requests($log))[-1];
	is($seen->{'cmd'}, 'drums', 'the request is a drums command');
	is($seen->{'action'}, 'open', 'with the open action');
	is_deeply($seen->{'master'}, ['master_comp'], 'the rack reaches the socket');
	is_deeply($seen->{'master_values'}, [{ name => 'master_comp.thresh', value => -18 }],
		'the knobs reach the socket');
	is_deeply($seen->{'sends'}, [{ from => 1, to => 2 }], 'the cords reach the socket');
	stop_mock($pid);
}

# --- the busy retry is bounded ----------------------------------------------
{
	my ($path, $log, $pid) = start_mock(busy => 1);
	local $ENV{JAWNOS_AUDIO_SOCKET} = $path;

	my $started = time;
	my $reply = JawnOS::Audio::Engine::audio_engine_command({ cmd => 'status' });
	my $elapsed = time - $started;

	ok(!$reply->{'ok'}, 'a busy engine is still reported busy after the bounded wait');
	like($reply->{'error'}, qr/already connected/, 'with the same refusal');
	my @requests = logged_requests($log);
	is(scalar @requests, 20, 'the busy reply is retried twenty times in total');
	cmp_ok($elapsed, '>=', 0.5, 'the retries are spaced out, not immediate');
	cmp_ok($elapsed, '<', 2.0, 'and the total wait is bounded around a second');
	stop_mock($pid);
}

{
	my $engine_src = read_file("$root/lib/JawnOS/Audio/Engine.pm");
	like($engine_src, qr/for my \$attempt \(1 \.\. 20\)/,
		'the busy retry loop is pinned at twenty attempts');
	like($engine_src, qr/select undef, undef, undef, 0\.05;/,
		'and each retry waits about 50 ms');
}

# --- a take plan keeps a bypassed insert object -----------------------------
{
	my ($error, $plan) = Manager::studio_take_json_plan(
		'[{"input":0,"inserts":["reverb",{"name":"delay","bypass":true}]}]'
	);
	is($error, undef, 'a plain name and a bypassed object are both accepted');
	is($plan->[0]{'inserts'}[0], 'reverb', 'the string form is unchanged');
	ok(!ref $plan->[0]{'inserts'}[0], 'and is still a bare name');
	is_deeply($plan->[0]{'inserts'}[1], { name => 'delay', bypass => 1 },
		'the object form keeps its name and its bypass');

	my ($numeric_error, $numeric) = Manager::studio_take_json_plan(
		'[{"input":0,"inserts":[{"name":"reverb","bypass":0}]}]'
	);
	is($numeric_error, undef, 'a numeric 0 bypass is accepted');
	is_deeply($numeric->[0]{'inserts'}[0], { name => 'reverb', bypass => 0 },
		'and reaches the plan as 0');

	my ($bare_error, $bare) = Manager::studio_take_json_plan(
		'[{"input":0,"inserts":[{"name":"reverb"}]}]'
	);
	is($bare_error, undef, 'an object with no bypass is accepted');
	is_deeply($bare->[0]{'inserts'}[0], { name => 'reverb' },
		'and carries only the contract name');

	my ($unknown) = Manager::studio_take_json_plan(
		'[{"input":0,"inserts":[{"name":"wobble","bypass":true}]}]'
	);
	like($unknown, qr/no such insert: wobble/, 'an unknown object insert is still refused by name');

	my ($bad_bypass) = Manager::studio_take_json_plan(
		'[{"input":0,"inserts":[{"name":"reverb","bypass":"yes"}]}]'
	);
	like($bad_bypass, qr/bypass must be/, 'a non-boolean bypass is refused');

	my ($bad_shape) = Manager::studio_take_json_plan(
		'[{"input":0,"inserts":[["reverb"]]}]'
	);
	like($bad_shape, qr/insert names or insert objects/, 'an array insert is refused');
}

done_testing();
