# tests-for: engine/crates/jawnql-repl engine/crates/jawnql-repl/src/lib.rs
# covers:    jawnql slice 7 part 1 (job 767, child of 707): the change
#            feed keyed by (uuid, revision) with HLC stamps, LWW merge
#            that never resurrects tombstones, idempotent replay and
#            same-revision conflict records, the coalescing leaf outbox,
#            the +/-1 month retention window, HlcClock tick/observe, and
#            segment round-trip, plus the crate's unit tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-repl";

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
like($cargo_toml, qr/^name = "jawnql-repl"$/m, 'the crate manifest names jawnql-repl');
like($lib, qr/pub struct Hlc \{/, 'hybrid logical clock stamp is public');
like($lib, qr/pub struct HlcClock/, 'HLC clock is public');
like($lib, qr/pub struct ChangeRecord/, 'change record is public');
like($lib, qr/pub struct ChangeFeed/, 'change feed is public');
like($lib, qr/pub fn append\(/, 'feed append is public');
like($lib, qr/pub fn pull\(/, 'cursor pull is public');
like($lib, qr/AppendOutcome::Superseded/, 'superseded outcome is defined');
like($lib, qr/REPL_CORRUPT_SEGMENT/, 'corrupt-segment stable code is carried');
like($lib, qr/pub struct Outbox/, 'leaf outbox is public');
like($lib, qr/pub fn should_retain\(/, 'window retention predicate is public');
like($lib, qr/DEFAULT_BACK_MS/, 'back window constant is public');
like($lib, qr/pub fn serialize\(/, 'segment serialization is public');
like($lib, qr/last-writer-wins|last writer wins/i, 'LWW merge is documented');
like($lib, qr/tombstone/i, 'tombstone handling is documented');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-repl 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-repl passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the repl crate unit tests passed');
}

done_testing();
