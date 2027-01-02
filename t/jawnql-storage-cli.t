# tests-for: engine/crates/jawnql-cli/ engine/crates/jawnql-cli/src/import.rs engine/crates/jawnql-cli/tests/import_bundle.rs engine/crates/jawnql-ffi/src/lib.rs
# covers:    jawnql slice 1 (job 750, parent 701): the `jawnql store` admin
#            subcommands (check/compact/backup/restore/rekey) over the
#            jawnql-storage core API, their help/usage/error handling and the
#            end-to-end binary roundtrip test; slice 6 part 2 (job 706):
#            the `jawnql status` / `doctor` / `verify` ops commands.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $crate  = "$root/engine/crates/jawnql-cli";
my $src    = "$crate/src/store.rs";
my $lib    = "$crate/src/lib.rs";
my $main   = "$crate/src/main.rs";
my $args   = "$crate/src/cli_args.rs";
my $ops_src = "$crate/src/ops.rs";
my $cargo_toml = "$crate/Cargo.toml";
my $test   = "$crate/tests/store_cli.rs";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

for my $file ($src, $lib, $main, $args, $ops_src, $test) {
	ok(-f $file, "jawnql-cli file exists: " . ($file =~ s{^\Q$root/\E}{}r));
}

my $store = slurp($src);
my $lib_text = slurp($lib);
my $manifest = slurp($cargo_toml);
my $main_text = slurp($main);

like($manifest, qr/^\[\[bin\]\]\s*\nname\s*=\s*"jawnql"/m, 'builds the jawnql binary');
like($manifest, qr/jawnql-storage\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnql-storage"/, 'wraps jawnql-storage');
like($manifest, qr/^cli\s*=\s*\[\s*\]/m, 'cli feature flag kept');
like($main_text, qr/jawnql_cli::main_entry/, 'main runs the library entry point');

like($lib_text, qr/\"store\"\s*=>\s*store::dispatch|store::dispatch/, 'top level dispatches store');
like($lib_text, qr/\"status\"\s*=>\s*ops::dispatch_status/, 'top level dispatches status');
like($lib_text, qr/\"doctor\"\s*=>\s*ops::dispatch_doctor/, 'top level dispatches doctor');
like($lib_text, qr/\"verify\"\s*=>\s*ops::dispatch_doctor/, 'top level dispatches verify');
like($lib_text, qr/\"backup\"\s*=>\s*ops::dispatch_backup/, 'top level dispatches online backup');
like($lib_text, qr/\"restore\"\s*=>\s*ops::dispatch_restore/, 'top level dispatches online restore');
like($manifest, qr/jawnql-service\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnql-service"/, 'wraps the service crate');
my $ops_text = slurp($ops_src);
like($ops_text, qr/transport::connect\(/, 'status connects to the daemon socket');
like($ops_text, qr/service_ops::doctor\(/, 'doctor runs the service ops check');
like($ops_text, qr/KeyHolder::from_hex|KeyHolder::load_file/, 'doctor loads the house key holder');
like($ops_text, qr/status_json|status_text/, 'status renders the service metrics');
like($ops_text, qr/--socket/, 'status documents --socket');
my $ffi_lib = slurp("$root/engine/crates/jawnql-ffi/src/lib.rs");
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_service_status/, 'the FFI boundary wraps the daemon status');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_service_backup/, 'the FFI boundary wraps the daemon backup');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_service_restore/, 'the FFI boundary wraps the daemon restore');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_doctor/, 'the FFI boundary wraps the offline doctor/verify');
like($ops_text, qr/pub fn dispatch_backup/, 'backup command is public');
like($ops_text, qr/pub fn dispatch_restore/, 'restore command is public');
like($ops_text, qr/client\.backup\(/, 'backup calls the daemon client');
like($ops_text, qr/client\.restore\(/, 'restore calls the daemon client');
like($ops_text, qr/decode_backup_report/, 'backup decodes the daemon report');
like($ops_text, qr/decode_restore_report/, 'restore decodes the daemon report');
for my $sub (qw(check compact backup restore rekey)) {
	like($store, qr/\"\Q$sub\E\"\s*=>\s*cmd_/,
		"store subcommand $sub is dispatched");
}
like($store, qr/Store::open\(/, 'commands open the store with Store::open');
like($store, qr/Store::restore\(/, 'restore uses Store::restore');
like($store, qr/\.check\(quick\)/, 'check calls store.check(quick)');
like($store, qr/\.compact\(\)/, 'compact calls store.compact()');
like($store, qr/\.backup\(&dest\)/, 'backup calls store.backup(dest)');
like($store, qr/store_backup_keep_prunes_older_snapshots/, 'the store backup --keep retention test is pinned (job 00001363)');
like($store, qr/prune_snapshots\(&dest, keep\)/, 'store backup prunes older snapshots after a successful backup');
like(slurp("$root/engine/crates/jawnql-cli/src/ops.rs"), qr/online_backup_keep_prunes_older_snapshots/, 'the socket backup --keep retention test is pinned (job 00001363)');
like($store, qr/\.rekey\(&new_key,\s*epoch\)/, 'rekey calls store.rekey(new_key, epoch)');
like($store, qr/--dest|dest/, 'backup flag --dest documented');
like($store, qr/first_failure/, 'check JSON includes first_failure');
like(slurp("$crate/tests/import_bundle.rs"), qr/non_finite_real_bundle_rows_hash_with_the_canonical_lowercase_spelling/,
	'the non-finite REAL bundle hash test is pinned (job 00001367)');
like(slurp("$root/scripts/jawnql_import_sqlite.pl"), qr/Non-finite REALs use the canonical lowercase spelling/,
	'the importer normalises non-finite REALs to the canonical lowercase spelling');

# Build and run the crate's unit + binary roundtrip tests when cargo is here.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 1 unless length $cargo;
	my $manifest_path = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest_path' -p jawnql-cli 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-cli passes (including the jawnql binary roundtrip)') or diag($out);
}

done_testing;
