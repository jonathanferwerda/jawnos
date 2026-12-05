# tests-for: lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Part01.pm lib/JawnOS/Controller/manager_misc8.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm
# covers: the house's measured readings are searchable and ground the Search AI.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part = read_file("$root/lib/JawnOS/Manager/Part01.pm");
my $help = read_file("$root/lib/JawnOS/Manager/Part01.pm");
my $ai   = read_file("$root/lib/JawnOS/Controller/manager_misc8.pm");
my $idx  = read_file("$root/lib/JawnOS/Manager/Index.pm");
my $decl = read_file("$root/lib/JawnOS/Manager/Declarations.pm");

# --- the helper -------------------------------------------------------------
like($part, qr/sub search_measure_matches\(\$q, \$device = undef\)/, 'Part01 defines search_measure_matches');
like($part, qr/from appointments/, 'it reads the appointments rows');
like($part, qr/measures is not null/, 'it reads the measures column');
like($part, qr/order by cast\(timestamp as integer\) desc/, 'newest readings come first');
like($part, qr/limit 400/, 'the read is bounded');
like($part, qr/_voice_funnel_measure_unit/, 'it looks up the reading unit');
like($part, qr/%seen/, 'it dedupes a reading seen twice');
like($part, qr/>= 10/, 'it caps the result at ten');
like($part, qr/key\s+=>\s+\$key/, 'each result carries the raw key');
like($part, qr/label\s+=>\s+\$label/, 'and the label a person reads');
like($part, qr/when\s+=>\s+\$when/, 'and the readable date');
like($part, qr/ts\s+=>\s+0 \+ \$ts/, 'and the numeric time');
like($part, qr/app\s+=>\s+\$row->\{'app'\}/, 'and the app it belongs to');

# --- help_search carries them ----------------------------------------------
like($help, qr/search_measure_matches\(\$q, \$device\)/, 'the measure search is told the screen');
like($help, qr/measures => \$measure_matches/, 'help_search returns the measure matches');
like($help, qr/apps => \\\@apps, files => \\\@all, named => \\\@named, measures =>/, 'the existing keys are kept');

# --- the AI grounding -------------------------------------------------------
like($ai, qr/\$house->\{'measures'\} && \@\{ \$house->\{'measures'\} \}/, 'a measure match alone grounds the answer');
like($ai, qr/'measures: '/, 'the AI material names the measured readings');
like($ai, qr/splice\(\@measures, 8\)/, 'the measure lines are bounded');
like($ai, qr/substr\(\$block, 0, 4000\)/, 'the whole block is still capped');

# --- registration -----------------------------------------------------------
like($idx, qr{'search_measure_matches'\s*=>\s*'JawnOS\/Manager\/Part01\.pm'}, 'the index maps search_measure_matches');
like($decl, qr/sub search_measure_matches;/, 'search_measure_matches is forward-declared');

done_testing();
