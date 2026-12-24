# tests-for: desktop/jawnos_desktop/usage.py desktop/jawnos_desktop/sites.py desktop/jawnos_desktop/browser.py desktop/tests/test_usage_sites.py scripts/accessibility_linux.pl docs/internet-contract.md desktop/README.md
# covers:    outside-browser page accounting: the shared site key, the Sway
#            watcher's site spans, the atspi --active helper, the native
#            browser's shared helper import, and the documented contract.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $python = $ENV{'PYTHON'} || 'python3';
my $usage = read_file("$root/desktop/jawnos_desktop/usage.py");
my $sites = read_file("$root/desktop/jawnos_desktop/sites.py");
my $browser = read_file("$root/desktop/jawnos_desktop/browser.py");
my $helper = read_file("$root/scripts/accessibility_linux.pl");
my $contract = read_file("$root/docs/internet-contract.md");
my $readme = read_file("$root/desktop/README.md");

# --- the Python unit suite ---------------------------------------------------
{
	my $out = qx{cd "$root" && "$python" -m unittest discover -s desktop/tests -p 'test_usage_sites.py' 2>&1};
	my $rc = $? >> 8;
	is($rc, 0, 'the desktop site-accounting unit tests pass');
	unlike($out, qr/FAILED|ERROR/, 'the unit suite has no failures');
}

# --- shared site key ---------------------------------------------------------
like($sites, qr/^def registrable_domain/m, 'sites.py owns registrable_domain');
like($sites, qr/^MULTI_LABEL_SUFFIXES = frozenset/m, 'the public-suffix set lives with it');
like($browser, qr/from \.sites import .*registrable_domain/, 'Browse imports the shared key');
unlike($browser, qr/^def registrable_domain/m, 'Browse no longer carries a second copy');

# --- the watcher -------------------------------------------------------------
like($usage, qr/from \.sites import .*registrable_domain/, 'the watcher imports the shared key');
like($usage, qr/^SITE_KIND = "site"/m, 'the watcher names the site kind');
like($usage, qr/^SITE_SOURCE = "browser"/m, 'and the browser source');
like($usage, qr/^def is_browser_app/m, 'it recognises a browser app id');
like($usage, qr/^def probe_active_site/m, 'it can read the focused browser URL');
like($usage, qr/scripts.*accessibility_linux\.pl/s, 'through the Linux accessibility helper');
like($usage, qr/--active/, 'in its active mode');
like($usage, qr/def _sync_site_locked/, 'it keeps a separate site span');
like($usage, qr/registrable_domain\(url\)/, 'the site span is keyed by domain');
like($usage, qr/"kind": SITE_KIND/, 'the queued site row carries its kind');
like($usage, qr/--no-sites/, 'site probing can be switched off');
like($usage, qr/--site-timeout/, 'the probe timeout is configurable');
like($usage, qr/^def focused_detail_from_x11/m, 'the watcher can read X11 focus');
like($usage, qr/_NET_ACTIVE_WINDOW/, 'from the EWMH active window');
like($usage, qr/WM_CLASS/, 'and the window class');
like($usage, qr/xprop/, 'using xprop');
like($usage, qr/^def resolve_source/m, 'it chooses the compositor, Sway or X11');
like($usage, qr/^def focused_detail_from_compositor/m,
	'and reads the focused window from the JawnOS compositor');
like($usage, qr/^def focused_row_visible\(row\):/m,
	'ignoring hidden, minimized and unmapped rows');
like($usage, qr/^def focused_detail_from_list\(res\):/m,
	'through a pure list-response helper');
like($usage, qr/focused_row_visible\(row\)/, 'that filters focused rows');
like($usage, qr/^    def _run_compositor\(self\):/m,
	'with a compositor polling loop');
like($usage, qr/choices=\("auto", "sway", "x11", "compositor"\)/,
	'and a --source compositor choice');
like($usage, qr/--source/, 'and the source can be forced');
like($usage, qr/^def stop_process\(proc, timeout=2\.0\):/m,
	'the watcher stops and reaps its swaymsg subscriber');
like($usage, qr/^\s+stop_process\(proc\)$/m,
	'and uses the helper in its subscribe loop');
like($usage, qr/^def code_stamp/m, 'it stamps the files it runs');
like($usage, qr/def _check_restart/, 'and checks the stamp after a flush');
like($usage, qr/RESTART_EXIT/, 'asking main for a re-exec');
like($usage, qr/os\.execv/, 'which main performs');
like($usage, qr/^LOCKED_EXIT = 3$/m, 'a second watcher exits without a restart');
like($usage, qr/^NO_SOURCE_EXIT = 4$/m, 'and a login with no focus source exits without one');

# --- the helper --------------------------------------------------------------
like($helper, qr/'active'\s*=>\s*\\\$opt_active/, 'the helper accepts --active');
like($helper, qr/^sub perform_active/m, 'and has an active read');
like($helper, qr/^sub url_from_tree/m, 'that extracts the address bar');
like($helper, qr/address.*search bar|address and search bar/i, 'from the cross-browser address bar names');
like($helper, qr/paused.*url|\$out\{'blocked'\}/s, 'and honours pause and block settings');

# --- the contract ------------------------------------------------------------
like($contract, qr/App-focus watcher/, 'the contract names the desktop watcher');
like($contract, qr/kind='site'/, 'and the site rows');
like($contract, qr/outside|address bar|accessibility/i, 'and explains outside-browser pages');
like($contract, qr/Sway IPC or X11/, 'and names both focus sources');
like($contract, qr/_NET_ACTIVE_WINDOW/, 'the contract explains the X11 read');
like($readme, qr/App and site time/, 'the desktop README has an app/site time section');
like($readme, qr/jawnos-usage.*--source|--source auto/s, 'and documents the source choice');
like($readme, qr/xprop/, 'and the X11 reader');
like($readme, qr/re-execs itself/, 'and its self-restart on a new tree');
like($contract, qr/re-execs itself/, 'the contract records the self-restart too');

done_testing();
