# tests-for: engine/crates/jawn-web-net/src/service_worker.rs engine/crates/jawn-web-net/src/csp.rs engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-net/src/storage.rs engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-net/src/download.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-host/src/scripts.rs engine/crates/jawn-web/tests/a5_five_slices_4.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A5 slices (4): service worker script fetch/install/activate
#            lifecycle and Service-Worker-Allowed, CSP Reporting API and
#            enforcing violation reports, aggregate profile bundle and
#            Partitioned cookies (CHIPS), IndexedDB staged atomic transactions,
#            and download streaming/cancel/pause controls. The crate tests
#            cover behaviour; this pins the modules, entry points, integration
#            tests and docs.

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
my $integration = read_file("$crate/tests/a5_five_slices_4.rs");
my $service_worker = read_file("$netdir/src/service_worker.rs");
my $csp = read_file("$netdir/src/csp.rs");
my $net = read_file("$netdir/src/net.rs");
my $storage = read_file("$netdir/src/storage.rs");
my $indexeddb = read_file("$leaf/src/indexeddb.rs");
my $download = read_file("$netdir/src/download.rs");
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));
my $scripts = read_file("$host/src/scripts.rs");

# Slice 1: service worker lifecycle.
like($service_worker, qr/pub fn register_with_allowed\b/, 'Service-Worker-Allowed registration exists');
like($service_worker, qr/pub fn run_lifecycle\b/, 'worker lifecycle runs');
like($service_worker, qr/pub fn dispatch_fetch\b/, 'fetch events dispatch against Cache Storage');
like($service_worker, qr/SERVICE_WORKER_WORKER_SHIM_JS/, 'the worker shim exists');
like($service_worker, qr/__sw_fire\('install'\)/, 'install is dispatched');
like($integration, qr/fn service_worker_lifecycle_and_cache_fetch/, 'with an integration test');
like($design, qr/A5 service worker lifecycle landed 2026-12-24/,
	'the design note records the service worker lifecycle');
like($acceptance, qr/A5 service worker lifecycle landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: CSP Reporting API and enforcing violations.
like($csp, qr/pub fn parse_report_to\b/, 'Report-To parses');
like($csp, qr/pub struct ReportToGroup\b/, 'Report-To groups are typed');
like($net, qr/fn observe_report_to\b/, 'the network stores Report-To groups');
like($net, qr/pub fn report_to_endpoints\b/, 'and exposes group endpoints');
like($lib, qr/pub fn record_csp_enforcing_violation\b/, 'enforcing violations are recorded');
like($scripts, qr/record_csp_enforcing_violation/, 'blocked scripts report');
like($integration, qr/fn report_to_groups_and_enforcing_csp_violations_are_exposed/,
	'with an integration test');
like($design, qr/A5 CSP Reporting API landed 2026-12-24/,
	'the design note records the Reporting API');
like($acceptance, qr/A5 CSP Reporting API landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: profile aggregation and Partitioned cookies.
like($storage, qr/pub fn store_set_cookie_partitioned\b/, 'partitioned cookie storage exists');
like($storage, qr/pub fn site_of\b/, 'the schemeful site helper exists');
like($storage, qr/pub partitioned: bool/, 'Cookie carries the partitioned flag');
like($storage, qr/PROFILE_MAGIC: &\[u8\] = b"JWPROFILE2"/, 'profile v2 persists partitioned fields');
like($lib, qr/pub fn save_profile_bundle\b/, 'the aggregate profile saves');
like($lib, qr/pub fn load_profile_bundle\b/, 'and loads');
like($integration, qr/fn partitioned_cookies_and_profile_bundle_round_trip/,
	'with an integration test');
like($design, qr/A5 profile aggregation and Partitioned cookies landed 2026-12-24/,
	'the design note records profile and CHIPS');
like($acceptance, qr/A5 profile aggregation and Partitioned cookies landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: IndexedDB atomic transactions.
like($indexeddb, qr/pub fn begin_transaction\b/, 'transactions begin');
like($indexeddb, qr/pub fn transaction_put\b/, 'transaction writes stage');
like($indexeddb, qr/pub fn commit_transaction\b/, 'transactions commit');
like($indexeddb, qr/pub fn abort_transaction\b/, 'transactions abort');
like($indexeddb, qr/__jawn_idb_tx_begin/, 'the tx host functions exist');
like($indexeddb, qr/__jawn_idb_tx_commit/, 'and commit is wired');
like($integration, qr/fn indexeddb_transactions_stage_commit_and_abort/,
	'with an integration test');
like($design, qr/A5 IndexedDB atomic transactions landed 2026-12-24/,
	'the design note records atomic transactions');
like($acceptance, qr/A5 IndexedDB atomic transactions landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: download streaming, cancel and pause controls.
like($download, qr/pub enum DownloadControlError\b/, 'download control errors are typed');
like($download, qr/pub fn begin_stream\b/, 'streaming downloads start');
like($download, qr/pub fn append_chunk\b/, 'chunks append to the partial file');
like($download, qr/pub fn pause\b/, 'downloads pause');
like($download, qr/pub fn cancel\b/, 'downloads cancel');
like($integration, qr/fn download_streaming_pause_resume_and_cancel/, 'with an integration test');
like($design, qr/A5 download streaming, cancel and pause controls landed 2026-12-24/,
	'the design note records download controls');
like($acceptance, qr/A5 download streaming, cancel and pause controls landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
