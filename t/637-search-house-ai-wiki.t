# tests-for: lib/JawnOS/Controller/manager_misc8.pm lib/JawnOS/Manager/Part22.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm
# covers: the AI tab is grounded in the house's own records, and the Web tab
#         carries a Wikipedia summary card and title suggestions.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $ai   = read_file("$root/lib/JawnOS/Controller/manager_misc8.pm");
my $part = read_file("$root/lib/JawnOS/Manager/Part22.pm");
my $idx  = read_file("$root/lib/JawnOS/Manager/Index.pm");
my $decl = read_file("$root/lib/JawnOS/Manager/Declarations.pm");

# --- Feature A: ground the AI in the house's own records --------------------
like($ai, qr/help_search\(/, 'the AI tab searches the house records');
like($ai, qr/Material from this house/, 'and hands the model that material');
like($ai, qr/help_measure\(/, 'a measured reading is added for a wellness question');
like($ai, qr/house_hit/, 'a note or file match still grounds the answer');
like($ai, qr/substr\(\$block, 0, 4000\)/, 'the material is bounded');
like($ai, qr/never invent beyond it/, 'the model is told not to invent beyond it');

# --- Feature B: Wikipedia summary + title suggestions -----------------------
like($ai, qr/param\('suggest'\)/, 'the Web route reads the suggest flag');
like($ai, qr/wiki =>/, 'the Web route renders a wiki card');
like($ai, qr/suggestions =>/, 'and title suggestions');
like($part, qr/sub search_wiki_summary/, 'Part22 has the summary helper');
like($part, qr/sub search_wiki_suggest/, 'Part22 has the suggestion helper');
like($part, qr{rest_v1/page/summary}, 'the summary reads the REST summary endpoint');
like($part, qr/action=opensearch/, 'the suggestions read the opensearch API');

# --- registration -----------------------------------------------------------
like($idx, qr{'search_wiki_summary'\s*=>\s*'JawnOS/Manager/Part22\.pm'}, 'the index maps search_wiki_summary');
like($idx, qr{'search_wiki_suggest'\s*=>\s*'JawnOS/Manager/Part22\.pm'}, 'the index maps search_wiki_suggest');
like($decl, qr/sub search_wiki_summary;/, 'search_wiki_summary is forward-declared');
like($decl, qr/sub search_wiki_suggest;/, 'search_wiki_suggest is forward-declared');

done_testing();
