# tests-for: public/js/manager/search.js templates/apps/search.html.ep
# covers: the consolidated All tab (the house's apps and records, with the web
#         loaded on request), measures drawn under the records, and the recent
#         searches offered when the field is empty, kept in separate public and
#         private pools.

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

# --- the All tab ------------------------------------------------------------
# It is the first tab, before Apps, and draws the house's records beside the
# web the person can load.
like($tpl, qr/data-tab="all"/, 'the template has an All tab');
like($tpl, qr/data-tab="all"[\s\S]*?data-tab="apps"/, 'it sits before the Apps tab');
like($tpl, qr/&subs::lang\('search\.all'\)/, 'labelled from the search.all key');
like($js, qr/tab === 'all' \|\| tab === 'apps' \|\| tab === 'media'[\s\S]*?tab : 'all'/, 'storedTab accepts all and media and defaults to all');
like($js, qr/tab === 'all' \|\| tab === 'apps' \|\| tab === 'media' \|\| tab === 'web' \|\| tab === 'ai'/, 'the open function accepts all, media included');

# --- run takes a full flag --------------------------------------------------
# A debounced keystroke is a cheap run; a tab, Enter, a chip or the All tab's
# web row is a full run.
like($js, qr/function run\(full\)/, 'run takes a full flag');
like($js, qr/full = !!full/, 'and pins it to a boolean');
like($js, qr/setTimeout\(function \(\) \{ run\(false\); \}, 350\)/, 'typing runs cheaply');
like($js, qr/run\(true\)/, 'an explicit search runs full');

# --- the All tab asks the house for both halves -----------------------------
like($js, qr/if \(tab === 'all'\) \{[\s\S]*?\/manager\/search\/apps[\s\S]*?\/manager\/help\/find/,
	'the All tab reads apps and records');
like($js, qr/function recommend\(q\)[\s\S]*?suggest: 1/, 'the field asks for cheap title suggestions');
like($js, qr/if \(wantWeb\) \{[\s\S]*?\/manager\/search\/web/, 'a full run loads the engines');
like($js, qr/seq !== state\.seq/, 'a stale reply cannot redraw a newer search');

# --- the web composes beneath the house results -----------------------------
like($js, qr/function webSection\(engines, wiki, type\)/, 'a type-aware web section fragment is built');
like($js, qr/function renderAll\(apps, records, web\)/, 'renderAll composes the sections');
like($js, qr/webSection\(web\.engines, web\.wiki\)/, 'renderAll draws the web section');
like($js, qr/search_app_all_web/, 'a row loads the web on request');

# --- measures under the records ---------------------------------------------
like($js, qr/records\.measures/, 'recordsPresent reads the measures');
like($js, qr/records\.measures \|\| \[\]/, 'the measures are drawn as rows');
like($js, qr/search_app_record search_app_measure/, 'a measure keeps the record row class');
like($js, qr/search_app_measure_meta/, 'and a muted when/app note');

# --- recent searches --------------------------------------------------------
like($js, qr/jawnos_search_recent/, 'recent searches persist under their key');
like($js, qr/function recentSave\(q, tab\)/, 'recentSave records an explicit search');
like($js, qr/function recentRender\(\)/, 'recentRender draws them');
like($js, qr/search_app_recent/, 'as clickable rows');
like($js, qr/#search_app_recent_clear/, 'with a clear control');
like($js, qr/recentStore\(\[\]\)/, 'the clear control empties the list');
like($js, qr/if \(full && q\.length >= 2\) \{ recentSave\(q, tab\); \}/, 'only a full run with two letters is saved');
like($js, qr/function recentVisible\(entry\)/, 'history has a visibility rule');
like($js, qr/private: mark/, 'a search remembers the mode it ran in');
like($js, qr/\(entry\.private \? 1 : 0\) === mark/, 'the same words are deduped within their mode');
like($js, qr/var kept = \[\], pub = 0, priv = 0;/, 'each mode keeps its own ten');
like($js, qr/!entry\.private \|\| state\.privateUnlocked/, 'private entries need the live grant');
like($js, qr/if \(!recentVisible\(entry\)\) \{ return false; \}/, 'recentRender filters by the grant');
like($js, qr/seen\[key\]/, 'visible history is deduped by words and tab');

# --- the template carries the styles ----------------------------------------
like($tpl, qr/\.search_app_recent \{/, 'the recent row style');
like($tpl, qr/\.search_app_recent_clear/, 'the recent clear style');
like($tpl, qr/\.search_app_measure \{/, 'the measure style');
like($tpl, qr/\.search_app_all_web \{/, 'the all-tab web row style');

done_testing();
