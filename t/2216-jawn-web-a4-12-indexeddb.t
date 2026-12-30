#!/usr/bin/perl
# tests-for: engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web/tests/a4_12_async_indexeddb.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2216-jawn-web-a4-12-indexeddb.t
# covers:    A4.12 — the asynchronous IndexedDB shim (`indexedDB.open`,
#            `IDBFactory.deleteDatabase`, request/transaction/object-store
#            callbacks) over the house storage policy: open -> create object
#            store -> put/get/delete in a transaction -> abort rollback, and a
#            storage-refused origin keeps the policy refusal (job 00000887).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $leaf = read_file("$root/engine/crates/jawn-web-leaf/src/indexeddb.rs");
my $page = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
my $test = read_file("$root/engine/crates/jawn-web/tests/a4_12_async_indexeddb.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($leaf, qr/pub struct IndexedDbPolicy/, 'the leaf exposes the IndexedDB storage policy');
like($leaf, qr/fn allows_origin/, 'the policy allowlists origins');
like($leaf, qr/fn check_origin/, 'the store checks the policy per origin');
like($leaf, qr/IndexedDbError::NotAllowed/, 'a refused origin or session-only profile returns NotAllowed');
like($leaf, qr/fn indexeddb_policy_refuses_origins_and_ephemeral_profiles/,
    'with a leaf policy test');
like($leaf, qr/SecurityError/, 'the async shim reports a policy refusal as SecurityError');
like($page, qr/self\.indexeddb\.set_policy/, 'Page::apply_policy gates IndexedDB with the storage policy');
like($test, qr/fn async_indexeddb_shim_opens_stores_puts_gets_deletes_and_aborts/,
    'the async shim test covers open, object store, transaction and abort');
like($test, qr/fn storage_refused_origin_keeps_the_async_indexeddb_policy_refusal/,
    'and the storage-refused origin refusal');
like($design, qr/A4\.12 asynchronous IndexedDB storage-policy gate landed 2026-12-30/,
    'the design doc records A4.12');
like($acceptance, qr/A4\.12 IndexedDB storage-policy gate landed 2026-12-30/,
    'and the compatibility doc records it');

# Cargo: the async shim test under the jawnjs runtime.
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 4 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --test a4_12_async_indexeddb 2>&1`;
	is($? >> 8, 0, 'cargo test --features jawnjs --test a4_12_async_indexeddb passes') or diag($out);
	like($out, qr/async_indexeddb_shim_opens_stores_puts_gets_deletes_and_aborts/,
		'the async IndexedDB shim test ran');
	like($out, qr/storage_refused_origin_keeps_the_async_indexeddb_policy_refusal/,
		'the storage-refused origin refusal test ran');
	like($out, qr/test result: ok/, 'and every test passed');
}

done_testing();
