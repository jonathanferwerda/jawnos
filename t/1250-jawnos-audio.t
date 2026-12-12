# tests-for: desktop/wayland/jawnos-audio desktop/wayland/jawnos-session
# covers:    The session's sound-server guard: the house view is Chromium and
#            needs a Pulse socket, so a reachable pipewire-pulse is accepted, a
#            machine with no daemon is reported instead of silently muted, and
#            the session starts the daemons the packages install when the
#            session itself did not.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use IO::Socket::UNIX;

my $root = "$FindBin::Bin/..";
my $helper = "$root/desktop/wayland/jawnos-audio";
my $session = read_file("$root/desktop/wayland/jawnos-session");

ok(-x $helper, 'the audio helper is executable');
like($session, qr/jawnos-audio/,
	'the session runs the audio helper before opening the view');
like(read_file($helper), qr/pipewire-pulse/,
	'the helper names the Pulse server Chromium needs');

my $tmp = tempdir(CLEANUP => 1);
my $empty = "$tmp/empty";
make_path($empty);

sub script {
	my ($path, $body) = @_;
	write_file($path, "#!/bin/sh\n$body\n");
	chmod 0755, $path;
}

# Run the helper with just the environment the case needs; capture stderr so a
# failure can be read rather than printed over the test output.
sub run_helper {
	my (%env) = @_;
	my $err = "$tmp/stderr-" . $env{'CASE'};
	local $ENV{XDG_RUNTIME_DIR} = $env{'XDG_RUNTIME_DIR'};
	local $ENV{PATH} = $env{'PATH'};
	my $rc = system("$helper >/dev/null 2>$err");
	# read_file is a list in list context: force a scalar, or the hash gets one
	# key per stderr line and only the first line survives as `err`.
	my $msg = '';
	if (-e $err) {
		$msg = read_file($err);
		$msg = '' unless defined $msg;    # an empty file reads as undef
	}
	return { rc => ($? >> 8), err => $msg };
}

# --- a reachable Pulse socket is accepted and nothing is started -------------
{
	my $run = "$tmp/live";
	make_path("$run/pulse");
	my $sock = IO::Socket::UNIX->new(
		Type => SOCK_STREAM, Local => "$run/pulse/native", Listen => 1);
	ok($sock, 'a listening Pulse socket was made');

	my $r = run_helper(
		CASE => 'live', XDG_RUNTIME_DIR => $run, PATH => $empty);
	is($r->{rc}, 0, 'a reachable Pulse server needs no start');
	is($r->{err}, '', 'and says nothing');
	close $sock if $sock;
}

# --- no server and no daemon is a loud failure, not silence -----------------
{
	my $run = "$tmp/absent";
	make_path($run);
	my $r = run_helper(
		CASE => 'absent', XDG_RUNTIME_DIR => $run, PATH => $empty);
	is($r->{rc}, 1, 'no Pulse server and no daemon is a failure');
	like($r->{err}, qr/pipewire-pulse/,
		'and the warning names the package that provides the Pulse server');
	like($r->{err}, qr/silent/, 'and says the view will be silent');
}

# --- the daemons packaged for the session are started when present ----------
{
	my $run = "$tmp/start";
	make_path($run);
	my $bin = "$tmp/bin";
	make_path($bin);

	# A real systemctl must not run; the fake user session has no server.
	script("$bin/systemctl", 'exit 1');
	script("$bin/pipewire", ': > "$XDG_RUNTIME_DIR/core.started"');
	script("$bin/wireplumber", ': > "$XDG_RUNTIME_DIR/wireplumber.started"');

	# pipewire-pulse makes the socket the helper waits for, then exits.
	my $mk = "$tmp/make-pulse-socket";
	write_file($mk, <<'PERL');
#!/usr/bin/perl
use strict;
use warnings;
use IO::Socket::UNIX;
my $dir = "$ENV{XDG_RUNTIME_DIR}/pulse";
mkdir $dir unless -d $dir;
IO::Socket::UNIX->new(
	Type => SOCK_STREAM, Local => "$dir/native", Listen => 1) or exit 1;
exit 0;
PERL
	chmod 0755, $mk;
	script("$bin/pipewire-pulse", "exec '$mk'");

	my $r = run_helper(
		CASE => 'start', XDG_RUNTIME_DIR => $run, PATH => "$bin:/usr/bin:/bin");
	is($r->{rc}, 0, 'the helper starts the packaged daemons');
	ok(-e "$run/core.started", 'pipewire is started');
	ok(-e "$run/wireplumber.started", 'wireplumber is started');
	ok(-S "$run/pulse/native", 'and the Pulse socket it waited for exists');
}

done_testing();
