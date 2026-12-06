# tests-for: lib/JawnOS/Manager/Part01.pm lib/JawnOS/Controller/manager_misc7.pm public/js/manager/search.js public/js/universal/03_unlock_requests_media_locks.js templates/apps/search.html.ep perl/help/topics_features.pl
# covers: a search does not name rows filed under a hidden or private app; it
#         counts the private ones and offers the same fingerprint Unlock the
#         media apps use, in the records section and as the window's own
#         Unlock button, then redraws when the grant opens or closes.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part = read_file("$root/lib/JawnOS/Manager/Part01.pm");
my $open = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
my $js   = read_file("$root/public/js/manager/search.js");
my $uni  = read_file("$root/public/js/universal/03_unlock_requests_media_locks.js");
my $tpl  = read_file("$root/templates/apps/search.html.ep");
my $help = read_file("$root/perl/help/topics_features.pl");

# --- the content tables carry their app -------------------------------------
like($part, qr/%help_search_table_app/, 'the content tables name their app column');
like($part, qr/notes\s+=> 'app'/, 'notes is filtered by its app');
like($part, qr/mailbox\s+=> 'app'/, 'so is mail');
like($part, qr/help_app_visible\(\$row->\{'app'\}, \$device\)/, 'a measure under a hidden app is skipped');
like($part, qr/help_app_visible\(\$a, \$device\)/, 'a content row under a hidden app is skipped');

# --- private rows are counted, not named ------------------------------------
like($part, qr/private_locked/, 'the private rows are counted');
like($part, qr/private_reachable/, 'and the window is told whether a print can help');
like($part, qr/app_private_now/, 'the count is private only, not every hidden row');
like($part, qr/private_locked => \$private_locked/, 'the counts ride with the result');
like($part, qr/sub search_measure_matches\(\$q, \$device = undef\)/, 'measures are filtered by screen too');

# --- the window's own Unlock button ------------------------------------------
# Gallery, Music and Folders each carry a padlock in their own chrome. Search
# now does the same beside the gear, asking for the same device-wide private
# grant; private apps stay out of the results and recommendations until it is
# live, and the button then reads Lock.
like($open, qr/private_revealed\(\$device\)/, 'the window is drawn with the private grant state');
like($open, qr/private_reachable_now\(\)/, 'and whether a print can help here');
like($open, qr/private_unlocked => \$private_unlocked/, 'the state rides to the template');
like($open, qr/private_reachable => \$private_reachable/, 'with the reachable flag');
like($tpl, qr/id="search_app_lock"/, 'the tab row carries the window Unlock button');
like($tpl, qr/data-private-unlocked=/, 'the window opens with the grant state');
like($tpl, qr/data-private-reachable=/, 'and whether a print can help');
like($tpl, qr/include 'padlock', mode => 'private'/, 'the private padlock frame is included');
like($tpl, qr/id="search_app_padlock"/, 'in an overlay over the window');
like($tpl, qr/id="search_app_padlock_close"/, 'with a close control');
like($tpl, qr/\.search_app_lock \{/, 'the lock button style is there');
like($tpl, qr/#search_app_padlock \{/, 'and the padlock overlay style');
like($js, qr/function privatePaint\(unlocked\)/, 'the client paints Lock or Unlock');
like($js, qr/#search_app_lock/, 'the window button has its handler');
like($js, qr/jawnosMediaLockApp\('private'/, 'Lock drops the private grant');
like($js, qr/jawnosSearchWindowRefresh = function \(opened\)/, 'the refresh knows whether the grant opened or closed');
like($uni, qr/jawnosSearchWindowRefresh\(opened\)/, 'the universal grant message carries opened');

# --- the window offers the media lock ---------------------------------------
like($js, qr/search_app_unlock/, 'the records section offers Unlock');
like($js, qr/padlockAskPhone\('private'/, 'which asks for the private fingerprint');
like($js, qr/window\.jawnosSearchWindowRefresh/, 'the window can re-run when the grant changes');
like($js, qr/records\.private_locked/, 'it reads the locked count');
like($js, qr/data\.private_locked/, 'the recommendation list reads the locked count too');
like($js, qr/search_app_suggest_unlock/, 'and offers Unlock there as well');
like($js, qr/data\.private_reachable/, 'checking whether a print can help');
like($js, qr/if \(q\.length && \(listOpen \|\| opened === 1\)\) \{ recommend\(q\); \}/, 'an unlock refresh re-runs (and re-opens) the recommendations');
like($js, qr/Private records are only shown in a private place/, 'and explains when a print cannot help');
like($uni, qr/jawnosSearchWindowRefresh/, 'the padlock refresh redraws Search');
like($uni, qr/jawnosSearchRefresh\(\)/, 'and the dock index');
like($tpl, qr/\.search_app_unlock \{/, 'the unlock style is in the template');
like($tpl, qr/\.search_app_private_note/, 'and the private-place note style');

# --- private searches stay out of the locked history ------------------------
like($js, qr/function recentVisible\(entry\)/, 'the recent list has a visibility rule');
like($js, qr/!entry\.private \|\| state\.privateUnlocked/, 'private searches need the live grant');
like($js, qr/private: mark/, 'a saved search records the mode it ran in');
like($js, qr/function historyMatches[\s\S]*?recentVisible\(entry\)/, 'the recommendation history filters the same way');
like($help, qr/kept in a history of their own/, 'the help topic says private searches leave the locked history');

# --- the help topic says it ------------------------------------------------
like($help, qr/records section offers Unlock/, 'the help topic names the Unlock');
like($help, qr/The Unlock button beside the gear/, 'and the window\'s own Unlock button');
like($help, qr/once the grant is live the button reads Lock/, 'and the Lock state');
like($help, qr/fingerprint reveals it/, 'and the fingerprint reveal');

done_testing();
