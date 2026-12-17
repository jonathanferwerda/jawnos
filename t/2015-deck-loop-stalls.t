# tests-for: jt/jt_04_gps_wifi_helpers.ino jt/jt_05_loop.ino
# covers:    The deck's loop must not block for seconds on background work. Two
#            paths did: the wss control-socket dial (a 2 s connect plus a 3 s TLS
#            handshake, retried every 30 s on the loop - a freeze the person
#            felt while the room was on screen), and the missing-GPS warning,
#            which slept a full second on EVERY pass, so a deck whose module
#            never answered ran at one frame per second. A dial now retries only
#            while the panel is dark, with a backoff capped at five minutes, and
#            the missing module is reported once by the bounded bring-up.
#            The radio's power save follows the panel too: with modem sleep on,
#            the deck answered an idle request in 55 ms on average (2 ms was the
#            link's floor) and a light nap ate the SYN for a 1-4 s TCP retry.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt_loop = read_file("$root/jt/jt_05_loop.ino");
my $jt_net  = read_file("$root/jt/jt_04_gps_wifi_helpers.ino");

# --- the wss dial no longer runs on the loop every half minute ---------------
unlike($jt_loop, qr/millis\(\) - ws_retry_at > 30000/,
	'the control socket is not redialled every 30 s on the loop');
like($jt_loop, qr/screenAsleep && millis\(\) - ws_retry_at > ws_backoff/,
	'a retry waits for the panel to be dark, like the GPS probe');
like($jt_loop, qr/tauth_connect_pending \|\| \(screenAsleep/,
	'an explicit request still dials at once');
like($jt_loop, qr/ws_backoff \*= 2;/, 'a listener that keeps refusing is backed off');
like($jt_loop, qr/ws_backoff < 300000/, 'and the backoff is capped at five minutes');
like($jt_loop, qr/ws_connected\) \{\s*\n\s*ws_backoff = 30000;/,
	'a good dial resets the backoff');
like($jt_loop, qr/setConnectionTimeout\(2000\)|2 s \+ 3 s/,
	'the reason the dial cannot be on the loop is recorded');

# --- a missing GPS costs nothing per pass ------------------------------------
unlike($jt_loop, qr/charsProcessed\(\) < 10/,
	'the missing-GPS warning is not re-evaluated every pass');
my ($gps_block) = $jt_loop =~ /(if \(gps_enabled && !gpsReady[\s\S]{0,300}?GPS_MAX_ATTEMPTS[\s\S]{0,300}?\n    \})/;
ok($gps_block, 'the bounded GPS bring-up is still there');
unlike($jt_loop, qr/charsProcessed[\s\S]{0,120}?delay\(1000\)/,
	'no per-pass one-second sleep follows a GPS check');

# --- the radio's power save follows the panel ---------------------------------
like($jt_net, qr/static void deck_wifi_sleep\(bool quiet\) \{\s*\n\s*if \(quiet == wifi_ps_quiet\) \{ return; \}/,
	'a request for the power-save state it already has costs one compare');
like($jt_net, qr/WiFi\.setSleep\(quiet \? WIFI_PS_NONE : WIFI_PS_MIN_MODEM\);/, 'lit panel: no modem sleep; dark panel: modem sleep');
like($jt_loop, qr/deck_wifi_sleep\(!screenAsleep\);/, 'the loop keeps that state in step with the panel');
my $ps_calls = () = $jt_loop =~ /deck_wifi_sleep\(/g;
is($ps_calls, 1, 'one call per pass, right after the sleep/wake transition');

done_testing();
