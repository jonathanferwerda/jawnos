# tests-for: engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-net/src/cache.rs engine/crates/jawn-web-net/src/download.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/tests/a5_five_slices_2.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A5 slices (2): Referrer-Policy and the Referer header,
#            Retry-After origin cooldowns, HTTP Range partial/resumable
#            downloads, cache stale-while-revalidate/stale-if-error, and the
#            WebSocket CONNECTING send queue with bufferedAmount. The crate
#            tests cover behaviour; this pins the modules, entry points,
#            integration tests and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $netdir = "$root/engine/crates/jawn-web-net";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a5_five_slices_2.rs");

# Slice 1: Referrer-Policy and the Referer header.
my $net = read_file("$netdir/src/net.rs");
like($net, qr/pub enum ReferrerPolicy\b/, 'the referrer policy enum exists');
like($net, qr/fn parse\(value: &str\) -> Option<ReferrerPolicy>/, 'tokens parse');
like($net, qr/pub fn referer_for\b/, 'and the referer value is computed');
like($net, qr/pub referrer_policy: ReferrerPolicy/, 'RequestInit carries a policy');
like($net, qr/headers\.insert\("referer", &referer\)/, 'fetch sends the Referer header');
like($net, qr/referrerPolicy/, 'the fetch shim forwards referrerPolicy');
like($integration, qr/fn referrer_policy_trims_and_suppresses_the_referer_header/,
	'with an integration test');
like($design, qr/A5 Referrer-Policy and the `Referer` header landed 2026-12-24/,
	'the design note records the referrer policy');
like($acceptance, qr/A5 Referrer-Policy and the `Referer` header landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: Retry-After cooldowns.
like($net, qr/pub fn parse_retry_after\b/, 'Retry-After parses');
like($net, qr/Throttled \{ origin: String, until: u64 \}/, 'a throttled error exists');
like($net, qr/fn throttled_until\b/, 'the cooldown is readable');
like($net, qr/fn observe_retry_after\b/, 'and recorded from a 429/503');
like($integration, qr/fn retry_after_parse_and_origin_cooldown/,
	'with an integration test');
like($design, qr/A5 `Retry-After` cooldowns landed 2026-12-24/,
	'the design note records Retry-After cooldowns');
like($acceptance, qr/A5 `Retry-After` cooldowns landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: HTTP Range partial and resumable downloads.
like($net, qr/pub fn range_header\b/, 'Range headers are built');
like($net, qr/pub fn parse_content_range\b/, 'and Content-Range parsed');
my $download = read_file("$netdir/src/download.rs");
like($download, qr/pub fn resume_range\b/, 'a download reports its resume range');
like($download, qr/pub fn append\b/, 'and merges a partial response');
like($download, qr/enum DownloadResumeError\b/, 'with a typed resume error');
like($download, qr/DOWNLOAD_MAGIC: &\[u8\] = b"JWDL2"/, 'the download format is v2');
like($integration, qr/fn range_headers_and_partial_responses_resume_a_download/,
	'with an integration test');
like($design, qr/A5 HTTP Range partial and resumable downloads landed 2026-12-24/,
	'the design note records resumable downloads');
like($acceptance, qr/A5 HTTP Range partial and resumable downloads landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: cache stale-while-revalidate and stale-if-error.
my $cache = read_file("$netdir/src/cache.rs");
like($cache, qr/Stale \{/, 'CacheLookup carries a stale variant');
like($cache, qr/pub fn stale_for_error\b/, 'stale-if-error is served');
like($cache, qr/stale_while_revalidate: Option<u64>/, 'the SWR window is parsed');
like($cache, qr/stale_if_error: Option<u64>/, 'and the SIE window');
like($cache, qr/fn stale_while_revalidate_serves_stale_then_revalidates/,
	'with a cache test');
like($integration, qr/fn stale_while_revalidate_and_stale_if_error_serve_stale_on_failure/,
	'and an integration test');
like($design, qr/A5 cache `stale-while-revalidate` and `stale-if-error` landed 2026-12-24/,
	'the design note records the stale windows');
like($acceptance, qr/A5 cache `stale-while-revalidate` and `stale-if-error` landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: WebSocket send queue and bufferedAmount.
my $ws = read_file("$netdir/src/websocket.rs");
like($ws, qr/pub const MAX_QUEUED_SEND_BYTES\b/, 'the queue cap exists');
like($ws, qr/QueueFull \{ queued: usize, limit: usize \}/, 'past it sends refuse');
like($ws, qr/pub fn buffered_amount\b/, 'bufferedAmount is readable');
like($ws, qr/__jawn_ws_buffered_amount/, 'and exposed to the shim');
like($ws, qr/queued: VecDeque</, 'the connection queues while connecting');
like($integration, qr/fn websocket_send_queues_while_connecting_and_reports_queue_full/,
	'with an integration test');
like($design, qr/A5 WebSocket send queue and `bufferedAmount` landed 2026-12-24/,
	'the design note records the send queue');
like($acceptance, qr/A5 WebSocket send queue and `bufferedAmount` landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
