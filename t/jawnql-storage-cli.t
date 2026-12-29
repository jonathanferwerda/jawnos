# tests-for: engine/crates/jawnql-cli
# covers:    jawnql slice 1 (job 750, parent 701): the `jawnql store` admin
#            subcommands (check/compact/backup/restore/rekey) over the
#            jawnql-storage core API, their help/usage/error handling and the
#            end-to-end binary roundtrip test.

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

for my $file ($src, $lib, $main, $args, $test) {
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
for my $sub (qw(check compact backup restore rekey)) {
	like($store, qr/\"\Q$sub\E\"\s*=>\s*cmd_/,
		"store subcommand $sub is dispatched");
}
like($store, qr/Store::open\(/, 'commands open the store with Store::open');
like($store, qr/Store::restore\(/, 'restore uses Store::restore');
like($store, qr/\.check\(quick\)/, 'check calls store.check(quick)');
like($store, qr/\.compact\(\)/, 'compact calls store.compact()');
like($store, qr/\.backup\(&dest\)/, 'backup calls store.backup(dest)');
like($store, qr/\.rekey\(&new_key,\s*epoch\)/, 'rekey calls store.rekey(new_key, epoch)');
like($store, qr/--dest|dest/, 'backup flag --dest documented');
like($store, qr/first_failure/, 'check JSON includes first_failure');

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
