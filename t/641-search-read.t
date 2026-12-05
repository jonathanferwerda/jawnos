# tests-for: lib/JawnOS/Manager/Part22.pm lib/JawnOS/Controller/manager_misc8.pm lib/JawnOS/Routes/manager_misc8.pm public/js/manager/search.js templates/apps/search.html.ep
# covers: the Search window's inline reader fetches a result page through the
#         public-http guard, cleans it with the article allowlist, and draws it
#         in the window with a Back control; the row still opens the Browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part   = read_file("$root/lib/JawnOS/Manager/Part22.pm");
my $ai     = read_file("$root/lib/JawnOS/Controller/manager_misc8.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc8.pm");
my $idx    = read_file("$root/lib/JawnOS/Manager/Index.pm");
my $decl   = read_file("$root/lib/JawnOS/Manager/Declarations.pm");
my $js     = read_file("$root/public/js/manager/search.js");
my $tpl    = read_file("$root/templates/apps/search.html.ep");

# --- the fetch helper (server) ---------------------------------------------
like($part, qr/sub search_read_page\(\$url\)/, 'Part22 defines the reader fetch');
like($part, qr/url_public_http_ok/, 'it judges the address with the public-http guard');
like($part, qr/max_redirects => 0/, 'it follows redirects itself, so each hop is judged');
like($part, qr/That address is not a public page/, 'and refuses a private address');
like($part, qr/article_html_clean/, 'the page passes the article allowlist');
like($part, qr/2_000_000/, 'the reply is size-capped');
like($part, qr/cache_set/, 'a read is cached for a short while');

# --- the route --------------------------------------------------------------
like($ai, qr/sub action_27645/, 'the read action exists');
like($ai, qr/search_read_page\(\$c->param\('url'\)\)/, 'it reads the url parameter');
like($routes, qr{/manager/search/read}, 'the route is registered');
like($routes, qr/action_27645/, 'with its action');
like($idx, qr{'search_read_page'\s*=>\s*'JawnOS\/Manager\/Part22\.pm'}, 'the index maps the helper');
like($decl, qr/sub search_read_page;/, 'the helper is forward-declared');

# --- the window -------------------------------------------------------------
like($js, qr{/manager/search/read}, 'the window asks the reader route');
like($js, qr/function openReader/, 'it opens a reader');
like($js, qr/closest\('\.search_app_read'\)/, 'the Browser row ignores the Read here control');
like($js, qr/search_app_read/, 'each result carries a Read here control');
like($js, qr/search_app_reader/, 'the reader has its own class');
like($js, qr/search_app_reader_body/, 'and a body for the cleaned page');
like($js, qr/search_app_reader_back/, 'with a Back control');
like($js, qr/\.html\(data\.html \|\| ''\)/, 'the cleaned HTML is drawn as HTML');
like($tpl, qr/\.search_app_read \{/, 'the Read here style is in the template');
like($tpl, qr/\.search_app_reader_body/, 'the reader body style is in the template');

done_testing();
