# tests-for: engine/crates/jawnql-ffi/
# covers:    jawnql slice 1 (job 750, parent 701): the C ABI store handle
#            exports over jawnql-storage (create/open/close, put/update/read
#            page, commit, checkpoint, check JSON, compact, backup, restore,
#            rekey) and the storage_last_error/storage_string_free contract.
#            Slice 6 (job 706): the service boundary status export
#            jawnql_ffi_service_status (connect/hello/status/bye over the
#            daemon socket; no database file or DEK opened) plus the online
#            backup/restore and offline doctor wrappers
#            (jawnql_ffi_service_backup/restore, jawnql_ffi_doctor), with a
#            live in-process daemon round trip in tests/service_ffi.rs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $crate  = "$root/engine/crates/jawnql-ffi";
my $src    = "$crate/src/lib.rs";
my $cargo_toml = "$crate/Cargo.toml";
my $test	= "$crate/tests/store_ffi.rs";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

ok(-f $src, 'jawnql-ffi src/lib.rs exists');
ok(-f $test, 'jawnql-ffi store_ffi integration test exists');
ok(-f "$crate/tests/service_ffi.rs", 'jawnql-ffi service_ffi integration test exists');
my $source = slurp($src);
my $manifest = slurp($cargo_toml);

like($manifest, qr/^ffi\s*=\s*\[\s*\]/m, 'ffi feature flag kept');
like($manifest, qr/jawnql-storage\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnql-storage"/, 'depends on jawnql-storage');
like($manifest, qr/jawnql-page\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnql-page"/, 'depends on jawnql-page for PageType');
like($manifest, qr/jawnql-service\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnql-service"/, 'depends on jawnql-service for the daemon status boundary');

my @symbols = qw(
	jawnql_ffi_version
	storage_last_error
	storage_last_error_code
	storage_string_free
	store_create
	store_open
	store_close
	store_put_page
	store_update_page
	store_read_page
	store_commit
	store_checkpoint
	store_check_json
	store_compact
	store_backup
	store_restore
	store_rekey
	jawnql_ffi_service_status
	jawnql_ffi_service_backup
	jawnql_ffi_service_restore
	jawnql_ffi_doctor
);
for my $sym (@symbols) {
	like($source, qr/#\[no_mangle\]\s*pub\s+(?:unsafe\s+)?extern\s+"C"\s+fn\s+\Q$sym\E\b/,
		"exports C symbol $sym");
}

like($source, qr/catch_unwind/, 'panics are caught at the C boundary');
like($source, qr/KEY_WRONG|storage_err/, 'storage error codes/messages are surfaced');
like($source, qr/INVALID_ARGUMENT/, 'null/invalid arguments are rejected');
like($source, qr/jawnql_service::transport::connect\(/, 'the service status export connects to the daemon socket');
like($source, qr/status_json\(&metrics\)|status_text\(&metrics\)/, 'the service status export renders the service metrics');

# Build and run the crate's own unit and integration tests when cargo is here.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 1 unless length $cargo;
	my $manifest_path = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest_path' -p jawnql-ffi 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-ffi passes') or diag($out);
}

done_testing;
