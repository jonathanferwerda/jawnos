# tests-for: desktop/jawnos_desktop/jawn_web_shell.py desktop/jawnos_desktop/engine.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/bridge.py desktop/jawnos-desktop desktop/tests/test_jawn_web_shell.py
# covers:    the jawn-web desktop shell adapter (job 00000248): the staged
#            jawn-web host view, the loopback Manager proxy carrying the ticket
#            login session, the injected house bridge (app key/signing, Browse,
#            RTC sidecar, media state, native windows/apps), the capability
#            floor with the section 4 degradations, and the launcher dispatch.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $adapter_path = "$root/desktop/jawnos_desktop/jawn_web_shell.py";
my $test_path = "$root/desktop/tests/test_jawn_web_shell.py";
my $launcher = "$root/desktop/jawnos-desktop";
my $doc = "$root/docs/webengine-interface.md";

ok(-f $adapter_path, 'the jawn-web desktop shell adapter exists');
my $adapter = read_file($adapter_path);
for my $needle (
    'def main',
    'class Shell',
    'class BridgeActions',
    'def login_session',
    'def inject_head',
    'def capability_js',
    'def degrade_js',
    'class _ProxyHandler',
    'BRIDGE_PREFIX',
    '--first-party',
    'WAYLAND_DISPLAY',
    'window.webkit.messageHandlers',
    'app_pubkey',
    'app_sign',
    'rtc_sidecar',
    'sway_windows',
    'page_windows',
) {
    like($adapter, qr/\Q$needle\E/, "the adapter provides $needle");
}

my $launch = read_file($launcher);
like($launch, qr/def _jawn_web_available/, 'the launcher probes the jawn-web host');
like($launch, qr/from jawnos_desktop\.jawn_web_shell import main/, 'and dispatches to the adapter');
unlike($adapter, qr/width=args\.width|height=args\.height/, 'main passes resolved dimensions, not unset CLI defaults');
like($adapter, qr/width=width, height=height/, 'and the Shell receives the saved/resolved size');

ok(-f $test_path, 'the adapter python test exists');
my $tests = read_file($test_path);
like($tests, qr/def test_proxy_bridge_endpoint_answers_and_refuses_wrong_token/,
    'the tests cover the bridge endpoint');
like($tests, qr/def test_proxy_forwards_authenticated_get_and_rewrites_location/,
    'and the authenticated proxy and Location rewrite');
like($tests, qr/def test_capability_record_publishes_the_honest_floor_and_withdraws_shims/,
    'and the capability floor with the section 4 shim withdrawal');

like($adapter, qr/def refresh_session\(self\):/,
    'the shell can re-mint its Manager session after an upstream 401 (00000966)');
like($adapter, qr/if status == 401 and not refreshed and shell\.refresh_session\(\):/,
    'and the proxy retries a 401 once with the refreshed session');

my $py = `cd "$root" && python3 -m unittest discover -s desktop/tests -p 'test_jawn_web_shell.py' 2>&1`;
is($? >> 8, 0, 'the jawn-web desktop shell python tests pass') or diag($py);
like($py, qr/OK/, 'the adapter unittest ran');

# The declared floor and the degraded shims are visible to the page.
my $caps = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop import jawn_web_shell as s; js = s.capability_js(); print(\"kind\" if chr(34)+\"kind\"+chr(34)+\": \"+chr(34)+\"jawn-web\"+chr(34) in js else \"missing\", \"RTCPeerConnection = undefined\" in js, \"/__jawn_bridge/tok\" in s.bridge_shim_js(\"tok\"))' 2>&1`;
like($caps, qr/^kind True True\s*$/m, 'the injected page carries the floor, the degradation and the bridge shim');

like(read_file($doc), qr/jawn-web desktop shell adapter/,
    'the webengine interface note records the adapter');

done_testing();
