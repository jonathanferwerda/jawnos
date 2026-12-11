#!/usr/bin/perl

# Embed: keep this machine's one local embedding server running.
#
# A house that installs llama.cpp and a nomic GGUF can answer semantic queries
# without the hub. The binary is optional: when it or the model is missing this
# supervisor says so and waits at its retry cap, and the configured Ollama or
# hub endpoint remains the fallback. It is deliberately not started by a web
# request. President starts it beside the audio and video supervisors, as a
# real child (`fork => 1`), so the master owns it and a restart stops it.
#
# The server listens on loopback only. Its OpenAI-compatible endpoint is
# `/v1/embeddings`; Ai2.pm reads both that response shape and Ollama's
# `/api/embed` shape, so no proxy process is needed.
#
# The decisions that matter:
#   adopt   a supervisor killed with SIGKILL leaves its server behind. Before
#           spawning, `/health` is asked on the port: an answering server is
#           adopted, not duplicated, and the supervisor spawns only after it
#           stops answering.
#   lock    an flock on ~/.president/embed.lock. A second supervisor says one
#           sentence and exits 1.
#   backoff 1, 2, 5, 10, 30 seconds, indexed by consecutive quick failures. A
#           server that ran for LONG_RUN seconds is treated as healthy.
#   status  ~/.president/embed.json, written atomically after every start and
#           exit, so --status never reads half a file.
#   signals TERM and INT stop the child (TERM, then KILL after a grace), reap
#           it, and unlink the status file. A clean stop leaves no server behind.
package Embed;

use strict;
use warnings;

use Fcntl qw(:flock);
use File::Path qw(make_path);
use HTTP::Tiny;
use JSON::PP ();
use POSIX qw(WNOHANG);
use Time::HiRes qw(sleep time);

my @RESTART_DELAYS = (1, 2, 5, 10, 30);
my $LONG_RUN       = 30;
my $MISSING_RETRY  = 30;
my $STOP_GRACE     = 5;
my $POLL           = 0.5;
my $START_WAIT     = 15;
my $DEFAULT_PORT   = 11435;

sub home_dir {
	my $home = $ENV{'HOME'};
	return $home if defined $home && length $home;
	my $passwd = eval { (getpwuid($<))[7] };
	return $passwd if defined $passwd && length $passwd;
	return '.';
}

sub data_dir {
	my $dir = $ENV{'JAWNOS_DATA_DIR'};
	return $dir if defined $dir && length $dir;
	return &home_dir() . '/.president';
}

sub root_dir {
	my $dir = $ENV{'JAWNOS_EMBED_ROOT'};
	return $dir if defined $dir && length $dir;
	return &home_dir() . '/llama';
}

sub server_path {
	my $path = $ENV{'JAWNOS_EMBED_SERVER'};
	return $path if defined $path && length $path;
	return &root_dir() . '/llama-server';
}

sub model_path {
	my $path = $ENV{'JAWNOS_EMBED_MODEL'};
	return $path if defined $path && length $path;
	return &root_dir() . '/nomic.gguf';
}

sub status_path {
	return &data_dir() . '/embed.json';
}

sub lock_path {
	return &data_dir() . '/embed.lock';
}

# The server is usable when its binary can run and its model can be read.
sub ready {
	my $server = &server_path();
	my $model = &model_path();
	return (-x $server && -r $model && -s $model) ? 1 : 0;
}

# The local endpoint this supervisor serves. A configured URL is local only
# when it is a loopback `/v1/embeddings` endpoint; a hub or Ollama `/api/embed`
# URL keeps the existing path.
sub port_from_url {
	my ($url) = @_;
	return $DEFAULT_PORT unless defined $url && length $url;
	return $1 if $url =~ m{^http://(?:localhost|127\.0\.0\.1|\[::1\]):(\d+)/v1/embeddings/?$}i;
	return $DEFAULT_PORT;
}

sub wanted {
	my ($url, $is_ready) = @_;
	return 0 unless $is_ready;
	return 0 unless defined $url && length $url;
	return ($url =~ m{^http://(?:localhost|127\.0\.0\.1|\[::1\]):(\d+)/v1/embeddings/?$}i) ? 1 : 0;
}

sub status_read {
	my $path = &status_path();
	return {} unless -f $path;
	open(my $fh, '<', $path) or return {};
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $decoded = eval { JSON::PP->new->utf8->decode($raw // '') };
	return ref $decoded eq 'HASH' ? $decoded : {};
}

sub status_write {
	my (%value) = @_;
	my $path = &status_path();
	make_path(&data_dir()) unless -d &data_dir();
	$value{'at'} = 0 + sprintf('%.3f', time());
	my $json = JSON::PP->new->canonical->utf8->encode(\%value);
	my $tmp = $path . '.' . $$;
	open(my $fh, '>', $tmp) or return 0;
	print {$fh} $json;
	close $fh;
	return rename($tmp, $path) ? 1 : 0;
}

sub status_clear {
	my $path = &status_path();
	unlink $path if -e $path;
	return;
}

sub health {
	my ($port) = @_;
	$port = $DEFAULT_PORT unless defined $port && $port > 0;
	my $http = HTTP::Tiny->new(timeout => 2);
	my $res = eval { $http->get("http://127.0.0.1:$port/health") };
	return 0 unless ref $res eq 'HASH' && $res->{'success'};
	return (($res->{'content'} // '') =~ /"status"\s*:\s*"ok"/) ? 1 : 0;
}

sub child_alive {
	my ($pid) = @_;
	return 0 unless defined $pid && $pid > 0;
	return kill(0, $pid) ? 1 : 0;
}

sub spawn {
	my (%opt) = @_;
	my $server = $opt{'server'} // &server_path();
	my $model = $opt{'model'} // &model_path();
	my $port = $opt{'port'} // $DEFAULT_PORT;
	my $threads = $opt{'threads'} // 4;
	my $ctx = $opt{'ctx'} // 2048;
	my $batch = $opt{'batch'} // 2048;
	my $log = &data_dir() . '/embed-server.log';
	make_path(&data_dir()) unless -d &data_dir();
	my $pid = fork();
	return undef unless defined $pid;
	if (!$pid) {
		open(STDOUT, '>>', $log);
		open(STDERR, '>&', \*STDOUT);
		exec($server,
			'--embedding', '--host', '127.0.0.1', '--port', $port,
			'-m', $model, '-t', $threads, '-c', $ctx,
			'-b', $batch, '-ub', $batch, '--no-webui');
		exit 127;
	}
	return $pid;
}

sub stop_child {
	my ($pid) = @_;
	return unless defined $pid && $pid > 0;
	kill('TERM', $pid);
	my $deadline = time() + $STOP_GRACE;
	while (time() < $deadline) {
		return if waitpid($pid, WNOHANG) == $pid;
		sleep 0.1;
	}
	kill('KILL', $pid);
	waitpid($pid, 0);
	return;
}

sub usage {
	return <<'USAGE';
Usage: perl perl/Embed.pl [options]
   or: perl perl/Embed.pl --status
   or: perl perl/Embed.pl --check

Keeps this machine's one local llama.cpp embedding server running. The server
listens on loopback only and is used when the embedding URL is a local
`/v1/embeddings` endpoint. A missing binary or model is reported once and the
configured Ollama or hub endpoint remains the fallback.

Options:
  --root PATH      directory holding llama-server and nomic.gguf (default ~/llama)
  --server PATH    llama-server binary (default <root>/llama-server)
  --model PATH     GGUF model (default <root>/nomic.gguf)
  --port N         loopback port (default 11435)
  --threads N      CPU threads (default 4)
  --ctx N          context per slot (default 2048)
  --batch N        logical and physical batch (default 2048)
  --status         print ~/.president/embed.json and exit
  --check          exit 0 while the supervisor and server are alive, 1 otherwise
  --help           this text
USAGE
}

sub main {
	my @argv = @_ ? @_ : @ARGV;
	my %opt;
	while (@argv) {
		my $arg = shift @argv;
		last if $arg eq '--';
		if ($arg eq '--status') { $opt{'status'} = 1; next }
		if ($arg eq '--check') { $opt{'check'} = 1; next }
		if ($arg eq '--help' || $arg eq '-h') { print &usage(); return 0 }
		if ($arg =~ /^--(root|server|model|port|threads|ctx|batch)(?:=(.*))?$/) {
			my $key = $1;
			my $val = defined $2 ? $2 : shift(@argv);
			$opt{$key} = $val;
			next;
		}
		print STDERR "Embed: unknown option $arg\n";
		return 2;
	}
	$ENV{'JAWNOS_EMBED_ROOT'} = $opt{'root'} if defined $opt{'root'};
	$ENV{'JAWNOS_EMBED_SERVER'} = $opt{'server'} if defined $opt{'server'};
	$ENV{'JAWNOS_EMBED_MODEL'} = $opt{'model'} if defined $opt{'model'};

	if ($opt{'status'}) {
		my $status = &status_read();
		print JSON::PP->new->canonical->utf8->encode($status), "\n";
		return 0;
	}
	if ($opt{'check'}) {
		my $status = &status_read();
		my $ok = $status->{'ok'} ? 1 : 0;
		$ok = &health($status->{'port'} // $DEFAULT_PORT) if $ok && $status->{'adopted'};
		$ok = &child_alive($status->{'pid'}) if $ok && !$status->{'adopted'};
		return $ok ? 0 : 1;
	}

	my $port = $opt{'port'} // $DEFAULT_PORT;
	my $threads = $opt{'threads'} // 4;
	my $ctx = $opt{'ctx'} // 2048;
	my $batch = $opt{'batch'} // 2048;
	my $data = &data_dir();
	make_path($data) unless -d $data;
	my $lock;
	open($lock, '>>', &lock_path()) or do {
		print STDERR 'Embed: cannot open lock: ' . $! . "\n";
		return 1;
	};
	unless (flock($lock, LOCK_EX | LOCK_NB)) {
		print STDERR "Embed: another supervisor owns this machine\n";
		return 1;
	}

	my $stop = 0;
	local $SIG{'TERM'} = sub { $stop = 1 };
	local $SIG{'INT'}  = sub { $stop = 1 };

	my $child;
	my $adopted = 0;
	my $started_at = 0;
	my $delay = 0;
	while (!$stop) {
		if (!$child && !$adopted) {
			unless (&ready()) {
				&status_write(ok => 0, error => 'llama-server or nomic.gguf is missing',
					server => &server_path(), model => &model_path(), port => $port);
				sleep $MISSING_RETRY;
				next;
			}
			if (&health($port)) {
				$adopted = 1;
				&status_write(ok => 1, adopted => 1, port => $port);
			} else {
				$child = &spawn(
					server => &server_path(), model => &model_path(),
					port => $port, threads => $threads, ctx => $ctx, batch => $batch,
				);
				unless ($child) {
					&status_write(ok => 0, error => 'llama-server could not be started', port => $port);
					sleep($RESTART_DELAYS[$delay] // 30);
					$delay = $delay < $#RESTART_DELAYS ? $delay + 1 : $delay;
					next;
				}
				my $up = 0;
				my $deadline = time() + $START_WAIT;
				while (!$stop && time() < $deadline) {
					if (&health($port)) { $up = 1; last }
					last if waitpid($child, WNOHANG) == $child;
					sleep 0.25;
				}
				if ($up) {
					$started_at = time();
					$delay = 0;
					&status_write(ok => 1, pid => $child, adopted => 0,
						port => $port, model => &model_path(), server => &server_path());
				} else {
					&stop_child($child);
					$child = undef;
					&status_write(ok => 0, error => 'llama-server did not answer /health', port => $port);
					sleep($RESTART_DELAYS[$delay] // 30);
					$delay = $delay < $#RESTART_DELAYS ? $delay + 1 : $delay;
					next;
				}
			}
		}
		if ($adopted) {
			unless (&health($port)) {
				$adopted = 0;
				&status_write(ok => 0, adopted => 0, port => $port);
			} else {
				sleep $POLL;
				next;
			}
		}
		if ($child) {
			my $reaped = waitpid($child, WNOHANG);
			if ($reaped == $child) {
				my $ran = time() - $started_at;
				$child = undef;
				&status_write(ok => 0, error => 'llama-server exited', port => $port);
				if ($ran < $LONG_RUN) {
					sleep($RESTART_DELAYS[$delay] // 30);
					$delay = $delay < $#RESTART_DELAYS ? $delay + 1 : $delay;
				} else {
					$delay = 0;
				}
				next;
			}
			sleep $POLL;
		}
	}
	&stop_child($child) if $child;
	&status_clear();
	close $lock;
	return 0;
}

main() if !caller && defined $0 && $0 eq __FILE__;
1;
