# tests-for: jw/jw_03_setup.ino jw/jw_16_ir.ino jw/jw_01_globals.ino
# covers:    the manager's remote_send_http() road reaches the watch's WebServer
#            on port 3000: GET /relay carries a learned IR sequence as
#            comma-separated microseconds, hands it to the same jw_ir_send_raw()
#            the BLE "ir" message uses, and answers {"ok":1,"state":"sent","pin":2}
#            (or a named {"ok":0,"error":"..."}).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };

my $setup = $read->('jw/jw_03_setup.ino');
my $ir    = $read->('jw/jw_16_ir.ino');
my $glob  = $read->('jw/jw_01_globals.ino');
my $docs  = $read->('docs/AGENTS-firmware.md');
my $rem   = $read->('lib/JawnOS/Domain/Remotes.pm');

# --- (a) the WebServer keeps its port and gains /relay ----------------------
like($glob, qr/WebServer server\(3000\);/, 'the watch WebServer stays on port 3000');

my ($route) = $setup =~ /(server\.on\("\/relay", \[\]\(\) \{.*?\n  \}\);)/s;
ok($route, 'jawn_setup registers GET /relay');
like($route, qr/server\.arg\("component"\)/, 'the route reads component');
like($route, qr/component != "ir" && component != "irtx"/, 'ir and irtx select the blaster');
like($route, qr/server\.arg\("code"\)/, 'the route reads the raw code');
like($route, qr/server\.arg\("pin"\)/, 'it reads the requested pin');
like($route, qr/spin\.toInt\(\) != JW_IR_PIN/, 'and refuses a pin that is not the emitter');
like($route, qr/server\.arg\("when"\)/, 'it reads when');
like($route, qr/when != "now"/, 'a deferred send is refused');

# --- (b) optional auth follows the /now_me rule -----------------------------
like($route, qr/String rauth = server\.arg\("authorization"\);/,
	'the pairing token is read');
like($route, qr/authorization\.length\(\) > 0 && rauth != authorization/,
	'it is checked only when the watch already holds one');
like($route, qr/server\.send\(403, "application\/json"/, 'a wrong token is refused');

# --- (c) the exact reply shape ---------------------------------------------
like($route, qr/\\"ok\\":1,\\"state\\":\\"sent\\",\\"pin\\":/,
	'success answers ok/state/pin');
like($route, qr/String\(JW_IR_PIN\)/, 'the pin is the emitter constant');
like($route, qr/\\"ok\\":0,\\"error\\":/, 'a refusal names its error');
for my $err (qw(unauthorized bad_component bad_pin bad_when bad_code)) {
	like($route, qr/\\"$err\\"/, "the $err refusal is named");
}

# --- (d) it reuses the BLE raw sender, identically --------------------------
like($ir, qr/^bool jw_ir_send_raw\(const String &raw, uint32_t khz, int \*symbols_out, const char \*\*error\) \{/m,
	'jw_16 exposes one raw sender');
my ($send) = $ir =~ /(bool jw_ir_send_raw\(const String &raw.*?\n\})/s;
ok($send, 'the raw sender is one function');
like($send, qr/bool built = jw_ir_build_raw\(b, raw\);/, 'it parses the same raw sequence');
like($send, qr/if \(!built\)/, 'a bad sequence is refused before sending');
like($send, qr/bool ok = jw_ir_transmit\(b, khz\);/, 'and transmits through the same RMT path');
like($send, qr/"no_mem"/, 'the no_mem refusal survives');
like($send, qr/"bad_raw"/, 'the bad_raw refusal survives');
like($send, qr/"tx_failed"/, 'the tx_failed refusal survives');

like($ir, qr/ok = jw_ir_send_raw\(String\(raw\)/,
	'the BLE "ir" message also calls the shared sender');
like($route, qr/jw_ir_send_raw\(code, 38, &symbols, &error\)/,
	'and the HTTP route calls it with the same 38 kHz carrier');

# --- (e) the existing bounds still hold ------------------------------------
for my $bound (qw(JW_IR_MAX_LEGS JW_IR_MAX_FRAME_US JW_IR_MAX_SYMBOLS)) {
	like($ir, qr/#define \Q$bound\E\b/, "$bound still bounds the frame");
}
like($glob, qr/#define JW_IR_PIN\s+2\b/, 'the emitter is GPIO 2');
like($glob, qr/bool jw_ir_send_raw\(const String &raw, uint32_t khz, int \*symbols_out, const char \*\*error\);/,
	'the shared sender is declared before jw_03 uses it');

# --- (f) the manager shape this route answers -------------------------------
like($rem, qr{my \$url = 'http://' \. \$ip \. ':' \. \$port \. '/relay'},
	'the manager posts to /relay');
like($rem, qr/\. '&component=ir'/, 'with component ir');
like($rem, qr/\. '&authorization=' \. \$authorization/, 'and the pairing token');

# --- (g) the docs carry the route and its query -----------------------------
like($docs, qr{GET /relay\?component=ir&pin=2&code=},
	'the firmware notes name the exact route');
ok(index($docs, '{"ok":1,"state":"sent","pin":2}') >= 0,
	'and the exact success reply');
like($docs, qr/remote_send_http/, 'and the manager path it serves');
like($docs, qr/BLE/, 'with BLE named as the fallback');

done_testing();
