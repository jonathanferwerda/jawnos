# tests-for: engine/crates/jawnql-ffi/ engine/crates/jawnql-ffi/Cargo.toml docs/jawnql.md
# covers:    jawnql job 776 (slice 1 packaging follow-up): jawnql-ffi builds the
#            rlib, cdylib and staticlib (so scripts/build_jawnql.pl can stage
#            perl/jawnql/libjawnql_ffi.so + its .update sidecar) and keeps every
#            store C ABI export as a no_mangle extern "C" symbol.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $cargo_toml = slurp("$root/engine/crates/jawnql-ffi/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-ffi"$/m, 'the crate manifest names jawnql-ffi');
my ($types) = $cargo_toml =~ /^crate-type\s*=\s*\[([^\]]*)\]$/m;
ok(defined $types, 'the ffi crate declares crate-type');
like($types // '', qr/"lib"/, 'the rlib stays for the Rust tests and dependents');
like($types // '', qr/"cdylib"/, 'the cdylib is built for the Perl/Python FFI loaders');
like($types // '', qr/"staticlib"/, 'the staticlib is built for a fully static embed');

my $lib = slurp("$root/engine/crates/jawnql-ffi/src/lib.rs");
my @expected = qw(
	jawnql_ffi_version
	storage_last_error_code
	storage_last_error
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
my %expected = map { $_ => 1 } @expected;
my %exported;
while ($lib =~ /#\[no_mangle\]\s*pub\s+(?:unsafe\s+)?extern\s+"C"\s+fn\s+(\w+)/g) {
	$exported{$1} = 1;
}
for my $sym (@expected) {
	ok($exported{$sym}, "C ABI export $sym is a no_mangle extern \"C\" fn");
}
my @extra = grep { !$expected{$_} } sort keys %exported;
is(scalar(@extra), 0, 'no unexpected no_mangle export in the FFI library')
	or diag 'unexpected exports: ' . join(', ', @extra);

my $script = slurp("$root/scripts/build_jawnql.pl");
like($script, qr/\$type eq 'cdylib' \|\| \$type eq 'staticlib'/,
	'build_jawnql.pl discovers the cdylib/staticlib artifact from crate-type');

done_testing();
