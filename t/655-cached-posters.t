# tests-for: lib/JawnOS/Manager/Part02.pm
# covers: the thumbs batch serves a cached video poster from .thumbs and defers a missing or non-cover frame

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root   = repo_root();
my $part02 = read_file("$root/lib/JawnOS/Manager/Part02.pm");

like($part02, qr{\.thumbs/' \. \$name \. '\.png'}, 'the batch finds the cached video poster');
like($part02, qr/return undef if \$q->param\('chapter'\) \|\| \$q->param\('position'\)/,
	'chapter and hover frames stay deferred');
like($part02, qr/return undef unless -e \$poster/, 'a missing poster is deferred, not generated in the batch');
like($part02, qr/\$file = \$poster;/, 'the cached poster is the file the batch reads');

done_testing();
