# tests-for: public/js/manager/studio/21_video_engine.js
# covers:    The broadcast viewer surviving a plan rebind: the bounded backoff
#            list and its delay function, the attempts/timer/user-stop state,
#            the ok:0-only text guard, the reconnect on close/error, the reset
#            on a painted frame, the user stop, and the engine stop/teardown
#            hook that ends the loop with the preview.

use strict;
use warnings;

use FindBin;
use Test::More;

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

my $engine = slurp("$root/public/js/manager/studio/21_video_engine.js");
ok(length $engine, 'the broadcast viewer script is read');

# --- the bounded backoff -----------------------------------------------------
like($engine, qr/var studioVideoBroadcastRetryDelays = \[300, 600, 1200, 2400, 4000\];/,
	'the retry delays are one bounded list');
my ($delays) = $engine =~ /var studioVideoBroadcastRetryDelays = (\[[^\]]*\]);/;
is($delays, '[300, 600, 1200, 2400, 4000]',
	'the backoff schedule is 300, 600, 1200, 2400, then 4000 ms');

like($engine, qr/function studioVideoBroadcastRetryDelay\(attempt\) \{/,
	'a pure delay function picks the next wait');
like($engine, qr/if \(attempt >= delays\.length\) \{ return 0; \}/,
	'an exhausted schedule returns 0 so the caller stops');
like($engine, qr/return delays\[attempt\];/,
	'and a live attempt returns its delay');

# --- the reconnect state -----------------------------------------------------
like($engine, qr/var studioVideoBroadcastAttempts = 0;/,
	'the attempt count starts at zero');
like($engine, qr/var studioVideoBroadcastRetryTimer = null;/,
	'the retry timer starts clear');
like($engine, qr/var studioVideoBroadcastUserStopped = false;/,
	'a user stop is tracked separately from a reconnect');

# --- start keeps its contract, a reconnect is not a new start ----------------
like($engine, qr/function studioVideoBroadcastStart\(options\) \{/,
	'start takes an options object');
like($engine, qr/var reconnect = !!\(options && options\.reconnect\);/,
	'and reads the reconnect flag');
like($engine, qr/if \(!reconnect\) \{\n\t\t\/\/ A fresh user start[^\n]*\n\t\t\/\/ keeps them[^\n]*\n\t\tstudioVideoBroadcastUserStopped = false;/,
	'only a user start clears the user-stop flag');
like($engine, qr/return studioVideoBroadcastStart\(\);/,
	'the toggle still starts with no options');
like($engine, qr/if \(studioVideoBroadcastSocket\) \{ return true; \}/,
	'a retry never opens a second socket');
my ($start_head) = $engine =~ /(function studioVideoBroadcastStart\(options\)[\s\S]*?if \(!reconnect\) \{)/;
like($start_head || '', qr/studioVideoBroadcastMjpegSeq = -1;/,
	'every new viewer socket resets the MJPEG sequence, so a re-planned sink starting at zero is not dropped');

# --- only an explicit ok:0 is the relay's error ------------------------------
like($engine, qr/if \(reply && reply\.ok === 0\) \{/,
	'only an explicit ok:0 is treated as an error');
unlike($engine, qr/reply && !reply\.ok/,
	'a generic falsy text frame no longer closes the viewer');

# --- a close or a dial error schedules the next attempt ----------------------
like($engine, qr/function studioVideoBroadcastDrop\(lastError\) \{[\s\S]*?return studioVideoBroadcastRetry\(lastError\);/,
	'dropping an attempt hands its error to the retry');
like($engine, qr/socket\.onclose = function \(\) \{\n\t\tif \(studioVideoBroadcastSeq !== seq \|\| studioVideoBroadcastSocket !== socket\) \{ return; \}\n\t\tstudioVideoBroadcastDrop\('The video broadcast stopped'\);/,
	'a socket close schedules a reconnect');
like($engine, qr/socket\.onerror = function \(\) \{\n\t\tif \(studioVideoBroadcastSeq !== seq \|\| studioVideoBroadcastSocket !== socket\) \{ return; \}\n\t\tstudioVideoBroadcastDrop\('The video broadcast is not available here'\);/,
	'a dial error schedules a reconnect too');
like($engine, qr/if \(studioVideoBroadcastUserStopped \|\| !studioVideoEngineRunning\) \{/,
	'a user stop or a stopped preview ends the loop');
like($engine, qr/studioVideoBroadcastRetryTimer = setTimeout\(function \(\) \{[\s\S]*?studioVideoBroadcastStart\(\{ reconnect: true \}\);/,
	'the timer re-dials the program route as a reconnect');
like($engine, qr/Reconnecting the video broadcast/,
	'the viewer says it is reconnecting');

# --- a frame clears the backoff ---------------------------------------------
like($engine, qr/studioVideoBroadcastFrames\+\+;\n\t\/\/ A painted frame[\s\S]*?studioVideoBroadcastAttempts = 0;\n\tstudioVideoBroadcastRetryClear\(\);\n\tstudioVideoBroadcastStatus\(''\);/,
	'a painted frame resets the attempts, clears the timer and the status');

# --- a user stop never retries ----------------------------------------------
like($engine, qr/function studioVideoBroadcastStop\(\) \{\n\tstudioVideoBroadcastUserStopped = true;\n\tstudioVideoBroadcastAttempts = 0;\n\tstudioVideoBroadcastRetryClear\(\);/,
	'stop marks a user stop and forgets the backoff');
like($engine, qr/function studioVideoBroadcastStop\(\) \{[\s\S]*?studioVideoBroadcastShow\(false\)/,
	'and still hides the viewer');

# --- a stopped preview stops the viewer -------------------------------------
like($engine, qr/function studioVideoEngineTeardown\(\) \{[\s\S]*?if \(typeof studioVideoBroadcastStop === 'function'\) \{ studioVideoBroadcastStop\(\); \}/,
	'teardown stops the viewer when the preview is gone');
like($engine, qr/function studioVideoEngineStop\(\) \{[\s\S]*?if \(typeof studioVideoBroadcastStop === 'function'\) \{ studioVideoBroadcastStop\(\); \}/,
	'an engine stop stops the viewer too');

# --- the existing contract is kept ------------------------------------------
like($engine, qr/var studioVideoBroadcastFrames = 0;/, 'the frame counter is kept');
like($engine, qr/button\.attr\('aria-pressed', running \? 'true' : 'false'\);/,
	'the aria-pressed button behaviour is kept');

done_testing();
