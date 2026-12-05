# tests-for: public/js/manager/search.js templates/apps/search.html.ep
# covers: the Apps tab shows the house's own records under the matching apps
#         (the guide's find summary: names, files and the first/newest/next
#         moments), and the Web tab draws a Wikipedia summary card and clickable
#         title suggestions.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $js   = read_file("$root/public/js/manager/search.js");
my $tpl  = read_file("$root/templates/apps/search.html.ep");

# --- the records under the apps ---------------------------------------------
# The Apps tab reads the guide's find beside the app matches, so a search for a
# file or a note answers even when no app's name matches.
like($js, qr{/manager/help/find}, 'the Apps tab asks the guide to find records');
like($js, qr/\.count/, 'the records are gated on the count the find returns');
like($js, qr/\.named/, 'the named things are drawn');
like($js, qr/recordsPresent\(records\)/, 'a note-only match still opens the records section');
like($js, qr/\.files/, 'and the files the query touched');
like($js, qr/search_app_section/, 'under an "In your records" section header');
like($js, qr/search_app_record/, 'as record rows');
like($js, qr/search_app_record_file/, 'with a quieter file variant');
like($js, qr/search_app_record_dates/, 'and a first/newest/next date line');
like($js, qr/hit\.when/, 'the date line names the moment');
like($js, qr/hit\.app/, 'and the app it belongs to');
like($js, qr/No apps match, but your records do/, 'an empty app list still notes the records');
# Both reads carry the sequence guard, so a stale reply cannot redraw a newer
# search.
like($js, qr/seq !== state\.seq/, 'a stale reply is ignored');

# --- the Wikipedia card ------------------------------------------------------
like($js, qr/data && data\.wiki/, 'the Web tab reads the wiki card');
like($js, qr/search_app_wiki_card/, 'the card has its own class');
like($js, qr/wiki\.title/, 'it shows the title');
like($js, qr/wiki\.extract/, 'and the extract as text');
like($js, qr/wiki\.thumbnail/, 'and an optional thumbnail');
like($js, qr/\^https\?:\\\/\\\//, 'the thumbnail is only used when it is a web address');
like($js, qr/wiki\.url/, 'and a link to the page');
like($js, qr/search_app_web search_app_wiki_link/, 'the link reuses the Browser click handler');

# --- title suggestions -------------------------------------------------------
like($js, qr/suggest: 1/, 'typing asks for title suggestions cheaply');
like($js, qr/suggestTimer/, 'on a debounce of its own');
like($js, qr/renderChips/, 'a reply draws chips');
like($js, qr/search_app_chip/, 'as clickable chips');
like($js, qr/'\.search_app_chip'/, 'whose click fills the field');
like($js, qr/chipClear/, 'and an empty field clears them');

# --- the template carries the pieces ----------------------------------------
like($tpl, qr/id="search_app_suggest"/, 'the field has a suggestions container');
like($tpl, qr/search_app_chip/, 'the suggestion styles are there');
like($tpl, qr/search_app_wiki_card/, 'the wiki card styles are there');
like($tpl, qr/search_app_section/, 'the section header style is there');
like($tpl, qr/search_app_record/, 'the record styles are there');

done_testing();
