# tests-for: engine/crates/jawnql-types/ engine/crates/jawnql-types/src/lib.rs engine/crates/jawnql-types/Cargo.toml engine/crates/jawnql-types/build.rs
# covers:    the jawnql core value/record types crate (Value, Decimal,
#            Row, document path parsing), and the crate's unit tests.
#            Like the web/video/audio engine wrappers (t/2105, t/510,
#            t/332), the cargo tests run here so they gate every landing
#            that touches this crate; t/jawnql-workspace.t pins that
#            every jawnql member has such a wrapper.
#            (t/jawnql-jdoc.t additionally pins the types-side JDoc path
#            API in Perl terms; it does not run cargo.)

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-types";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-types"$/m, 'the crate manifest names jawnql-types');
like($lib, qr/pub const CRATE_NAME: &str = "jawnql-types";/, 'crate name constant is public');
like($lib, qr/pub struct Decimal \{/, 'the Decimal value type is public');
like($lib, qr/pub enum Value \{/, 'the Value type is public');
like($lib, qr/pub type Row = Vec<Option<Value>>;/, 'the Row type alias is public');
like($lib, qr/pub fn parse_path\(/, 'document path parsing is public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-types 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-types passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the types crate unit tests passed');
}

done_testing();
