# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm docs/AGENTS-agents.md
# covers:    A resumed coding conversation inherits the previous run's
#           uncommitted files. The run seeds its touched set from the linked
#           worktree's `git status`, so the verifier, the review and the commit
#           include work a previous run left behind; the primary checkout and a
#           person's own repo are not swept in.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use Test::More;

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";
sub source { my ($p) = @_; open(my $fh, '<', "$root/$p") or die "$p: $!"; local $/; my $s = <$fh>; close $fh; return $s; }

my $paths = &subs::coding_status_paths(" M lib/A.pm\0?? t/new.t\0");
is_deeply([ sort keys %{$paths} ], [ 'lib/A.pm', 't/new.t' ],
	'a modified and an untracked file are both read');

$paths = &subs::coding_status_paths("R  lib/new.pm\0lib/old.pm\0");
is_deeply([ sort keys %{$paths} ], ['lib/new.pm'],
	'a rename keeps the new path and drops the old one');

$paths = &subs::coding_status_paths(" M lib/with space.pm\0");
is_deeply([ sort keys %{$paths} ], ['lib/with space.pm'],
	'a path with a space survives the NUL form');

is_deeply(&subs::coding_status_paths(''), {}, 'a clean tree names nothing');

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/sub coding_worktree_touched\b/, 'the worktree reader exists');
like($coding, qr/sub coding_status_paths\b/, 'and the porcelain parser');
like($coding, qr/coding_worktree_touched\(\$subs::coding_repo_override\)/,
	'the run seeds its touched set from the worktree');
like($coding, qr/-f "\$subs::coding_repo_override\/\.git"/,
	'only a linked worktree is seeded, not the primary or a person\'s repo');

like(source('docs/AGENTS-agents.md'), qr/previous run left behind/,
	'the map says a resumed worktree inherits the prior files');

done_testing();
