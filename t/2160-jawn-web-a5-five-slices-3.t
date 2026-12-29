# tests-for: engine/crates/jawn-web-net/src/csp.rs engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-net/src/cache_storage.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/tests/a5_five_slices_3.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A5 slices (3): CSP report endpoints and delivery,
#            upgrade-insecure-requests/block-all-mixed-content, IndexedDB
#            deleteObjectStore/deleteIndex and transaction abort, Cache
#            Storage query options and add/addAll, and fetch Request/Response
#            constructors with the cache option. The crate tests cover
#            behaviour; this pins the modules, entry points, integration tests
#            and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $leaf = "$root/engine/crates/jawn-web-leaf";
my $netdir = "$root/engine/crates/jawn-web-net";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a5_five_slices_3.rs");
my $csp = read_file("$netdir/src/csp.rs");
my $net = read_file("$netdir/src/net.rs");
my $indexeddb = read_file("$leaf/src/indexeddb.rs");
my $cache_storage = read_file("$netdir/src/cache_storage.rs");
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));

# Slice 1: CSP report endpoints and delivery.
like($csp, qr/pub fn report_json\(&self, disposition: &str\)/, 'violations render report JSON');
like($csp, qr/pub fn report_uris\(&self\)/, 'report-uri endpoints are collected');
like($csp, qr/pub fn report_to_groups\(&self\)/, 'report-to groups are collected');
like($csp, qr/pub struct CspReportDelivery\b/, 'delivery results are typed');
like($lib, qr/pub fn register_report_endpoint\b/, 'the host maps report-to groups');
like($lib, qr/pub fn deliver_csp_reports\b/, 'the page delivers pending reports');
like($lib, qr/application\/csp-report/, 'reports are POSTed as csp-report');
like($integration, qr/fn csp_report_endpoints_and_directives_parse/, 'with an integration test');
like($design, qr/A5 CSP report endpoints and delivery landed 2026-12-24/,
	'the design note records CSP report delivery');
like($acceptance, qr/A5 CSP report endpoints and delivery landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: upgrade-insecure-requests and block-all-mixed-content.
like($csp, qr/pub fn upgrade_insecure_requests\(&self\) -> bool/, 'UIR parses');
like($csp, qr/pub fn block_all_mixed_content\(&self\) -> bool/, 'block-all-mixed-content parses');
like($net, qr/csp\.upgrade_insecure_requests\(\)/, 'fetch upgrades insecure requests');
like($net, qr/csp\.block_all_mixed_content\(\)/, 'fetch blocks all mixed content');
like($integration, qr/fn csp_upgrade_insecure_requests_and_block_all_mixed_content_apply_to_fetch/,
	'with an integration test');
like($design, qr/A5 CSP `upgrade-insecure-requests` and `block-all-mixed-content` landed/,
	'the design note records both directives');
like($acceptance, qr/A5 CSP `upgrade-insecure-requests` and `block-all-mixed-content` landed/,
	'and the acceptance plan records them');

# Slice 3: IndexedDB store/index deletion and transaction abort.
like($indexeddb, qr/pub fn delete_store\b/, 'object stores delete');
like($indexeddb, qr/__jawn_idb_delete_store/, 'the delete-store host function exists');
like($indexeddb, qr/__jawn_idb_delete_index/, 'the delete-index host function exists');
like($indexeddb, qr/Database\.prototype\.deleteObjectStore/, 'the shim wires deleteObjectStore');
like($indexeddb, qr/TransactionStore\.prototype\.deleteIndex/, 'the shim wires deleteIndex');
like($indexeddb, qr/tx\._aborted = true/, 'transaction abort marks the transaction');
like($indexeddb, qr/onabort\.call/, 'transaction abort fires onabort');
like($integration, qr/fn indexeddb_delete_store_and_index_round_trip/, 'with an integration test');
like($design, qr/A5 IndexedDB store and index deletion and transaction abort landed/,
	'the design note records IndexedDB deletion');
like($acceptance, qr/A5 IndexedDB store and index deletion and transaction abort landed/,
	'and the acceptance plan records it');

# Slice 4: Cache Storage query options and add/addAll.
like($cache_storage, qr/pub struct CacheQueryOptions\b/, 'query options exist');
like($cache_storage, qr/pub fn match_request\b/, 'matching accepts options');
like($cache_storage, qr/fn cache_options_arg\b/, 'host functions read options flags');
like($cache_storage, qr/ignoreSearch/, 'the shim forwards ignoreSearch');
like($cache_storage, qr/addAll: function \(requests\)/, 'the shim installs addAll');
like($cache_storage, qr/add: function \(request\)/, 'the shim installs add');
like($integration, qr/fn cache_storage_query_options_and_add_all_shim/, 'with an integration test');
like($design, qr/A5 Cache Storage query options and `add`\/`addAll` landed/,
	'the design note records Cache Storage options');
like($acceptance, qr/A5 Cache Storage query options and `add`\/`addAll` landed/,
	'and the acceptance plan records them');

# Slice 5: fetch Request/Response constructors and cache option.
like($net, qr/pub enum RequestCache\b/, 'the cache option enum exists');
like($net, qr/pub cache: RequestCache/, 'RequestInit carries the cache option');
like($net, qr/RequestCache::OnlyIfCached/, 'only-if-cached is handled');
like($net, qr/globalThis\.Request = Request/, 'the shim installs Request');
like($net, qr/globalThis\.Response = Response/, 'the shim installs Response');
like($net, qr/invalid fetch cache/, 'the shim validates the cache option');
like($integration, qr/fn fetch_cache_modes_apply_to_the_http_cache/, 'with an integration test');
like($integration, qr/fn fetch_shim_exposes_request_response_and_cache_option/, 'and a shim test');
like($design, qr/A5 fetch `Request`\/`Response` constructors and `cache` option landed/,
	'the design note records the fetch constructors and cache option');
like($acceptance, qr/A5 fetch `Request`\/`Response` constructors and `cache` option landed/,
	'and the acceptance plan records it');

done_testing();
