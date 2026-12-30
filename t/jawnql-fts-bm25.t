# tests-for: engine/crates/jawnql-fts/src/lib.rs lib/JawnOS/Domain/Notes.pm
# covers:    jawnql slice 5 (job 705): block-max BM25 pruning in jawnql-fts
#            (BM25_BLOCK_SIZE/BlockMax, FtsIndex::block_max and
#            search_block_max matching search() and pruning candidates) and
#            the Notes.pm native-bridge hook ($NOTES_FTS_BRIDGE / bridge opt)
#            that lets the Guide/records reader ask the native index first.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $lib = "$root/engine/crates/jawnql-fts/src/lib.rs";
my $notes = "$root/lib/JawnOS/Domain/Notes.pm";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $fts = slurp($lib);
my $notes_src = slurp($notes);

like($fts, qr/pub const BM25_BLOCK_SIZE/, 'the block-max block size is public');
like($fts, qr/pub struct BlockMax \{/, 'the BlockMax summary type is public');
like($fts, qr/pub fn block_max\(/, 'per-term block-max summaries are public');
like($fts, qr/pub fn search_block_max\(/, 'block-max BM25 search is public');
like($fts, qr/fn block_max_bm25_matches_search_and_prunes/, 'the crate test pins block-max parity');
like($notes_src, qr/our \$NOTES_FTS_BRIDGE;/, 'Notes.pm carries the native FTS bridge hook');
like($notes_src, qr/\$opts->\{'bridge'\}/, 'the bridge can be overridden per call');

# The bridge answers notes_fts_search before the SQLite FTS5 path.
unshift @INC, "$root/lib";
require JawnOS::Domain::Loader;
eval { subs::preload(qw(notes_fts_search notes_fts_available)) };
{
	my @calls;
	local $subs::NOTES_FTS_BRIDGE = sub {
		my ($terms, $opts) = @_;
		push @calls, [ $terms, $opts ];
		return [ 'u-1', 'u-2' ];
	};
	# The availability probe is not reached when the bridge answers.
	local *subs::notes_fts_available = sub { die 'availability should not be probed' };
	my $hits = subs::notes_fts_search('alpha beta', { limit => 5 });
	is_deeply($hits, [ 'u-1', 'u-2' ], 'the native bridge answers the search first');
	is(scalar @calls, 1, 'the bridge was called once');
	is($calls[0][0], 'alpha beta', 'the bridge receives the raw terms');
	is($calls[0][1]{limit}, 5, 'the bridge receives the clamped limit');
}
{
	my $probes = 0;
	local *subs::notes_fts_available = sub { $probes++; return 0 };
	local $subs::NOTES_FTS_BRIDGE = sub { return undef };
	my $none = subs::notes_fts_search('alpha', { limit => 3 });
	is($none, undef, 'a declining bridge falls through to the legacy path');
	is($probes, 1, 'the legacy availability probe ran on fallback');
}
{
	local *subs::notes_fts_available = sub { return 0 };
	local $subs::NOTES_FTS_BRIDGE = undef;
	my $hits = subs::notes_fts_search('alpha', {
		bridge => sub { my ($terms, $opts) = @_; return [ 'opt-uuid' ]; },
	});
	is_deeply($hits, [ 'opt-uuid' ], 'a per-call bridge option wins over the package hook');
}

# Build and run the crate tests when cargo is here.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 1 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$root/engine/Cargo.toml' -p jawnql-fts 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-fts passes (including block-max bm25)') or diag($out);
}

done_testing;
