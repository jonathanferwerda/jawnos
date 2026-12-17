# tests-for: lib/JawnOS/Domain/ perl/subroutines.pl
# covers:    M1 device bridge (docs/roadmap-handoff.md): subs::device_call speaks one JSON line to the host app and returns...

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use IO::Socket::INET;
use JSON::PP;
use Time::HiRes qw(time);
use JawnOSTest;
use MIME::Base64 ();

# M1 device bridge (docs/roadmap-handoff.md): subs::device_call speaks one JSON
# line to the host app and returns its `result`; on every failure it returns
# undef so the caller can fall back to the termux command. The fake app below is
# the protocol contract, and DeviceService.java implements the same lines.

my $TOKEN = 'spike-token-123';
# A stand-in for a PNG: the point is that the bytes survive base64, not that
# they decode as an image.
my $PNG = "\x89PNG\r\n\x1a\n" . 'thumbnail-bytes';
my $dir = tempdir(CLEANUP => 1);
my $token_file = "$dir/device.token";
open(my $tf, '>', $token_file) or die $!;
print $tf "$TOKEN\n";
close $tf;
chmod 0600, $token_file;

my $listen = IO::Socket::INET->new(
	LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 8, ReuseAddr => 1,
) or die "listen: $!";
my $port = $listen->sockport;
my $pid = fork();
die "fork: $!" unless defined $pid;
if (!$pid) {
	$SIG{TERM} = sub { exit 0 };
	my $conns = 0;
	while (my $c = $listen->accept) {
		$conns++;
		my $line;
		while (defined($line = <$c>)) {
			my $req = eval { decode_json($line) } || {};
			my %reply = (id => $req->{'id'} // 0, ok => JSON::PP::false);
			if (($req->{'token'} // '') ne $TOKEN) {
				$reply{'error'} = 'denied';
			}
			elsif (($req->{'method'} // '') eq 'ping') {
				$reply{'ok'} = JSON::PP::true;
				$reply{'result'} = { app => 'fake', sdk => 36, conn => $conns };
			}
			elsif (($req->{'method'} // '') eq 'stale.reply') {
				# Another request's answer, as a shared stream hands one back.
				$reply{'id'} = ($req->{'id'} // 0) + 7;
				$reply{'ok'} = JSON::PP::true;
				$reply{'result'} = { app => 'someone else' };
			}
			elsif (($req->{'method'} // '') eq 'slow.reply') {
				# An app too busy to answer inside the caller's window.
				select(undef, undef, undef, 1.5);
				$reply{'ok'} = JSON::PP::true;
				$reply{'result'} = { app => 'late' };
			}
			elsif (($req->{'method'} // '') eq 'legacy.reply') {
				# An app old enough not to echo the request id.
				delete $reply{'id'};
				$reply{'ok'} = JSON::PP::true;
				$reply{'result'} = { app => 'legacy' };
			}
			elsif (($req->{'method'} // '') eq 'battery.status') {
				$reply{'ok'} = JSON::PP::true;
				$reply{'result'} = {
					present => 1, percentage => 42, voltage => 4300,
					temperature => 31.2, current => -350000,
					current_average => -300000, status => 'DISCHARGING',
					health => 'GOOD', plugged => 'UNPLUGGED',
				};
			}
			elsif (($req->{'method'} // '') eq 'media.thumbnail') {
				my $args = $req->{'args'} || {};
				if (($args->{'path'} // '') =~ /refuse/) {
					$reply{'error'} = 'no thumbnail';
				}
				else {
					$reply{'ok'} = JSON::PP::true;
					$reply{'result'} = {
						data => MIME::Base64::encode_base64($PNG, ''),
						width => 200, height => 150, kind => 'video',
					};
				}
			}
			else {
				$reply{'error'} = 'unknown method';
			}
			print $c encode_json(\%reply) . "\n";
		}
		close $c;
	}
	exit 0;
}
close $listen;   # the parent needs no listener of its own

$ENV{'JAWNOS_DEVICE_TOKEN'} = $token_file;
$ENV{'JAWNOS_DEVICE_BRIDGE_PORT'} = $port;
$subs::device_bridge_memo = undef;
$subs::device_bridge_sock = undef;

my $ping = subs::device_call('ping');
ok(ref $ping eq 'HASH' && ($ping->{'app'} // '') eq 'fake',
	'a bridge call returns the app result');

my $battery = subs::device_call('battery.status');
is(ref $battery, 'HASH', 'battery.status returns a hash');
is($battery->{'percentage'}, 42, 'the result carries the app numbers');

# The app can hand back a thumbnail (M3): the route asks for one before it
# spawns ffmpeg | magick, and a desktop - with no bridge - gets undef and keeps
# the pipeline.
my $thumb = subs::device_thumbnail('/some/film.mp4', 200);
ok(defined $thumb && length $thumb, 'a thumbnail comes back from the app');
is($thumb, $PNG, 'and it is the bytes the app sent, not a re-encoded copy');
is(subs::device_thumbnail('/some/refuse.mp4', 200), undef, 'a refusal falls back to the pipeline');
# A thumbnail is an optimisation: a bridge that cannot draw the file must not
# hold the request for the full call. The AVI skip lives in native_thumb_png;
# this pins the shorter bridge bound.
like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/Say.pm"),
	qr/device_call\('media\.thumbnail', \\%args, 3\)/,
	'a thumbnail bridge answer has a short bound');
is(subs::device_thumbnail('', 200), undef, 'an empty path asks nobody');

# A refusal is not a transport failure: undef now, and the bridge stays usable.
open(my $wrong, '>', $token_file) or die $!;
print $wrong "not-the-token\n";
close $wrong;
is(subs::device_call('ping'), undef, 'a wrong token is refused');

open(my $right, '>', $token_file) or die $!;
print $right "$TOKEN\n";
close $right;
ok(ref subs::device_call('ping') eq 'HASH', 'the bridge stays usable after a refusal');

is(subs::device_call('no.such.method'), undef, 'an unknown method falls back');

# A reply names the request it answers. A stream that hands back another
# request's answer must not become this call's result: the configure panel once
# drew the previous call's battery as "snapshot", and one sensor's reading under
# another sensor's key, exactly because nothing compared the ids.
is(subs::device_call('stale.reply'), undef, 'a reply for another request is refused');
ok(ref subs::device_call('ping') eq 'HASH', 'the next call opens a fresh connection and answers');
my $legacy = subs::device_call('legacy.reply');
ok(ref $legacy eq 'HASH' && ($legacy->{'app'} // '') eq 'legacy',
	'a reply without an id is still taken from an older app');

# One slow call closes its connection but must not declare the bridge dead: the
# cooldown is for a bridge that cannot be reached, not for an app that was busy.
is(subs::device_call('slow.reply', {}, 1), undef, 'a reply that misses its window is not taken');
ok(ref subs::device_call('ping', {}, 3) eq 'HASH', 'one slow call does not blank the bridge');

# A forked worker inherits the socket, and two processes reading one stream take
# each other's replies. The child must open its own: the fake app numbers its
# connections, so a reused stream shows the same number.
{
	my $parent = subs::device_call('ping');
	my $file = "$dir/child-conn";
	my $cpid = fork();
	die "fork: $!" unless defined $cpid;
	if (!$cpid) {
		my $r = subs::device_call('ping');
		if (open(my $out, '>', $file)) {
			print $out (defined $r ? ($r->{'conn'} // '?') : 'none'), "\n";
			close $out;
		}
		exit 0;
	}
	waitpid($cpid, 0);
	my $child = '';
	if (open(my $in, '<', $file)) { $child = <$in> // ''; close $in; }
	$child =~ s/\s+//g;
	isnt($child, '', 'the forked child got an answer');
	isnt($child, ($parent->{'conn'} // ''), 'a forked child opens its own connection');
	unlink $file;
}

# No bridge at all: undef, quickly, and then without even trying for a while.
kill 'TERM', $pid;
waitpid($pid, 0);
$subs::device_bridge_sock = undef;
$subs::device_bridge_memo = undef;

my $t0 = time();
is(subs::device_call('battery.status'), undef, 'no bridge returns undef');
ok(time() - $t0 < 2, 'the failure is quick');

my $memo_start = time();
is(subs::device_call('battery.status'), undef, 'the next call is refused from the memo');
ok(time() - $memo_start < 0.2, 'the memo answers without a connect');

unlink $token_file;
$subs::device_bridge_memo = undef;
is(subs::device_call('ping'), undef, 'no token file means no bridge');

# The BLE bridge client is a Perl script; Android has no /usr/bin/perl, so it
# must run through the running interpreter rather than its shebang. Launching it
# directly failed with ENOENT on the phone and the bridge never started.
{
	my $src = join "\n", map {
		open(my $fh, '<', $_) or die $!;
		local $/;
		scalar <$fh>;
	} (root() . '/perl/subroutines.pl', sort glob(root() . '/lib/JawnOS/Domain/*.pm'));
	unlike($src, qr/system\(\$client/, 'no BLE client is executed by its shebang');
	unlike($src, qr/'\|-', \$client/, 'no pipe runs the client by its shebang');
	like($src, qr/program => \$\^X, program_args => \[ \$client, 'listen' \]/, 'the listener runs the client through the current perl');
	like($src, qr/'timeout 25 ' \. &shell_quote\(\$\^X\)/, 'the scan builds its command through the current perl');
}

done_testing();
