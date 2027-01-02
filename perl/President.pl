#!/usr/bin/perl

use strict;
use warnings;
$| = 1; # Enable command autoflush

use FindBin qw($Bin);

# Change directory to the tree the script lives in (it lives in perl/)
chdir("$Bin/..") or die "Cannot change directory to $Bin/..: $!";
package President;

# The tree's lib/ must be on @INC before any `use` below can name a module that
# a package installs in lib/ instead of the system (Minion, Mojo::SQLite, a
# vendored dist). This used to sit after `use Minion`, which only worked because
# a checkout's local::lib or the distro had Minion already.
BEGIN {
	require File::Basename;
	require Cwd;
	my $dir = Cwd::abs_path(File::Basename::dirname(__FILE__));
	unshift @INC, "$dir/../lib" if $dir && -d "$dir/../lib";
}

# A service unit, a GUI launch or an SSH-launched editor never sources the
# shell, so the dev toolchain (cargo, java, the Android SDK/NDK, node, go,
# cmake, ninja, ~/.local/bin and ~/perl5) is not on PATH. Seed it before the
# modules and workers load so every agent shell the tree spawns inherits it.
BEGIN {
	require JawnOS::Platform::Toolchain;
	JawnOS::Platform::Toolchain::augment_env(\%ENV);
}

print $0 ."\n";
print Cwd::getcwd() . "\n";
my $self = $$;
print "I am $self\n";
use Mojolicious::Lite;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojo::Server::Morbo;
use Mojo::Server::Prefork;
use Mojo::Server::Hypnotoad;
use Data::Dumper;
use File::Slurp;
use Mojo::Util qw/md5_sum /;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
my $encoder = Sereal::Encoder->new({ compress => SRL_ZSTD, compress_level => 3 });
my $decoder = Sereal::Decoder->new();
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Reactor::Poll;
use Clone qw(clone);
use Minion;
use POSIX ();
use IO::Socket::INET ();
require JawnOS::Platform;
use JawnOS::Transport ();
use JawnOS::Log;
use JawnOS::Platform::Ports ();

no warnings 'uninitialized'; 
# the gb globals below live in gb.pl and are written or read from every
# corner of the house; a file that touches one only once is not a typo
no warnings 'once';
my $working_dir = $0;
my $present_dir = Cwd::getcwd();

my $dump_dir = &home('~/.president');
$gb::dump_dir = $dump_dir;
#`rm -R $dump_dir/*` if -e $dump_dir;
`mkdir $dump_dir` unless -e $dump_dir;
my $server_dir = JawnOS::Platform::Paths::server_dir();
unless (-d $server_dir) {
	require File::Path;
	eval { File::Path::make_path($server_dir) };
}
my $duty_file = &home('~/.president/on_duty');
write_file($duty_file, 0);
my $status_file = &home('~/.president/status');
write_file($status_file, '') unless -e $status_file;
my $pid_file = &home('~/.president/pid');
write_file($pid_file, $$);

# The master can be SIGKILLed, and then nothing asks the tree to stop. Leave
# with it: see the note in perl/parent_guard.pl. Started here, before the heavy
# requires, so the watchdog is a small copy of this process.
require './perl/parent_guard.pl';
&parent_guard::start(tree => $$, master => JawnOS::Platform::parent_pid());
my $config_file = read_file(JawnOS::Platform::Paths::config_path());
my $config = decode_json $config_file;
our $logfile = &home($config->{'logfile'});
if (-e $logfile) {
#	`shred -u $logfile`;
}
write_file($logfile, '') if not -e $logfile;
our $log = JawnOS::Log->new(path => $logfile);

# The tree's stop channel. Windows cannot signal a child cleanly (the runner's
# stop is TerminateProcess), so the master asks here and the ask becomes the
# same clean exit SIGINT performs. Served from this point, before the heavy
# requires, so a boot that stalls can still be stopped politely.
require './perl/control.pl';

sub tree_stop {
	my ($why) = @_;
	$why = 'asked over the tree control socket' unless defined $why && length $why;
	print "President stopping ($why); cleaning up...\n";
	$log->info("President stopping: $why") if $log;
	# Put back the power daemons this tree stopped before it goes away. A
	# restart or a clean quit must not leave the machine without a manager.
	eval {
		require "$FindBin::Bin/../lib/JawnOS/Domain/Power.pm";
		&subs::power_release_takeover();
	};
	my $power_error = $@;
	$log->warn('power: the takeover could not be restored on stop: ' . ($power_error =~ s/\s+/ /gr)) if $power_error;
	# The same for the network managers this tree stopped.
	eval {
		require "$FindBin::Bin/../lib/JawnOS/Domain/Network2.pm";
		&subs::network_release_takeover() if @{ &subs::network_takeover_state() };
	};
	my $network_error = $@;
	$log->warn('network: the takeover could not be restored on stop: ' . ($network_error =~ s/\s+/ /gr)) if $network_error;
	exit 0;
}

sub serve_tree_stop {
	my $args = JawnOS::Transport::server_args('tree') or return;
	# A tree that was killed leaves its socket behind; Mojo will not bind over it.
	unlink $args->{'path'} if $args->{'path'} && -e $args->{'path'};
	Mojo::IOLoop->server($args => sub {
		my ($loop, $stream, $id) = @_;
		$stream->handle->autoflush(1);
		my $buf = '';
		$stream->on(read => sub {
			my ($stream, $bytes) = @_;
			$buf .= $bytes;
			while ($buf =~ s/^([^\n]*)\n//) {
				my $out = &control::tree_handle($1, {
					pid => $$,
					version => ($config->{'version'} // ''),
					transport => JawnOS::Transport::tcp() ? 'tcp' : 'unix',
				});
				if (($out->{'action'} || '') eq 'stop') {
					$stream->write(encode_json({ ok => 1, cmd => 'stop' }) . "\n");
					Mojo::IOLoop->next_tick(sub { &tree_stop($out->{'reason'}) });
				}
				elsif (my $reply = $out->{'reply'}) {
					$stream->write(encode_json($reply) . "\n");
				}
			}
		});
	});
}

&serve_tree_stop();
if ($working_dir ne $present_dir) {
	# this file lives in perl/, so the tree is one level above the script.
	# FindBin exported $Bin into main, but this code runs in package President.
	my $new_dir = "$FindBin::Bin/..";
	print 'chdir to ' . $new_dir . "\n";
	chdir $new_dir;
	print Cwd::getcwd() . "\n";

}
#`espeak "president has begun"`;


my $environment = shift;

my $cache_dir = &home('~/') . '.president';
`mkdir -p $cache_dir` unless -e $cache_dir;

require './perl/gb.pl';
require './perl/AddressDirectory.pl';
# The Crew: this machine's abilities and the house's job placement. It calls
# &subs::... at run time and needs nothing loaded before it.
require './perl/crew.pl';
# The blocking jobs live here so a box without fork can start each by name in
# its own process; President passes the same sub to subprocessor as before.
require './perl/jobs.pl';
# The utility scheduler's bodies, loaded here so the forked child has them.
# (A worker loads the same file in perl/subprocessor_worker.pl.)
require './perl/utility_jobs.pl';

# The archive root (config.json archive_dir) gets one folder per location type,
# made here if it is missing. A blank archive_dir means this machine is not an
# archive and nothing happens.
my $archive_root = &subs::archive_scaffolder();
if ($archive_root->{'enabled'}) {
	my @made = @{$archive_root->{'created'}};
	$log->info('archive root ' . $archive_root->{'dir'} . (@made ? ' created: ' . join(', ', @made) : ' already in place'));
}

# A crash (or a SIGKILL) leaves the power takeover ledger behind. If this tree
# is not managing power - the person unchecked it, or turned it off before the
# crash - put the daemons back now. If it is managing, they are meant to stay
# stopped, and the first slow tick re-takes them after a boot.
eval {
	require "$FindBin::Bin/../lib/JawnOS/Domain/Power.pm";
	my $power_config = &subs::power_config();
	&subs::power_release_takeover() unless $power_config->{'manage'};
};
my $stale_power_error = $@;
$log->warn('power: the previous takeover could not be restored: ' . ($stale_power_error =~ s/\s+/ /gr)) if $stale_power_error;

# The network ledger is the same: a crash left it behind, so put the system's
# manager back unless this tree is managing the network.
eval {
	require "$FindBin::Bin/../lib/JawnOS/Domain/Network2.pm";
	my $network_config = &subs::network_config();
	&subs::network_release_takeover()
		if !$network_config->{'manage'} && @{ &subs::network_takeover_state() };
};
my $stale_network_error = $@;
$log->warn('network: the previous takeover could not be restored: ' . ($stale_network_error =~ s/\s+/ /gr)) if $stale_network_error;

$SIG{INT} = sub {
	# Do not print "President Died" here: ./jawn reads that phrase as a crash and
	# restarts the tree again, so a deliberate restart (which sends SIGINT) became
	# a restart loop on masters started before the jawn_deliberate guard. The
	# close handler and the liveness watchdog are what detect a real death.
	&tree_stop('SIGINT');
};

my @sockets = qw/ws alarm/;
foreach my $s ( @sockets ) {
	unlink $gb::tmp_dir . '/' . $s;
}
my $random_number = JawnOS::Platform::Ports::base(
	working_port => $config->{'working_port'},
	random       => 1,
);
my $on_duty = 0;
my $hour = localtime( &subs::rightNow() / 1000 )->strftime( "%H");

my $domain = $config->{'domain'} || '127.0.0.1';
#my $domain = '127.0.0.1';

my $device = &device_setter();
if ($device eq 'mobile') {
	# Take the lock for the boot. The wake-schedule worker below releases it as
	# soon as the Android app proves it is arming the short scheduled wakes.
	unlink &subs::home('~/.president/wake_lock_released');
	&subs::device_call('power.wake_lock');
	# sshd is started once per tree, below, by the 'sshd watcher' subprocessor - not
	# from a worker: Manager.pl is loaded into every worker of every server, so a
	# start there ran per worker and rested on whichever one happened to spawn it.
	# A bare `sshd` here also started a daemon with Termux's paths, and key auth
	# never worked (the phone, 2026-10-31).
}

if ($config->{'open_browser'} eq 'yes') {
	my $url = "https://127.0.0.1:$random_number/manager";
	if ($device eq 'mobile') {
		&subs::device_call('open.url', { url => $url });
	}
	elsif ($device eq 'computer') {
		# A detached open is enough, and removing `use threads` leaves the
		# no-fork Windows path with one concurrency model instead of two.
		# The first argument of system() is the program: a stray `1` used to sit
		# there, so Perl tried to exec "1" and every boot logged `Can't exec "1"`
		# while no browser opened (2027-01-02, job 00001407).
		if ($^O eq 'MSWin32') {
			system('cmd.exe', '/c', 'start', '', $url);
		}
		elsif ($^O eq 'darwin') {
			system('open', $url);
		}
		else {
			local $ENV{'DISPLAY'} = ':0';
			system('sh', '-c', 'chromium "$0" >/dev/null 2>&1 &', $url);
		}
	}
}
if ($environment) {
	if ($environment =~ /^dev/) {
		$config->{'environment'} = 'development';
	}
	elsif ($environment =~ /^pro/) {
		$config->{'environment'} = 'production';
	}

}
# Mojolicious reads MOJO_MODE when each app object is built, and its default is
# development: with the hub configured as production the public listener still
# answered a failure with a stack trace. Manager.pl and Alarm.pl are separate
# processes, so set the mode here and let them inherit it. An empty value leaves
# the default alone.
if (defined $config->{'environment'} && $config->{'environment'} =~ /\S/) {
	$ENV{MOJO_MODE} = $config->{'environment'};
}
my $port = $random_number;
my $watch_port = $port + JawnOS::Platform::Ports::offset('watch');
my $ws_port = $port + JawnOS::Platform::Ports::offset('ws');
my $dock_port = $config->{'port'};
my $tty_port = $port + JawnOS::Platform::Ports::offset('bestow');
my $alarm_port = $port + JawnOS::Platform::Ports::offset('bell');
# The peer listener carries the house-CA leaf (scripts/house_ca.pl). It is a
# second listener, not a second certificate on the main one: a listener presents
# one certificate, and the main port must keep the public wildcard for browsers.
# The offset skips +1 (ws), +2 (watch), +3 (tty), +4 (tty ws) and +5 (alarm).
my $peer_port = JawnOS::Platform::Ports::port_for('peer', base => $port);
my $peer_certs = "";
if (-e "$server_dir/peer-fullchain.pem" && -e "$server_dir/peer-privkey.pem") {
	$peer_certs = "?cert=$server_dir/peer-fullchain.pem&key=$server_dir/peer-privkey.pem";
}
if ($config->{'environment'} eq 'development') {
	$ws_port = $port;
	$alarm_port = $port;
}

# The app's WebView cannot take the house's self-signed certificate for a
# WebSocket: onReceivedSslError trusts it for page loads only, and a handshake
# never reaches that callback. The socket server therefore also listens plainly
# on loopback. Chromium treats 127.0.0.1 as trustworthy, so the https page may
# open ws:// there; the page carries a short-lived token because a Secure
# session cookie is not sent on a ws:// handshake.
my $ws_plain_port = JawnOS::Platform::Ports::port_for(
	'ws_plain', base => $port, ws_port => $ws_port,
);


# A worker's Perl heap grows with the work it does and is never handed back to
# the OS, so on a handheld it only accumulates until Android's low-memory killer
# reclaims the whole tree. `accepts` ends a worker once it has taken that many
# connections; the prefork `spare` starts the replacement before the old worker
# stops, so nothing is dropped and the grown heap leaves with it. A server keeps
# the module default, where a long-lived connection is worth more than the heap.
# The spawn hook names each worker (with its PURPOSE, readable only in the worker)
# and the pid, so a ballooning worker can be attributed rather than guessed.
sub prefork_tune {
	my ($prefork, %opt) = @_;
	# Workers leave with their manager at once where prctl exists (see
	# perl/parent_guard.pl); this heartbeat is the fallback on a platform that
	# has no PR_SET_PDEATHSIG, so a dead manager is noticed in a second rather
	# than the module's default of five. A worker still holding the listening
	# socket is a dead tree's port kept open.
	$prefork->heartbeat_interval(1);
	# Recycle workers so a grown heap dies with its worker instead of living
	# forever. `accepts` ends a worker once it has taken that many connections and
	# prefork starts a lean replacement before the old one stops. A phone already
	# needs this (Android's low-memory killer); a desktop benefits just as much -
	# it grew a main worker to 116MB, three times a fresh one.
	#
	# A server whose connections are long-lived and load-bearing asks to be left
	# alone with keep_alive: the websocket worker's sockets ARE the product, the
	# alarm server holds wake connections, and a teletype session is a terminal
	# someone is sitting in - ending those would drop live work to save a heap
	# nobody is watching. A server (device) also keeps the module default.
	$prefork->accepts(500) if $device eq 'mobile' || (!$opt{'keep_alive'} && $device ne 'server');
	$prefork->on(spawn => sub {
		my ($self, $pid) = @_;
		$log->info('worker spawn purpose=' . ($ENV{PURPOSE} || '?') . " pid=$pid");
	});
	# The module logs a bare "Worker $pid stopped"; a purpose on the way out is
	# what tells the next reader which pool lost a worker, and a run of these
	# with no matching spawn is how a pool emptying presents itself.
	$prefork->on(reap => sub {
		my ($self, $pid) = @_;
		$log->info('worker exit purpose=' . ($ENV{PURPOSE} || '?') . " pid=$pid");
	});
	return $prefork;
}

# The resting count and the ceiling one server may grow to, read from
# Configure -> Sys -> Workers (worker_<pool>_min/_max), then config.json, then
# the device's own default. A ceiling equal to the resting count is a fixed
# pool; a wider range is the dynamic one prefork_autoscale grows and retires.
sub worker_pool_options {
	my ($pool) = @_;
	my $limits = &subs::worker_pool_limits($pool, config => $config, device => $device)
		|| { 'min' => 1, 'max' => 1 };
	return (
		pool          => $pool,
		workers       => $limits->{'min'},
		autoscale_min => $limits->{'min'},
		autoscale_max => $limits->{'max'},
	);
}

# One place that starts an HTTP server, so portable mode can choose a
# single-process Daemon instead of Prefork without repeating the decision at
# every listener, and `single => 1` asks for that same Daemon on a native box:
# the peer listener runs in one process because the tunnel hub keeps its
# listener map there. Native pools keep the same prefork_tune, worker count and
# autoscale as before.
sub run_server {
	my ($app, $listeners, %opt) = @_;
	$ENV{'PURPOSE'} = $opt{'purpose'} if defined $opt{'purpose'};
	# The workers read these to name the busy-marker folder their supervisor
	# watches. Only a pool with a range wider than its resting count writes
	# markers: a fixed pool has no supervisor to read them, so a phone pays
	# nothing for a setting it never uses.
	my $pool = $opt{'pool'} || 'main';
	my $min = $opt{'autoscale_min'} || $opt{'workers'} || 1;
	my $max = $opt{'autoscale_max'} || $min;
	$ENV{'JAWNOS_WORKER_POOL'} = $pool;
	$ENV{'JAWNOS_WORKER_AUTOSCALE'} = 0;
	if (JawnOS::Platform::portable() || $opt{'single'}) {
		my $daemon = Mojo::Server::Daemon->new(listen => $listeners);
		$daemon->load_app($app);
		$daemon->run;
		return;
	}
	$ENV{'JAWNOS_WORKER_AUTOSCALE'} = $max > $min ? 1 : 0;
	# The floored subclass refuses a TTOU that would take `workers` below the
	# resting pool (prefork_autoscale.pl). Without it a shrink that outran the
	# real pool reached zero, and a zero-worker manager never spawns again.
	my $prefork = &prefork_tune(
		President::PoolPrefork->new(
			listen      => $listeners,
			min_workers => $min,
		),
		keep_alive => ($opt{'keep_alive'} ? 1 : 0),
	);
	$prefork->heartbeat_timeout(200);
	$prefork->load_app($app);
	$prefork->workers($opt{'workers'} || 1);
	&prefork_autoscale($prefork,
		min  => $min,
		max  => $max,
		pool => $pool,
	) if $opt{'autoscale_min'};
	$prefork->run;
	return;
}

# Development keeps Morbo's file watcher on a native POSIX box; portable mode
# has no fork to spare, so it uses the same single Daemon as production.
sub run_dev_server {
	my ($app, %opt) = @_;
	$ENV{'PURPOSE'} = $opt{'purpose'} if defined $opt{'purpose'};
	if (JawnOS::Platform::portable()) {
		&run_server($app, [ split /,/, $ENV{'MOJO_LISTEN'} ], purpose => $opt{'purpose'});
		return;
	}
	my $morbo = Mojo::Server::Morbo->new;
	$morbo = $morbo->daemon(Mojo::Server::Daemon->new);
	$morbo->backend->watch(['./', './templates']) if $opt{'watch'};
	$morbo->run($app);
	return;
}

require './perl/President/prefork_autoscale.pl';

my @threads;

# One place that starts a server, so Windows (no fork) can spawn a real child
# while a box with fork keeps the subprocessor behaviour it has always had.
our @server_processes;
sub server_process {
	my ($app, $listeners, %opt) = @_;
	my @listen = ref $listeners eq 'ARRAY' ? @$listeners : split /,/, (defined $listeners ? $listeners : '');
	if (JawnOS::Platform::use_fork()) {
		return &subs::subprocessor(sub {
			$ENV{PURPOSE} = $opt{'purpose'} if $opt{'purpose'};
			$ENV{MOJO_LISTEN} = join ',', @listen if @listen;
			$opt{'dev'} ? &run_dev_server($app, purpose => $opt{'purpose'}, watch => $opt{'watch'})
			            : &run_server($app, \@listen, %opt);
		}, { name => $opt{'name'} });
	}
	require JawnOS::Platform::Server;
	my $child = JawnOS::Platform::Server::spawn(
		app => $app, purpose => $opt{'purpose'}, listen => \@listen, name => $opt{'name'},
	);
	push @server_processes, $child if $child;
	print 'Started ' . ($opt{'name'} || $opt{'purpose'} || 'server') . ' as pid ' . ($child->{'pid'} || '?') . "\n" if $child;
	return $child;
}
# On Windows the master cannot kill President's children when it stops
# President, so take each one down as this process leaves.
END { foreach my $c (@server_processes) { eval { $c->{'runner'}->stop } if $c } }
# A fatal exit is an exit too: put back the power daemons this tree took over.
# A SIGKILL never runs here; the next start's stale-ledger restore covers that.
END {
	eval {
		require "$FindBin::Bin/../lib/JawnOS/Domain/Power.pm";
		&subs::power_release_takeover();
	};
	eval {
		require "$FindBin::Bin/../lib/JawnOS/Domain/Network2.pm";
		&subs::network_release_takeover() if @{ &subs::network_takeover_state() };
	};
}

sub manager_starter() {
	my $ws_tty_port = $port + JawnOS::Platform::Ports::offset('coms');
	$ENV{PORT_AHOY} = $random_number;
	$ENV{PORT_MSG} = $ws_port;
	$ENV{PORT_WS_PLAIN} = $ws_plain_port if $config->{'environment'} eq 'production';
	$ENV{PORT_BELL} = $alarm_port;
	$ENV{PORT_BESTOW} = $tty_port;
	$ENV{PORT_DOCK} = $dock_port;
	# The port a board's own firmware serves on, not a door of ours. The sketches
	# in jp/, jt/ and jw/ hardcode 3000, so this is 3000 unless config.json says
	# otherwise - and it stays 3000 when PORT_DOCK moves off the entry port.
	$ENV{PORT_BOARD} = $config->{'board_port'} || 3000;
	$ENV{PORT_COMS} = $ws_tty_port;
	$ENV{PORT_ARM} = $watch_port;
	$ENV{PORT_PEER} = $peer_port if $peer_certs ne '';
	$ENV{PORT_ENV} = $config->{'environment'};
	$ENV{cookie_name} = 'president';

	# A fresh install has no certificate; issue a local self-signed one so the
	# TLS listeners can bind instead of dying before the panel is reachable.
	my $local_tls = eval {
		require JawnOS::Platform::TLS;
		JawnOS::Platform::TLS::ensure_local_cert(dir => $server_dir);
	};
	$log->error('local TLS: ' . $local_tls->{'error'})
		if $local_tls && $local_tls->{'error'};
	my $certs = "";

	if (-e "$server_dir/fullchain.pem" && -e "$server_dir/privkey.pem") {
		$certs = "?cert=$server_dir/fullchain.pem&key=$server_dir/privkey.pem";
	}
	# The placeholder above lets a fresh install bind; it is not an identity. A
	# machine that joined before its leaf was installed as both pairs still has it
	# in fullchain.pem while the house-CA leaf sits in the peer pair, so the app
	# refuses every main-listener window (ERR_CERT_AUTHORITY_INVALID) - the phone
	# and the tablet could not be opened by Go. The leaf covers the machine's fqdn
	# and its LAN/tailnet addresses, and its chain carries the CA every enrolled
	# machine trusts, so present it on the main listener too.
	my $bootstrap_main = $peer_certs ne '' && eval {
		require JawnOS::Platform::TLS;
		JawnOS::Platform::TLS::is_bootstrap_cert("$server_dir/fullchain.pem");
	};
	$certs = $peer_certs if $bootstrap_main;
	# The door a board dials presents the house-CA leaf when there is one: its
	# SAN carries the LAN address the device used, which the public wildcard
	# certificate cannot. The dock, main, alarm and teletype doors keep $certs
	# for browsers.
	my $device_certs = $peer_certs ne '' ? $peer_certs : $certs;
	# Crypto profile S5 (docs/crypto-profile.md): every listener negotiates the
	# explicit TLS group list, X25519MLKEM768 first and P-384 next, with the
	# classical groups kept for older clients. The server-side default must be
	# set here, before the server processes below fork, so the main, ws, peer,
	# alarm and teletype doors all inherit it.
	my $tls_groups_ok = eval {
		require JawnOS::Platform::TLS;
		JawnOS::Platform::TLS::apply_listener_groups();
	};
	$log->warn('TLS listener group list not applied: ' . ($@ || 'IO::Socket::SSL unavailable')) unless $tls_groups_ok;
	my $time_count = 0;
	my $now = &subs::rightNow();
	write_file($duty_file, $now);
	# A fresh President has no remote sync in flight; the tree that just died may
	# have left the "running" lock behind (this machine's servers restart every
	# few minutes under memory pressure), which blocked the next sync for minutes.
	&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
	# Job rows left 'running' by the tree that just died are not live: no worker
	# from it can own one now. Age them out so the sync counters read true.
	my $reaped_jobs = &subs::sync_jobs_reap(0);
	$log->info('sync jobs reaped: ' . $reaped_jobs) if $reaped_jobs;
	# Data backfills run at boot, so a code sync followed by the restart the
	# sync itself triggers heals the data without waiting for a login. Ones whose
	# prerequisites are not ready yet are left for the login / merge pass.
	&subs::run_backfills();
	# The audio engine's supervisor starts beside the master, before anyone can
	# open Sound. Rebuild its startup file from the settings rows now, so the
	# saved plan, the manage switch and this machine's picker pair are there for
	# a fresh child even after a restart wiped the old run-state copy. The
	# write is atomic and a failure only leaves the supervisor's own fallback.
	eval { &subs::audio_boot_file_write(); };
	$log->warn('audio: the boot file could not be rebuilt: ' . ($@ =~ s/\s+/ /gr)) if $@;
	# A house that has a paper recovery code starts gated (padlock row, General,
	# Enforce). The marker makes it a default: Turn the gate off stays off.
	&subs::padlock_seed_default();
	# The native surfaces (the launcher and the lock screen) read the desk's paint
	# from the settings table, not the WebSocket. Record it at boot so a machine
	# that has never seen a theme change still wears the one in charge (a running
	# appointment's, else the Misc choice).
	eval {
		my (undef, undef, $native_bg, $native_bundle, $native_name, $native_appointment) = &subs::theme_state();
		&subs::native_theme_record({
			background => $native_bg,
			accent => (ref $native_bundle eq 'HASH' ? $native_bundle->{'accent'} : ''),
			appointment => $native_appointment,
			theme => $native_name,
			signature => &subs::theme_signature()
		});
	};
	# Freeze the code revision here, at boot, so /manager/version reports what this
	# process is actually running. The forked servers inherit this memo, so an
	# on-disk change does not move the answer until the next restart.
	&subs::code_revision();
	# Code sync used to be a one-minute loop here. It is the `git_sync` utility
	# now: Configure -> Sys paces it, it rides the slow batch, and a wake that is
	# already running the mesh fetch does not need a separate timer every minute.

	# The staged app releases (the APKs) reconcile on a slower tick: ask each
	# reachable peer what it holds and pull the newest in, so every device becomes
	# a holder and a source. The code watcher above keeps the Perl tree current;
	# this keeps the app blob current. A first pass soon after boot, then every
	# five minutes.
	# Skipped on a controller: it keeps no APK store of its own, and every resident
	# loop is another ~16 MB PSS copy of this tree on a 1.8 GB box.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_app_release_sync, { name => 'app release sync' });
	}

	# The slow background passes used to be one forked copy of the whole tree
	# each: seven processes mostly asleep, about fifty megabytes of private heap
	# apiece on a phone. None is time-critical at the minute level, so one
	# process runs them in order on their own slots. The app release sync keeps
	# its own process (pulling a 35MB APK can hold it for minutes), as do the
	# short-tick discovery loops and the servers with live connections.
	# Skipped on a controller: it runs no crew, crest, model, watch, balance or
	# crypto pass, and this one process is another ~16 MB PSS copy of the tree.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_slow_loops, { name => 'slow loops' });
	}

	# The start menu's System card: every peer's battery and the embedded boards
	# the house can see. The peers answer /manager/health; the boards answer
	# /device_query. Both are cached, so the card never waits on a sleeping board.
	# Skipped on a controller: it polls no peers or boards, so the System card's
	# levels sync is another resident copy of the tree it never needs.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_house_levels, { name => 'house levels' });
	}

	# mDNS is how a device names itself the moment it joins: fold what the local
	# network advertises (_jawnos._tcp, plus a printer on _ipp._tcp) into this
	# machine's device row on a short tick, so a plugged-in watch, deck or pico
	# appears with its purpose and abilities without anyone pressing Scan.
	&subs::subprocessor(\&jobs::job_device_mdns_sync, { name => 'device mdns sync' });

	# A receipt dropped in the printer's feeder is the printer telling the house
	# it has paper; the watcher reads the eSCL state and hands the edge to an open
	# Market window. A computer and a phone can both watch an eSCL printer, so a
	# phone and printer offsite on a hotspot still work; a server does not.
	if ($device eq 'computer' || $device eq 'mobile') {
		&subs::subprocessor(\&jobs::job_adf_receipt_watch, { name => 'adf receipt watch' });
	}

	# Advertise this House machine on the LAN. An embedded device browses
	# _jawnos-house._tcp when the homebase it was handed stops answering, so it
	# can move to another computer/mobile/server that is actually up instead of
	# going dark until someone runs Now Me again. The TXT carries the ports it
	# dials (arm/coms/bestow), not just the main one. Avahi renames the instance
	# if two machines share a name, which is fine: devices read the TXT.
	&subs::subprocessor(\&jobs::job_house_advertise, { name => 'house advertise' });

	# sshd: the login service the house dials on 8022. It is started and kept up
	# here, in President, once per tree - not in a worker, which would start a
	# daemon per worker and have it die with that worker's process group. The
	# heartbeat is what makes it survive a worker restart: the manager notices a
	# stopped subprocessor child and starts this loop again, and the loop probes
	# before it starts, so a daemon that is already up is left alone.
	# subs::sshd_start is a no-op on a machine that is not the Android app (see
	# subs::sshd_platform), and it does nothing at all when the prefix has no
	# sshd_config to read.
	&subs::subprocessor(\&jobs::job_sshd_watcher, { name => 'sshd watcher' });

	# A peer joining a network - the house wifi, a friend's, a hotspot - says so
	# with a small signed broadcast on that LAN. The listener refreshes the peer's
	# address on every machine that hears it and wakes the reconnector, so the
	# mesh resumes within seconds instead of waiting for the next tunnel check.
	# This is the path the phone and tablet use: Termux has no avahi, so mDNS
	# alone never reaches them.
	&subs::subprocessor(\&jobs::job_lan_presence_beacon, { name => 'lan presence beacon', fork => 1 });

	&subs::subprocessor(\&jobs::job_lan_presence_listener, { name => 'lan presence listener', fork => 1 });

	# The ultrasonic peer mesh. A laptop with no fix of its own and a phone beside
	# it on a different network cannot meet over the LAN, but a speaker and a
	# microphone do not need a subnet: the phone chirps its place in a house slot
	# and the laptop hears it as a short lease. The listener holds the microphone
	# only around a slot and gives it up for a call; the beacon asks for the
	# speaker in its own slot. Both idle on a machine without the tools, and the
	# chirp_mesh setting turns them off without a restart.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_chirp_listener, { name => 'chirp listener', fork => 1 });
		&subs::subprocessor(\&jobs::job_chirp_beacon, { name => 'chirp beacon', fork => 1 });
	}

	# The listener only leaves a cache stamp; this loop runs the mesh sync in its
	# own process so the listener is never blocked behind a pull.
	&subs::subprocessor(\&jobs::job_lan_mesh_wake, { name => 'lan mesh wake', fork => 1 });

	# A device that has never been on WiFi cannot be named by mDNS, and the tree
	# holds no address for it, so nothing ever connects and it stays invisible while
	# it sits on the desk. Every JawnOS board advertises the Nordic UART service, so
	# scan the radio for one whose address is unknown and connect, letting it name
	# itself over the link - the "plug it in and it is known" path, with no wifi at
	# all. This is discovery of an UNKNOWN board only: a watch that is already
	# linked reconnects on its own (the BLE bridge holds that link), so a slower
	# heartbeat costs nothing at the moment someone says "hey jawn". A scan holds
	# the radio for eight seconds, and the old thirty-second beat was most of the
	# phone's Bluetooth drain.
	# Skipped on a controller: it owns no BLE bridge to adopt an unknown board for,
	# and holding the radio is another resident copy of the tree.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_ble_adopt_scan, { name => 'ble adopt scan', fork => 1 });
	}

	# The Android app's scheduled wake (JawnWakeReceiver) holds the CPU for a
	# short window each navigation interval. Once the app has proved it is
	# arming them (wake_ready is fresh), release the permanent Termux lock a
	# handheld used to need; take it back if the scheduler stops or the person
	# switches the schedule off. Music's own count file keeps its stream lock
	# safe: never release while a track is playing.
	#
	# The count only describes a stream while Music's state file exists: that
	# file is written when a stream starts and removed when it stops, so its
	# absence means no stream is being received and any count left in the wake
	# file is stale (a restart or crash mid-stream never decrements it).
	if ($device eq 'mobile') {
		&subs::subprocessor(\&jobs::job_wake_schedule, { name => 'wake schedule' });
	}

	# The house address book: this machine reports where it is when it boots and
	# whenever its own interfaces change. The wake report in utility_runner covers
	# a phone's scheduled beats; this covers a laptop moving between networks.
	&subs::subprocessor(\&jobs::job_address_directory, { name => 'address directory' });









	# The voice models ride the same mesh as the APKs, but they change rarely, so
	# this is a single pass after boot rather than a loop: a device that lacks a
	# voice pulls it in and can then serve it. Opening Configure -> Misc refreshes
	# them on demand (see the misc_setting_list route).
	&subs::subprocessor(\&jobs::job_voice_sync, { name => 'voice sync' });

	# The warm whisper.cpp server keeps the speech model loaded, so a clip skips
	# the per-call model load the one-shot CLI pays - but a machine that takes no
	# dictation and no call should not pay for the model either: base is a 148 MB
	# file and more resident, measured on the Gou's 1.8 GB. So the server is started
	# by demand. Any transcription request touches ~/.president/whisper-want
	# (subs::whisper_server_wanted); this loop starts the server while that marker
	# is fresh and stops the one it started once the house has been quiet for ten
	# minutes. whisper_local_transcribe still falls back to the CLI while the port
	# is quiet, so no request waits on this loop. A machine without the binary or
	# a model simply finds nothing to start until one is installed. The server
	# logs to its own file so a long-running tree's manager.log does not grow with
	# every clip. This loop is the only thing that ever forks it, and the loop
	# holds none of the pool's listeners - that is why it is started here and not
	# from a request worker, whose child would inherit them.
	&subs::subprocessor(\&jobs::job_whisper_server, { name => 'whisper server' });

	# Warm Piper, the same demand shape for the spoken reply. A voice clip asks
	# for it (say.warm, or the local reply path), a resident piper then skips the
	# per-call model load, and the loop stops the one it started after four quiet
	# hours. It is started only where piper can really run: the phone's app
	# runtime has none, and its reply goes to a peer or its own voice. The loop
	# needs fork (a no-fork desktop keeps the one-shot render), which every
	# machine with a piper this loop would start has.
	if (JawnOS::Platform::use_fork() && length &subs::say_piper_binary()) {
		&subs::subprocessor(\&subs::piper_server_demand_loop, { name => 'piper server' });
	}





	$ENV{'MOJO_MAX_LINE_SIZE'} = "64000";
	if ($config->{'environment'} eq 'development') {
		print "Starting Locker Server on port " . $dock_port . "\n";
		&server_process('./perl/Manager.pl', [ 'https://*:' . $dock_port . $certs ],
			purpose => 'locker', name => 'Dev Locker Server', dev => 1, watch => 1);
		if ($ENV{PORT_AHOY} != $ENV{PORT_MSG}) {
			print "Starting WS Server on port " . $ws_port . "\n";
			&server_process('./perl/Manager.pl', [ 'https://*:' . $ws_port . $device_certs ],
				purpose => 'websocket', name => 'Dev WS Server', dev => 1, watch => 1);
		}
		print "Starting Main Server on port " . $port . "\n";
		my @dev_main_listeners = ('https://*:' . $port . $certs,
			($peer_certs ne '' ? ('https://*:' . $peer_port . $peer_certs) : ()));
		&server_process('./perl/Manager.pl', \@dev_main_listeners,
			purpose => 'main', name => 'Dev Main Server', dev => 1, watch => 1);
	}
	elsif ($config->{'environment'} eq 'production') {

		# The locker is the local ticket desk: app_ticket.pl mints the forever
		# ticket on this port (config.json's `port`), the app opens
		# .shots/ticket.txt on it, and JawnFirstRun waits for it, so a handheld
		# needs it exactly as a desktop does. v0.1.2169 removed it with the tty
		# servers and the phone could no longer sign in; the master's watchdog,
		# which asks every configured port, then restarted the healthy tree
		# every 90 seconds.
		print "Starting Pro Locker Server on port " . $dock_port . "\n";
		&server_process('./perl/Manager.pl', [ 'https://*:' . $dock_port . $certs ],
			purpose => 'locker', name => 'Pro Locker Server',
			&worker_pool_options('locker'));
		$log->info('after locker server');

		print "Starting Pro WS Server on port " . $ws_port . "\n";
		my @ws_listeners = ( 'https://*:' . $ws_port . $device_certs, 'http://127.0.0.1:' . $ws_plain_port );
		&server_process('./perl/Manager.pl', \@ws_listeners,
			purpose => 'websocket', name => 'Pro WS Server',
			&worker_pool_options('websocket'), keep_alive => 1);
		$log->info('after ws server');

		# The peer listener carries the house-CA leaf and answers the signed peer
		# HTTP and WebSocket rail. It runs as one process of its own (single => 1):
		# the tunnel hub keeps its listening map in process memory, so the peer
		# sockets must share one worker, and keeping them off the page WebSocket
		# worker stops peer sync traffic from bloating the worker that holds every
		# page socket.
		if ($peer_certs ne '') {
			print "Starting Pro Peer Server on port " . $peer_port . "\n";
			&server_process('./perl/Manager.pl', [ 'https://*:' . $peer_port . $peer_certs ],
				purpose => 'peer', name => 'Pro Peer Server', single => 1);
			$log->info('after peer server');
		}

		print "Starting Pro Prefork Main Server on port " . $port . "\n";
		# A handheld runs this whole tree in a few hundred MB that Android's
		# low-memory killer reclaims the moment the device tightens, so the pool
		# stays small - but not one. A worker serves one request at a time, and on
		# a phone the single worker was busy for 30-60s every couple of minutes
		# (the log's autoscale lines), which queued the whole panel behind it:
		# the "Manager is frozen" after picking the phone up. Two resting workers
		# mean one slow request never holds the screen. Unlike a desktop, a phone
		# does not grow the pool: every extra worker was a fork of a 100 MB+
		# process, and that spike is what Android's killer reaped the tree for.
		# A burst waits behind the two instead; a desktop rests at three and a
		# server at four, each growing by two. Configure -> Sys -> Workers can
		# override both the resting count and that ceiling; config.json's
		# main_workers/main_workers_max still keep their old meaning as the
		# fallback for a headless machine.
		&server_process('./perl/Manager.pl', [ 'https://*:' . $port . $certs ],
			purpose => 'main', name => 'Pro Main Server',
			&worker_pool_options('main'));
		$log->info('after main server');
		# A controller answers no alarm, runs no terminal and keeps no window
		# fleet, so none of these listeners has a client on it.
		unless ($device eq 'controller') {
			print "Starting Pro Prefork Alarm Server on port " . $alarm_port . "\n";
			&server_process('./perl/Alarm.pl', [ 'https://*:' . $alarm_port . $certs ],
				purpose => 'alarm', name => 'Pro Alarm Server',
				&worker_pool_options('alarm'), keep_alive => 1);
			$log->info('after alarm server');
		}

	}
	else {
		print "I have no environment!\n";
	}

	# A controller is a handheld with no terminal and no watch: treat it like a
	# server here, so the watch, teletype and tty-ws servers never start.
	if ($device ne 'server' && $device ne 'controller') {
		if ($config->{'environment'} eq 'development') {
			print "Starting Development Watch Server on $watch_port\n";
			&server_process('./perl/watch.pl', [ 'https://*:' . $watch_port . $device_certs ],
				purpose => 'watch', name => 'Watch Server', dev => 1);
		}
		elsif ($config->{'environment'} eq 'production') {
			print "Starting Pro Watch Server on port " . $watch_port . "\n";
			&server_process('./perl/watch.pl', [ 'https://*:' . $watch_port . $device_certs ],
				purpose => 'watch', name => 'Watch Server',
				&worker_pool_options('watch'));
		}

		# A handheld is not a Linux deck: a teletype session needs a shell on the
		# machine it runs on, and Android offers none. Both listeners were a whole
		# app each for a door nothing on a phone opens.
		if ($device ne 'mobile') {
			if ($config->{'environment'} eq 'development') {
				print "Starting Development TTY Server on $tty_port\n";
				&server_process('./perl/teletype.pl', [ 'https://*:' . $tty_port . $device_certs ],
					purpose => 'teletype', name => 'TTY Server', dev => 1);
			}
			elsif ($config->{'environment'} eq 'production') {
				print "Starting Pro TTY Server on port " . $tty_port . "\n";
				&server_process('./perl/teletype.pl', [ 'https://*:' . $tty_port . $device_certs ],
					purpose => 'teletype', name => 'TTY Server',
					&worker_pool_options('teletype'), keep_alive => 1);
			}
			# The deck's control channel carries keystrokes, pointer movement and
			# button presses, so it is TLS like every other listener. This is the
			# wss port handed to a device as PORT_COMS / now_me's twshomebase.
			if ($config->{'environment'} eq 'development') {
				print "Starting Development TTYwss Server on $ws_tty_port\n";
				&server_process('./perl/teletype.pl', [ 'https://*:' . $ws_tty_port . $device_certs ],
					purpose => 'teletype', name => 'TTY WS Server', dev => 1);
			}
			elsif ($config->{'environment'} eq 'production') {
				print "Starting Pro TTYwss Server on port " . $ws_tty_port . "\n";
				&server_process('./perl/teletype.pl', [ 'https://*:' . $ws_tty_port . $device_certs ],
					purpose => 'teletype', name => 'TTY WS Server',
					&worker_pool_options('teletype_ws'), keep_alive => 1);
			}
		}
	}




	my $uthr;
	my @results;
	# The Bluetooth SCO gateway. A machine that has the helper built (the laptop
	# now, the Odroid Go in a bag later) also has an adapter to hold the link;
	# one that does not pays nothing and answers "not built" on the routes.
	if (-x './perl/sco/sco_helper') {
		# Every enabled machine in the ranked list listens on the network and
		# arms the phone's calls; the phone chooses one by its Bluetooth link. A
		# controller is a gateway only when the house puts it in the list (or
		# names it); the no-list arrangement keeps the older single-gateway
		# behavior, and an explicit sco_gateway keeps the older remote puck.
		my $ivr_machine = eval { &subs::phone_ivr_grab('ivr_machine') } || '';
		my $self_sig = eval { &subs::signatorial_designer() } || '';
		my $sco_named = eval { &subs::setting_grabber({ app => 'misc', setting => 'sco_gateway', device => 'all', benign => 1 }) } || '';
		my $raw_machines = eval { &subs::phone_ivr_grab('ivr_machines') } || '';
		my $ivr_list = length $raw_machines ? eval { decode_json($raw_machines) } : undef;
		my $has_list = ref $ivr_list eq 'ARRAY' ? 1 : 0;
		my $in_list = 0;
		if ($has_list) {
			foreach my $entry ( @{$ivr_list} ) {
				next unless ref $entry eq 'HASH' && $entry->{'enabled'};
				my $key = $entry->{'key'} || '';
				$key = $self_sig if $key eq 'local' && length $self_sig;
				if (length $self_sig && $key eq $self_sig) { $in_list = 1; last; }
			}
		}
		# A handheld is not the phone gateway unless the list names it: with no
		# list, only a machine that can play the prompts (a computer or a server)
		# offers its adapter, so a 2 GB board is not started by default. Naming
		# this board explicitly (ivr_machine, the list, or sco_gateway) wins.
		my $named_here = length($ivr_machine) && length($self_sig) && $ivr_machine eq $self_sig;
		my $is_gateway;
		if (length $sco_named) { $is_gateway = 1; }
		elsif ($has_list) { $is_gateway = $in_list; }
		else { $is_gateway = $named_here || (!length($ivr_machine) && $device ne 'controller'); }
		# The network face is what lets a phone with no helper of its own use
		# this machine's adapter. The port is the house's; the secret is one
		# value for the house, minted once here, and never logged. Sco.pl
		# refuses a line on that face without it.
		my $sco_port = eval { &subs::setting_grabber({ app => 'misc', setting => 'sco_port', device => 'all', benign => 1 }) } || '';
		$sco_port = 45700 unless $sco_port =~ /^\d{1,5}$/ && $sco_port > 0 && $sco_port < 65536;
		my $sco_token = eval { &subs::setting_grabber({ app => 'misc', setting => 'sco_token', device => 'all', benign => 1 }) } || '';
		$sco_token = &subs::secret_open($sco_token);
		unless (length $sco_token || !$is_gateway) {
			$sco_token = eval {
				require Crypt::PRNG;
				Crypt::PRNG::random_bytes_hex(16);
			} || &subs::random_string_creator(32);
			eval { &subs::setting_setter({ app => 'misc', setting => 'sco_token', value => &subs::secret_seal($sco_token), device => 'all' }) };
		}
		# A token no device can read would expose a face nobody can use.
		my $stored_token = eval { &subs::setting_grabber({ app => 'misc', setting => 'sco_token', device => 'all', benign => 1 }) } || '';
		$stored_token = &subs::secret_open($stored_token);
		my @sco_face = ($is_gateway && length($sco_token) && $stored_token eq $sco_token)
			? ('--listen', '0.0.0.0:' . $sco_port, '--token', $sco_token)
			: ();
		$log->error('sco gateway: could not store the house sco_token; the network face is off')
			unless @sco_face || !$is_gateway;
		&subs::subprocessor(sub {
			$ENV{PURPOSE} = 'sco';
			# Sco.pl reads @ARGV, so the face is handed to it in its own
			# child; the master's arguments belong to ./jawn.
			local @ARGV = @sco_face;
			require './perl/Sco.pl';
		}, { name => 'SCO Gateway' });
		# Reception keeps that gateway armed from the phone's own settings, so a
		# caller is answered even when no page is open anywhere. It runs only
		# on the gateway, so one plan has one armer.
		if ($is_gateway) {
			&subs::subprocessor(sub {
				$ENV{PURPOSE} = 'reception';
				require './perl/Reception.pl';
			}, { name => 'Phone Reception' });
		}
	}
	# The house audio engine's one supervisor. The engine binary is staged per
	# machine; a machine without one pays nothing. Started here, not from a web
	# request, so the master owns it and a restart stops it. `fork => 1` keeps a
	# resident loop out of the master's own process.
	#
	# A machine with a sound card, the engine source and a Rust toolchain starts
	# the supervisor even before the first build: `perl/Audio.pl` runs
	# `scripts/build_engine.pl --if-stale` before it spawns, so a fresh laptop
	# stages the engine on its first boot and every pull that changes engine/ is
	# built before the restart. A machine with no card (a server, a container)
	# still starts nothing and pays nothing.
	my $audio_staged = -x './perl/audio/jawn-audio';
	my $cargo_path = ( defined $ENV{'CARGO'} && -x $ENV{'CARGO'} )
		? $ENV{'CARGO'} : JawnOS::Platform::tool_path('cargo');
	if ( !$cargo_path && defined $ENV{HOME} && -x "$ENV{HOME}/.cargo/bin/cargo" ) {
		$cargo_path = "$ENV{HOME}/.cargo/bin/cargo";
	}
	my $audio_buildable = -f './engine/Cargo.toml'
		&& -f './scripts/build_engine.pl'
		&& -e '/proc/asound/cards'
		&& $cargo_path;
	if ($audio_staged || $audio_buildable) {
		&subs::subprocessor(\&jobs::job_audio_supervisor,
			{ name => 'audio supervisor', fork => 1 });
	}
	# The house video engine's one supervisor. The binary is staged per machine
	# by scripts/build_video.pl; a machine without one pays nothing. It needs no
	# sound card and no other hardware: video is optional in exactly the way
	# audio is, and the browser path is the fallback. Started here, not from a
	# web request, so the master owns it and a restart stops it.
	#
	# Like audio, a machine with the engine source and a Rust toolchain starts
	# the supervisor even before the first build: `perl/Video.pl` runs
	# `scripts/build_video.pl --if-stale` before it spawns, so a fresh machine
	# stages the engine on its first boot. No sound card is required.
	my $video_staged = -x './perl/video/jawn-video';
	my $video_source = -f './engine/Cargo.toml' && -f './scripts/build_video.pl';
	if (video_supervisor_ready($video_staged, $video_source, $cargo_path)
		&& -f './perl/Video.pl') {
		&subs::subprocessor(\&jobs::job_video_supervisor,
			{ name => 'video supervisor', fork => 1 });
	}

	# The local embedding server (llama.cpp) on a machine that has one staged
	# and a loopback `/v1/embeddings` setting. The runtime is optional: a
	# machine without it pays nothing, and the hub or Ollama path is unchanged.
	# The supervisor owns its child, so a restart stops the server with the
	# master instead of leaving a detached process behind.
	my $embed_url = eval { &subs::ai_embedding_url() } || '';
	my $embed_module = eval { require './perl/Embed.pl'; 1 } ? 1 : 0;
	if ($embed_module && Embed::ready() && Embed::wanted($embed_url, 1)) {
		&subs::subprocessor(\&jobs::job_embed_supervisor,
			{ name => 'embed supervisor', fork => 1 });
	}
	my $f_status = read_file($status_file);
	my $socket_watch = &socket_watch($dump_dir . '/memory');
	if (-e $status_file) {

		write_file($status_file, 'good');
		print "wrote status good\n";
	}
	# Skipped on a controller: serving a model is another resident process on a
	# box that only shows a launcher and bridges calls.
	unless ($device eq 'controller') {
		my $ollama = JawnOS::Platform::tool_path('ollama');
		if ($ollama && `"$ollama" -v` =~ /client version is/) {
			# A restart keeps the model server (the master and the killer are
			# told --keep-ollama), so a tree that comes back reuses a server that
			# answers and starts its own only when none does. A listener that does
			# not answer is the old tree still going down: wait for it to release
			# the port, or the boot skipped a dying server and left none.
			&subs::subprocessor(sub {
				if ($^O eq 'MSWin32') {
					`OLLAMA_KEEP_ALIVE=4h OLLAMA_IGPU_ENABLE=1 OLLAMA_VULKAN=1 HIP_VISIBLE_DEVICES=-1 OLLAMA_NOHISTORY=1 ollama serve`;
					return;
				}
				# Double-fork the way the Coding daemon does: the intermediate
				# makes the new session, forks the daemon, and only then exits.
				# Exiting before setsid let this job wrapper's process-group
				# cleanup kill the server as it was being born. The daemon is
				# outside the tree, so a restart's pid-tree sweep cannot take
				# it; the killer still finds it by name for a real Stop.
				my $intermediate = fork();
				if (defined $intermediate && $intermediate > 0) {
					waitpid($intermediate, 0);
					return;
				}
				eval { POSIX::setsid() };
				my $daemon = fork();
				POSIX::_exit(0) if defined $daemon && $daemon > 0;
				open(STDIN, '<', '/dev/null');
				open(STDOUT, '>', '/dev/null');
				open(STDERR, '>', '/dev/null');
				for (1 .. 30) {
					my $probe = IO::Socket::INET->new(
						PeerHost => '127.0.0.1', PeerPort => 11434,
						Proto => 'tcp', Timeout => 0.5);
					last unless $probe;
					print $probe "GET /api/version HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n";
					my $status = <$probe>;
					close $probe;
					POSIX::_exit(0) if defined $status && $status =~ m{HTTP/1\.[01] 200};
					sleep 1;
				}
				$ENV{'OLLAMA_KEEP_ALIVE'} = '4h';
				$ENV{'OLLAMA_IGPU_ENABLE'} = 1;
				$ENV{'OLLAMA_VULKAN'} = 1;
				$ENV{'HIP_VISIBLE_DEVICES'} = '-1';
				$ENV{'OLLAMA_NOHISTORY'} = 1;
				exec $ollama, 'serve';
			}, { name => 'ollama serve' });
		}
	}
	# The scheduler behind the alarms, navigation and sync slots. It reads
	# President's own $gb state and runs in its own process like the rest: a box
	# with fork keeps that child and its own loop, and a box without fork starts
	# perl/subprocessor_worker.pl by name. The environment the bodies read is
	# stamped here so the forked child inherits it; a worker fills the same
	# globals from subroutines.pl (see jobs::job_utility_functions).
	$President::config = $config;
	$President::device = $device;
	&subs::subprocessor(\&jobs::job_utility_functions, { name => 'utility functions' });

	# The archive queue's worker. Jobs are enqueued from the web process into
	# the same SQLite file under ~/.president; one at a time, so a slow link is
	# never asked for two files at once and the queue keeps its order.
	# Skipped on a controller: the archive queue's worker is another full copy of
	# the tree, and a 1.8 GB launcher has no archiving to do.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_minion_worker, { name => 'Minion Worker' });
		# The CloudSync sweep runs in its own child: the Minion worker's loop
		# reset would drop a timer armed in it, and a folder changed while no
		# Folders window is open has to reach the other machines on its own.
		&subs::subprocessor(\&jobs::job_cloud_sync_sweep, { name => 'cloud sync sweep' });
		# The archive drive's filesystem watch. It idles on a machine without
		# the drive (or without inotifywait), so the hourly digest check stays
		# the fallback everywhere else. A phone is skipped outright: it is never
		# the drive's host, and every resident loop is another full copy of the
		# tree on the machine Android reclaims first (2026-12-16: 98% of RAM in
		# use, 2 GB of zram, and this watch one more for nothing). The hourly
		# check it falls back to belongs to the drive's own host.
		&subs::subprocessor(\&jobs::job_archive_watch, { name => 'archive watch', fork => 1 })
			unless $device eq 'mobile';
	}

	# A controller runs no Minion worker, so the key re-seal jobs a rotation
	# queues would never run there. It keeps one resident loop instead: it reads
	# the rotation_pending marker, sweeps the database, walks the sealed files and
	# pushes the new key. It is a real child like the other resident loops.
	if ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_rotation_reseal, { name => 'rotation reseal', fork => 1 });
	}

	# The evaluation schedules live in this machine's queue, but the cadence that
	# asks for them is a shared setting. Re-read the wishes every few minutes so a
	# machine that stays up learns of a cadence changed on a peer, and so every
	# machine holds the schedules that let it take the night over when the chosen
	# machine is quiet.
	# Skipped on a controller: it takes no part in the evaluation night, and each
	# loop is another resident copy of the tree.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_evaluation_schedules, { name => 'evaluation schedules' });
	}

	# The evaluation dispatch: the server assigns each scheduled run to a ready
	# worker a few minutes before it is due, and every machine turns an assignment
	# addressed to it into a queued job. The ledger travels with the ordinary sync,
	# so a partition that cannot see the dispatcher has no fresh assignment and
	# stands down instead of running the same report twice.
	# Skipped on a controller: it takes no part in the evaluation night, and each
	# loop is another resident copy of the tree.
	unless ($device eq 'controller') {
		&subs::subprocessor(\&jobs::job_evaluation_dispatch, { name => 'evaluation dispatch' });
	}
	Mojo::IOLoop->start;
	END {
		print "quitting now!\n";
		print "They dead\n";
	}
}

# Only the database's path is kept here. The process opens no database handle
# any more: the mirror that copied the database into RAM is retired, so the
# web process and the device scripts stay its readers and writers.
our $current_db_path;

require './perl/President/get_internal_db.pl';



# Whether the video supervisor has a reason to run: a staged binary, or the
# source and a Rust toolchain to build one. No sound card is required, unlike
# audio. Pure so the "buildable on a fresh machine" rule can be tested without
# booting the master.
sub video_supervisor_ready {
	my ($staged, $source, $cargo) = @_;
	return 1 if $staged;
	return 1 if $source && $cargo;
	return 0;
}

sub socket_watch() {
	my ($watch_file) = @_;
	my %buffers;
	eval {
		my $args = JawnOS::Transport::server_args('memory', path => $watch_file);
		my $server;
		if ($args) {
			$server = Mojo::IOLoop->server($args => sub {
			my ($loop,$stream,$id) = @_;
			$stream->handle->autoflush(1);
			$stream->high_water_mark(8 * 1024 * 1024);

			$buffers{$id} = '';
			$stream->on(read => sub {

				my ($stream, $bytes) = @_;

				$buffers{$id} .= $bytes;

				while (1) {
					last if length($buffers{$id}) < 4;

					# 1. Peek at the first 4 bytes without removing them
					my $payload_length = unpack('N', substr($buffers{$id}, 0, 4));

					# 2. Check if the entire packet (4 bytes header + data blob) is present
					last if length($buffers{$id}) < (4 + $payload_length);

					# 3. NOW remove the 4 bytes header from the front of the string
					substr($buffers{$id}, 0, 4, ''); 

					# 4. Extract the exact length of the binary blob safely
					my $sereal_blob = substr($buffers{$id}, 0, $payload_length, '');
	        
	        my $query = eval { $decoder->decode($sereal_blob) };
	        if ($@) {
            warn "Worker $$: Failed to parse Sereal: $@";
            next;
	        }
	        next unless ref $query eq 'HASH';
	        next if JawnOS::Transport::tcp()
	            && !JawnOS::Transport::token_ok($query->{'token'});


					
          my $duty = $query->{'duty'} // '';
					if ($duty eq 'ai') {

						$log->info('A.I. Called');

						# The query carries the person's words (and possibly a key): name its
						# shape, never its content.
						$log->info('A.I. query fields: ' . join(',', sort keys %{$query}));






					}
					elsif ($duty eq 'db_file_get') {
						# Resolve the latest active database path string
						my $db_path = get_internal_db();
						
						# Send the absolute file path straight back up the wire!
						eval {
								my $jwsm = $encoder->encode({ success => 1, data => { path => $db_path || '' } });
								my $packet = pack('N', length($jwsm)) . $jwsm;
								$stream->write($packet => sub{});
						};
					}
					else {
						# The mirror is retired: cache duties and raw database duties used to
						# run here against a RAM copy. The cache now reads and writes the
						# database in the calling process, so the only job left is to answer
						# - quickly - that this duty is not served any more, so a stray caller
						# fails fast instead of waiting out its socket timeout.
						eval {
							my $jwsm = $encoder->encode({ error => "no duty '$duty' here" });
							my $packet = pack('N', length($jwsm)) . $jwsm;
							$stream->write($packet => sub{});
						};
					}


					if ($@) { warn "Worker $$: Failed to send 'stop' state: $@" }
				}
				if (length($buffers{$id}) == 0) {
					$buffers{$id} = ''; # Clears out underlying allocated C-buffers in Perl's core
				}
			});
			$stream->on(close => sub {
				delete $buffers{$id};
			});
		});
	}
	return $server;
}
}

require './perl/President/utility_stopper.pl';

&manager_starter();





# Resolve ~ once; this used to shell out to `echo $HOME` on every call.
my $home_dir;
sub home() {
	my ($inhabitant) = @_;
	unless (defined $home_dir) {
		$home_dir = JawnOS::Platform::Paths::home();
	}
	$inhabitant =~ s/~/$home_dir/;
	return $inhabitant;
}

sub device_setter() {
	my $device = 'computer';
	if ($config->{'device'}) {
		$device = $config->{'device'};
	}
	elsif ($^O eq 'MSWin32' || $^O eq 'darwin') {
		$device = 'computer';
	}
	elsif (-e '/system/bin/init' || $ENV{'ANDROID_ROOT'} || $ENV{'TERMUX_VERSION'}) {
		$device = 'mobile';
	}
	else {
		my $uname = `uname -a`;
		if ($uname =~ /Android/gi) {
			$device = 'mobile';
		}
		elsif ($uname =~ /Debian/gi) {
			$device = 'server';
		}
	}
	return $device;
}


