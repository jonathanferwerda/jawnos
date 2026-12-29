# tests-for: engine/crates/jawnql-jawncode engine/crates/jawnql-jawncode/src/lib.rs
# covers:    jawnql slice 13 (job 723) part 1: the s-expression reader
#            (; comments, strings, :keywords, $vars, quasiquote), the
#            defmacro expander (collected-first, duplicate refusal,
#            composition, depth cap; exercised against the real
#            perl/gb/macros.jawncode), define-capability compilation to
#            the canonical IR, and the closed VM (allow-list gate,
#            seq/when/optional/fallback/retry steps, fact conditions),
#            plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-jawncode";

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
like($cargo_toml, qr/^name = "jawnql-jawncode"$/m, 'the crate manifest names jawnql-jawncode');
like($lib, qr/pub enum Sexpr \{/, 'reader node enum is public');
like($lib, qr/pub fn parse_program\(/, 'program reader is public');
like($lib, qr/pub fn collect_macros\(/, 'macro collection is public');
like($lib, qr/pub fn expand_macros\(/, 'macro expansion is public');
like($lib, qr/JC_DUPLICATE_MACRO/, 'duplicate-macro stable code is carried');
like($lib, qr/JC_EXPANSION_DEPTH/, 'expansion-depth stable code is carried');
like($lib, qr/JC_NOT_ALLOWED/, 'allow-list refusal stable code is carried');
like($lib, qr/JC_MISSING_SLOT/, 'missing-slot stable code is carried');
like($lib, qr/pub struct CapabilityDef/, 'compiled capability is public');
like($lib, qr/pub fn compile_program\(/, 'program compilation is public');
like($lib, qr/pub fn to_canonical\(/, 'canonical IR spelling is public');
like($lib, qr/perl\/gb\/macros\.jawncode/, 'the real house macros file is exercised');
like($lib, qr/pub trait CapabilityHost/, 'host boundary is public');
like($lib, qr/pub struct AllowList/, 'closed allow-list is public');
like($lib, qr/pub enum Step \{/, 'step vocabulary is public');
like($lib, qr/pub fn eval_condition\(/, 'fact-condition evaluator is public');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-jawncode 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-jawncode passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the jawncode crate unit tests passed');
}

done_testing();
