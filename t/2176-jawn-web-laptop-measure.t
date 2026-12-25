# tests-for: engine/crates/jawn-web/src/bin/jawn_web.rs desktop/jawnos_desktop/jawn_web_shell.py desktop/tests/test_jawn_web_shell.py docs/engine-a-compatibility.md docs/compositor-backed-engine.md docs/webengine-interface.md
# covers:    job 00000249 — the laptop's real-Manager jawn-web measurement and
#            the two blocking fixes it produced: the host binary installs its
#            network transport after Page::parse, and the adapter rewrites the
#            page's absolute ws_url through its /__jawn_ws/ proxy tunnel.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
like($bin, qr/set_transport\(Box::new\(jawn_web::TcpTransport::default\(\)\)\)/,
    'the host installs the plain-HTTP transport');
like($bin, qr/#\[cfg\(feature = "native-tls"\)\][^\n]*\n\s*page\.network\s*\n\s*\.set_transport\(Box::new\(jawn_web::NativeTlsTransport::default\(\)\)\)/,
    'and native-tls when that feature is compiled');

my $adapter = read_file("$root/desktop/jawnos_desktop/jawn_web_shell.py");
like($adapter, qr/^WS_TUNNEL_PREFIX = "\/__jawn_ws\/"/m,
    'the adapter has a ws tunnel prefix');
like($adapter, qr/def rewrite_ws_url/, 'and rewrites the absolute ws_url');
like($adapter, qr/query = "&"\.join\(part for part in \(tparts\.query, parsed\.query\) if part\)/,
    'merging the page tail query into the upstream ws request');

my $compat = read_file("$root/docs/engine-a-compatibility.md");
like($compat, qr/jawn-web real Manager on the laptop .*? measured 2026-12-25 \(job 00000249\)/,
    'the compatibility doc records the laptop measurement');
like($compat, qr/164,072 bytes/, 'with the Manager page size');
like($compat, qr/job 00000270/, 'and the jQuery UI follow-up');
like($compat, qr/job 00000271/, 'and the Manager bundle watchdog follow-up');
like($compat, qr/job 00000272/, 'and the laptop live-loop follow-up');
like(read_file("$root/docs/compositor-backed-engine.md"),
    qr/jawn-web real Manager on the laptop \(job 00000249, 2026-12-25\)/,
    'the engine doc records the measurement');
like(read_file("$root/docs/webengine-interface.md"),
    qr/jawn-web laptop measurement \(2026-12-25, job 00000249\)/,
    'the interface note records the measurement');

my $py = `cd "$root" && python3 -m unittest discover -s desktop/tests -p 'test_jawn_web_shell.py' 2>&1`;
is($? >> 8, 0, 'the adapter python tests pass') or diag($py);
like($py, qr/OK/, 'the adapter unittest ran');

done_testing();
