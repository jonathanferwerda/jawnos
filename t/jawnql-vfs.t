# tests-for: docs/jawnql.md docs/AGENTS-facts.md
# covers:    the pooled virtual filesystem design (decision 25, job 00001082):
#            namespace, vfs_node/vfs_chunk_ref schema, slice-8 chunk-store reuse,
#            pooled placement and leaf eviction, read-through projection, conflict
#            policy, offline/leaf, access control, performance budgets, migration
#            and the three phases are recorded in docs/jawnql.md and summarised
#            in docs/AGENTS-facts.md.
use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;

sub slurp {
	my ($rel) = @_;
	open my $fh, '<:encoding(UTF-8)', "$FindBin::Bin/../$rel" or die "cannot read $rel: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $doc = slurp('docs/jawnql.md');
my $facts = slurp('docs/AGENTS-facts.md');

like($doc, qr/^25\. \*\*Pooled virtual filesystem \(VFS\) over jawnql chunks/m,
	'decision 25 records the pooled VFS');
like($doc, qr/^### Pooled virtual filesystem \(decision 25, job 00001082\)/m,
	'the design section exists');
for my $term (
	[ qr/\*\*Namespace\.\*\*/, 'the namespace question is settled' ],
	[ qr/\*\*Metadata schema/, 'the metadata schema is settled' ],
	[ qr/vfs_node\(path_id/, 'vfs_node is named' ],
	[ qr/vfs_chunk_ref\(node, seq, offset, length, chunk_id\)/, 'vfs_chunk_ref is named' ],
	[ qr/jawnql-chunk::chunk_id/, 'chunk ids reuse the slice-8 chunk crate' ],
	[ qr/\*\*Placement and eviction\.\*\*/, 'pooled placement and eviction are settled' ],
	[ qr/\*\*Read-through cache and projection\.\*\*/, 'read-through projection is settled' ],
	[ qr/\*\*POSIX fidelity\.\*\*/, 'POSIX fidelity is settled' ],
	[ qr/\*\*Conflict policy\.\*\*/, 'the conflict policy is settled' ],
	[ qr/\*\*Offline\/leaf\.\*\*/, 'offline/leaf behaviour is settled' ],
	[ qr/\*\*Access control\.\*\*/, 'access control is settled' ],
	[ qr/\*\*Performance\.\*\*/, 'performance budgets are settled' ],
	[ qr/\*\*Migration\.\*\*/, 'migration is settled' ],
	[ qr/\*\*Phases\.\*\*.*Phase 1.*Phase 2.*Phase 3/s, 'the three phases are named' ],
) {
	like($doc, $term->[0], $term->[1]);
}
like($doc, qr/archive_dir.*capacity providers/s, 'archive_dir machines are capacity providers');
like($doc, qr/conflict <machine> <mtime>/, 'explicit conflict copies are specified');
like($doc, qr/Pooled virtual filesystem design \(2026-12-31, job 00001082/, 'the implementation note records the design land');

like($facts, qr/\*\*Pooled virtual filesystem \(VFS\)\.\*\*/, 'the facts doc carries the VFS summary');
like($facts, qr/vfs_node\(path_id,/, 'the facts summary names vfs_node');
like($facts, qr/docs\/jawnql\.md` decision 25/, 'the facts summary points at decision 25');

done_testing;
