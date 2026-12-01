# tests-for: jt/jt_07_lorawan_house_net.ino lib/JawnOS/Manager/Part32.pm lib/JawnOS/Manager/Part31.pm
# covers:    LoRaWAN reliability on the deck and in the panel. An uplink is one
#            frame: the old while/offset chunk loop is gone, so a second chunk
#            cannot trip the duty-cycle window, and a message over the frame
#            limit is refused whole ("too long") rather than truncated mid
#            UTF-8. A confirmed frame that draws no downlink (rx <= 0) is
#            reported as "no ACK", not success. CSMA is enabled for the shared
#            433 MHz band. The session and nonces buffers persist to FFat and
#            restore before activateOTAA, so a warm boot skips the join. The
#            webhook URL is built from a reachable public base, not the panel's
#            loopback address. The panel's send propagates the deck's verdict.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $jt_house  = read_file("$root/jt/jt_07_lorawan_house_net.ino");
my $part32    = read_file("$root/lib/JawnOS/Manager/Part32.pm");
my $part31    = read_file("$root/lib/JawnOS/Manager/Part31.pm");

# --- 1. one uplink per message: no chunk loop, one sendReceive -------------
unlike($jt_house, qr/while\s*\(\s*offset\s*<\s*total\s*\)/,
	'lorawanSend no longer loops over payload chunks');
unlike($jt_house, qr/text\.substring\(offset/,
	'and no longer cuts the message into substrings');
my $calls = () = $jt_house =~ /->sendReceive\(/g;
is($calls, 1, 'exactly one sendReceive call carries the whole message');
like($jt_house, qr/int16_t rx = lorawanNode->sendReceive\(/,
	'the receive window is captured as rx');

# --- 2. a too-long message is refused, not truncated ----------------------
like($jt_house, qr/if \(total > \(int\)maxLen\) \{/,
	'the length is checked against the frame limit before sending');
like($jt_house, qr/lorawan_last_result = "too_long";/,
	'an over-long message records too_long');
like($jt_house, qr/message too long: /,
	'and an explanatory error');
like($jt_house, qr/RADIOLIB_ERR_PACKET_TOO_LONG/,
	'returning a negative packet-too-long sentinel');

# --- 3. honest ACK: confirmed + rx <= 0 is "no ACK", not success -----------
like($jt_house, qr/if \(confirmed && rx <= 0\)/,
	'a confirmed frame with no downlink is detected');
like($jt_house, qr/lorawan_last_error = "no ACK";/,
	'and reported as no ACK');
like($jt_house, qr/lorawan_last_result = "no_ack";/,
	'with a machine-readable no_ack result');
# An unconfirmed frame with no downlink is still success: the no-ACK branch is
# guarded by `confirmed`, and the happy path returns ERR_NONE.
like($jt_house, qr/lorawan_last_result = "ok";\s*\n\s*lorawan_last_error = "";\s*\n\s*return RADIOLIB_ERR_NONE;/,
	'an unconfirmed frame with no downlink still returns success');

# --- 4. CSMA is enabled on the shared band --------------------------------
like($jt_house, qr/setCSMA\(true, 4, 2\)/,
	'CSMA is enabled with the requested hops and backoff');
like($jt_house, qr/setDutyCycle\(true\)/,
	'the duty cycle stays on');
like($jt_house, qr/setADR\(true\)/,
	'and ADR stays on');

# --- 5. session persistence to FFat, restored before activation -----------
like($jt_house, qr{/jawn/lorawan\.session}, 'the session buffer has a fixed FFat path');
like($jt_house, qr{/jawn/lorawan\.nonces},  'and the nonces buffer its own');
like($jt_house, qr/getBufferSession\(\)/, 'the session is read back with getBufferSession');
like($jt_house, qr/setBufferSession\(/,   'and restored with setBufferSession');
like($jt_house, qr/getBufferNonces\(\)/,  'the nonces are read back with getBufferNonces');
like($jt_house, qr/setBufferNonces\(/,    'and restored with setBufferNonces');
like($jt_house, qr/RADIOLIB_LORAWAN_SESSION_BUF_SIZE/, 'the session size is the library constant');
like($jt_house, qr/RADIOLIB_LORAWAN_NONCES_BUF_SIZE/,  'the nonces size is the library constant');
# Load happens after beginOTAA and before the first setDutyCycle/setADR call.
my $begin_at = index($jt_house, 'beginOTAA(');
my $load_at  = index($jt_house, 'lorawanLoadSession();');
my $duty_at  = index($jt_house, 'setDutyCycle(true)');
ok($begin_at >= 0 && $load_at > $begin_at && $duty_at > $load_at,
	'the saved session is loaded after beginOTAA and before activation setup');
# Save happens on join and after a sent frame.
my $join_save = () = $jt_house =~ /lorawanSaveSession\(\);/g;
cmp_ok($join_save, '>=', 2, 'the session is saved on join and after each send');
# Every FFat read guards for a missing/short file.
like($jt_house, qr/!FFat\.exists\(path\)/, 'a missing session file falls back to a fresh join');
like($jt_house, qr/\(size_t\)f\.size\(\) == want/, 'and a wrong-sized file is rejected too');

# --- 6. the status carries the result -------------------------------------
like($jt_house, qr/st\["last_result"\] = lorawan_last_result;/, 'lorawanStatusJson surfaces last_result');
like($jt_house, qr/st\["error"\] = lorawan_last_error;/, 'and keeps the error text');

# --- 7. the webhook URL is reachable, not the panel's own host -------------
unlike($part31, qr/url_for\('\/watch\/lorawan'\)/, 'the webhook no longer uses url_for to the panel');
unlike($part31, qr/->to_abs->to_string/, 'and no longer resolves to an absolute panel address');
like($part31, qr/&subs::pay_public_base\(\$c\)/, 'it is built from the public base helper');
like($part31, qr{\$base \. '/watch/lorawan'}, 'pointing /watch/lorawan at the public base');

# --- 8. the panel propagates the deck's verdict ---------------------------
like($part32, qr/sub lorawan_send_text/, 'lorawan_send_text exists');
like($part32, qr/ref \$sent eq 'HASH' && \$sent->\{'ok'\}/, 'it inspects the deck call wrapper');
like($part32, qr/unless \( ref \$res eq 'HASH' && \$res->\{'ok'\} \)/,
	'and the deck result inside it');
like($part32, qr/\$res->\{'error'\}/, 'a deck error is carried back to the caller');
like($part32, qr/ok => 0,\s*\n\s*error => "\$why",/, 'returning ok => 0 with that error');

done_testing();
