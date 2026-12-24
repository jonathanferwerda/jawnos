# tests-for: public/js/manager/transaction.js lib/JawnOS/Controller/manager_transaction.pm templates/apps/app_details.html.ep public/css/universal.css public/css/manager.css perl/help/topics_functions.pl
# covers:    The recent-inputs list under a transaction field is fixed to the
#            viewport, so scrolling a window or opening the phone's keyboard left
#            it frozen where the field used to be. It is now re-seated on its
#            field after any scroll or resize, hides when the field leaves the
#            screen, and puts itself away when there is nothing to suggest. It
#            also wears the shared search-list face (opaque, themed, above its
#            neighbours), and typing searches every non-private appointment in
#            the house, with the app's own history listed first and ten at most.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $js = js_source('public/js/manager/transaction.js');
my $ctl = read_file("$root/lib/JawnOS/Controller/manager_transaction.pm");
my $tpl = template_source('apps/app_details');
my $univ = read_file("$root/public/css/universal.css");
my $mgr = read_file("$root/public/css/manager.css");
my $help = help_source();

like($js, qr/function transactionAutocompleteSeat\(input, ac\)/,
	'the list has one place that seats it on a field');
like($js, qr/var rect = input\[0\]\.getBoundingClientRect\(\);/,
	'it measures the field in viewport coordinates, the way a fixed list is placed');
like($js, qr/var list_top = rect\.top - ac\.outerHeight\(\) - 3;/,
	'it opens above the field');
like($js, qr/if \(list_top < 8\) \{ list_top = rect\.bottom \+ 3; \}/,
	'and drops below it when there is no room above');
like($js, qr/document\.addEventListener\('scroll', transactionAutocompleteFollow, true\)/,
	'a scroll anywhere in a window re-seats the list');
like($js, qr/window\.addEventListener\('resize', transactionAutocompleteFollow\)/,
	'a resize re-seats it too');
like($js, qr/window\.visualViewport\.addEventListener\('resize', transactionAutocompleteFollow\)/,
	'the phone keyboard shrinking the view re-seats it');
like($js, qr/if \(rect\.bottom < visible_top \|\| rect\.top > visible_bottom\)/,
	'a field scrolled off the screen is judged against the visible strip');
like($js, qr/if \(!input\.length\) \{ ac\.html\(''\)\.hide\(\); return; \}/,
	'a list whose field is gone puts itself away');
like($js, qr/if \(!shown\) \{ ac\.html\(''\)\.hide\(\); return; \}/,
	'an answer with nothing in it shows no empty box');
like($js, qr/ac\.attr\('follow_uuid', random\);/,
	'the list remembers which field it belongs to');
like($js, qr/me\.attr\('temp_uuid', random\);/,
	'and the field carries the same mark, so a pick still lands in it');
like($js, qr/if \(shown >= 10\) \{ return false; \}/,
	'and the script never renders more than ten suggestions');
unlike($js, qr/ac\.height\(30 \* shown\)/,
	'the list sizes to its rows instead of a hard-coded height');
unlike($js, qr/style="height:30px;"/,
	'and each row takes its padding from the shared row face');
like($js, qr/me\.data\('transaction_autocomplete_timer', setTimeout\(/,
	'keystrokes share one debounced autocomplete timer');
like($js, qr/event\.type === 'keyup' \? 180 : 0/,
	'typing waits a short moment while a click answers at once');

# --- the list wears the shared search face, above the window's contents ------
like($univ, qr/#health_search_results,\s*\.transaction_autocomplete\s*\{/s,
	'the shared search surface includes the transaction list');
like($univ, qr/\.health_search_result,\s*\.autocomplete_item\s*\{/s,
	'a suggestion row wears the shared flat row face');
like($univ, qr/\.health_search_result\.health_search_on,\s*\.autocomplete_item:hover\s*\{/s,
	'and its hover fill');
like($mgr, qr/\.app_details \.transaction_autocomplete \{[^}]*position:\s*fixed/s,
	'the list is fixed to the viewport');
like($mgr, qr/\.app_details \.transaction_autocomplete \{[^}]*z-index:\s*40000/s,
	'and sits above the rest of the window');
like($mgr, qr/\.app_details \.transaction_autocomplete \{[^}]*display:\s*none/s,
	'hidden until there is something to suggest');
like($tpl, qr/<span class="transaction_autocomplete"><\/span>/,
	'the template leaves the list face to the theme');
unlike($tpl, qr/class="transaction_autocomplete"[^>]*style=|style="[^"]*"[^>]*class="transaction_autocomplete"/,
	'with no inline background, border or size');

# --- typing widens the search while private records stay hidden -------------
like($ctl, qr/sub action_16801 \{/, 'the autocomplete action exists');
like($ctl, qr/my \$term = &subs::unformat_name\(\$value\);/,
	'the typed name is matched in the stored key shape');
like($ctl, qr/select \* from appointments where app=\? and \(type=\? or type=\?\).*?order by server_time desc limit 1000/s,
	"the app's own history is fetched first, newest first");
like($ctl, qr/my \$history = .*?my \$rows = &subs::db_query\(.*?select \* from appointments/s,
	'history comes before the whole-house matches');
like($ctl, qr/if \(length \$term && scalar \@list < 10\)/,
	'typing widens the search to the rest of the house');
like($ctl, qr/select \* from appointments where ' \. \$match_col \. ' like \?/,
	'and searches every appointment that matches');
like($ctl, qr/my \$app_private = &subs::app_private_now\(\$app\);/,
	'the app-side privacy is read once for its own history');
like($ctl, qr/my \$history = &subs::app_hidden_now\(\$app\) \? \[\] : &subs::db_query\(/,
	'a hidden app offers no history until it is unlocked');
like($ctl, qr/next if !\$app_private && &subs::appointment_private_now\(\$row\);/,
	'a private app keeps its own history while a public app still hides private rows');
my $private_checks = () = $ctl =~ /next if &subs::appointment_private_now\(\$row\);/g;
is($private_checks, 1, 'the house-wide search filters private appointments');
my $hidden_checks = () = $ctl =~ /next if &subs::app_hidden_now\(\$row->\{'app'\}\);/g;
is($hidden_checks, 1, 'and filters hidden apps');
like($ctl, qr/next if &subs::app_private_now\(\$name\);/,
	'the app-name suggestions filter private apps too');
like($ctl, qr/next if &subs::app_hidden_now\(\$name\);/,
	'and hidden apps too');
like($ctl, qr/last if scalar \@list >= 10;/,
	'the combined list stops at ten');
like($help, qr/typing searches every appointment in the house for a match/,
	'the transactions topic explains the widened search');
like($help, qr/A private app still sees its own history while it is unlocked/,
	'and that a private app keeps its own history');

done_testing();
